import Dispatch
import Foundation

/// Pipe owners run on dedicated threads; all shared lifecycle state is under one lock.
final class HelperRun: @unchecked Sendable {
    // A timer may wait for this run's process observer. Other helpers must still time out.
    private let timerQueue = DispatchQueue(label: "fpengine.timers", qos: .userInitiated)
    private static let cleanupQueue = DispatchQueue(
        label: "fpengine.cleanup", qos: .userInitiated, attributes: .concurrent)

    private let lock = NSLock()
    private let configuration: EngineConfiguration
    private let command: String
    private let request: Data
    private let outputDirectory: URL?
    private let extraEnvironment: [String: String]
    private let onEvent: @Sendable (DecodedEvent) -> Void
    private let onSkippedEvent: @Sendable () -> Void
    private let onFinish: @Sendable (Result<EngineHello?, EngineError>, Int, Int) -> Void
    private var process: Process?
    private var started = false
    private var exited = false
    private var exitCode: Int32?
    private var signal: Int32?
    private var stdoutEOF = false
    private var stderrEOF = false
    private var partialLine = false
    private var completed = false
    private var finished = false
    private var finishWaiters: [CheckedContinuation<Void, Never>] = []
    private var terminal = false
    private var hello: EngineHello?
    private var failure: EngineError?
    private var cancelled = false
    private var timedOut: Duration?
    private var terminating = false
    private var stderr: StderrRing
    private var lastActivity: ContinuousClock.Instant = .now
    private var deadlineTimer: RunTimer?
    private var deadlineTimerCount = 0
    private var timers: [RunTimer] = []

    init(
        configuration: EngineConfiguration, command: String, request: Data, outputDirectory: URL? = nil,
        extraEnvironment: [String: String] = [:],
        onEvent: @escaping @Sendable (DecodedEvent) -> Void,
        onSkippedEvent: @escaping @Sendable () -> Void = {},
        onFinish: @escaping @Sendable (Result<EngineHello?, EngineError>, Int, Int) -> Void
    ) {
        self.configuration = configuration
        self.command = command
        self.request = request
        self.outputDirectory = outputDirectory
        self.extraEnvironment = extraEnvironment
        self.onEvent = onEvent
        self.onSkippedEvent = onSkippedEvent
        self.onFinish = onFinish
        stderr = StderrRing(capacity: configuration.stderrCapacity)
    }

    func start() {
        lock.lock()
        guard !completed, !cancelled else { lock.unlock(); return }
        started = true
        let child = Process()
        let input = Pipe(), output = Pipe(), errors = Pipe()
        child.executableURL = configuration.launch.executableURL
        child.arguments = configuration.launch.arguments + [command]
        child.currentDirectoryURL = URL(fileURLWithPath: "/")
        var environment = ProcessInfo.processInfo.environment.merging(configuration.launch.environment) { _, new in new
        }
        environment.merge(extraEnvironment) { _, new in new }
        environment["PYTHONDONTWRITEBYTECODE"] = "1"
        do {
            if let directory = configuration.temporaryDirectory {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                environment["TMPDIR"] = directory.path
            }
            child.environment = environment
            child.standardInput = input
            child.standardOutput = output
            child.standardError = errors
            child.terminationHandler = { [weak self] process in self?.didExit(process) }
            process = child
            try child.run()
            configuration.processObserver?(.launched(pid: child.processIdentifier, command: command))
            lastActivity = .now
            startDeadlineLocked()
            lock.unlock()
        } catch {
            failure = .launchFailed(String(describing: error))
            exited = true
            stdoutEOF = true
            stderrEOF = true
            lock.unlock()
            finishIfReady()
            return
        }
        // Foundation owns the child-side pipe ends. Only each reader closes its own end.
        thread("fpengine-stdin") { [self] in
            defer { try? input.fileHandleForWriting.close() }
            do { try input.fileHandleForWriting.write(contentsOf: request) } catch { log("stdin closed: \(error)") }
        }
        thread("fpengine-stdout") { [self] in readStdout(output.fileHandleForReading) }
        thread("fpengine-stderr") { [self] in readStderr(errors.fileHandleForReading) }
    }

    func cancel() {
        // Process.run and directory creation may still own the lock. Never make a task's
        // synchronous cancellation handler wait for startup to return.
        guard lock.try() else {
            Self.cleanupQueue.async { [self] in
                lock.lock()
                cancelAndUnlock()
            }
            return
        }
        cancelAndUnlock()
    }

    private func cancelAndUnlock() {
        if !completed && !terminal {
            cancelled = true
            if !started { exited = true; stdoutEOF = true; stderrEOF = true }
            terminateLocked()
        }
        lock.unlock()
        // An observer can acquire the lock as soon as we release it. Never reacquire
        // it on the synchronous cancellation path, even when the first try succeeded.
        Self.cleanupQueue.async { [self] in finishIfReady() }
    }

    func waitUntilFinished() async {
        await withCheckedContinuation { continuation in
            let alreadyFinished = lock.withLock {
                if finished { return true }
                finishWaiters.append(continuation)
                return false
            }
            if alreadyFinished { continuation.resume() }
        }
    }

    private func thread(_ name: String, _ work: @escaping @Sendable () -> Void) {
        let thread = Thread(block: work)
        thread.name = name
        thread.start()
    }

    private func readStdout(_ handle: FileHandle) {
        defer { try? handle.close() }
        var framer = LineFramer()
        let decoder = EventDecoder()
        while true {
            let data = handle.availableData
            if data.isEmpty { break }
            if lock.withLock({ completed || terminal || failure != nil || cancelled || timedOut != nil }) { continue }
            do {
                let lines = try framer.append(data)
                lock.withLock { partialLine = framer.hasPartialLine }
                for line in lines { receive(line, decoder: decoder) }
            } catch {
                reject(.protocolViolation("line longer than 32 MiB", stderrTail: ""))
            }
        }
        lock.withLock {
            if !terminal { partialLine = framer.finish() != nil }
            stdoutEOF = true
        }
        finishIfReady()
    }

    private func readStderr(_ handle: FileHandle) {
        defer { try? handle.close() }
        var pending = Data()
        let logChunkBytes = 65_536
        while true {
            let data = handle.availableData
            if data.isEmpty { break }
            if lock.withLock({ completed }) { continue }
            lock.withLock { stderr.append(data) }
            if let log = configuration.logHandler {
                pending.append(data)
                while !pending.isEmpty {
                    if let newline = pending.prefix(logChunkBytes).firstIndex(of: 10) {
                        log(String(decoding: pending[..<newline], as: UTF8.self))
                        pending.removeSubrange(...newline)
                    } else if pending.count >= logChunkBytes {
                        log(String(decoding: pending.prefix(logChunkBytes), as: UTF8.self))
                        pending.removeFirst(logChunkBytes)
                    } else {
                        break
                    }
                }
            }
        }
        if !pending.isEmpty { configuration.logHandler?(String(decoding: pending, as: UTF8.self)) }
        lock.withLock { stderrEOF = true }
        finishIfReady()
    }

    private func receive(_ line: Data, decoder: EventDecoder) {
        let ignore = lock.withLock {
            if completed || terminal || cancelled || failure != nil || timedOut != nil { return true }
            // After wake, stdout may beat the timer queue. A late line must
            // never extend a deadline that had already expired.
            guard
                Self.acceptActivity(
                    at: .now, since: &lastActivity, duration: deadlineDuration, sliding: command == "scan")
            else {
                expireLocked(duration: deadlineDuration)
                return true
            }
            return false
        }
        if ignore { return }
        do {
            guard let event = try decoder.decode(line, command: command) else {
                // Skipped for forward compatibility, but always counted: the log handler is optional.
                onSkippedEvent()
                log("ignored unknown event type")
                return
            }
            let accepted = lock.withLock {
                guard !completed, !terminal, !cancelled, timedOut == nil, failure == nil else { return false }
                switch event {
                case .hello(let value): hello = value
                case .result, .error:
                    terminal = true
                    partialLine = false
                    if case .error(let value) = event { failure = .helperFailed(value) }
                    deadlineTimer?.cancel()
                    deadlineTimer = nil
                    timers.append(
                        scheduleTimerLocked(after: configuration.timeouts.terminationGrace) { [weak self] in
                            self?.lock.withLock { self?.terminateLocked() }
                        })
                default: break
                }
                return true
            }
            if accepted { onEvent(event) }
        } catch let error as EngineError { reject(error) } catch {
            reject(.protocolViolation(String(describing: error), stderrTail: ""))
        }
    }

    private func reject(_ error: EngineError) {
        lock.withLock {
            guard !completed, !terminal, failure == nil else { return }
            failure = error
            terminateLocked()
        }
    }

    private func didExit(_ child: Process) {
        lock.withLock {
            if child.terminationReason == .uncaughtSignal {
                signal = child.terminationStatus
            } else {
                exitCode = child.terminationStatus
            }
            configuration.processObserver?(.exited(pid: child.processIdentifier, exitCode: exitCode, signal: signal))
            exited = true
            timers.append(
                scheduleTimerLocked(after: .seconds(1)) { [weak self] in
                    self?.finishIfReady(force: true)
                })
        }
        finishIfReady()
    }

    private var deadlineDuration: Duration {
        command == "scan"
            ? configuration.timeouts.scanIdle
            : command == "hello" ? configuration.timeouts.hello : configuration.timeouts.forge
    }

    private func startDeadlineLocked() {
        deadlineTimer?.cancel()
        let duration = deadlineDuration
        deadlineTimerCount += 1
        deadlineTimer = scheduleTimerLocked(after: duration) { [weak self] in
            self?.handleDeadlineFired(duration: duration)
        }
    }

    private func handleDeadlineFired(duration: Duration) {
        lock.withLock {
            guard !completed, !terminal, !cancelled, deadlineTimer != nil else { return }
            if let remaining = Self.remaining(until: duration, since: lastActivity, now: .now) {
                deadlineTimer?.schedule(after: remaining)
                return
            }
            expireLocked(duration: duration)
        }
    }

    private func expireLocked(duration: Duration) {
        timedOut = duration
        deadlineTimer?.cancel()
        deadlineTimer = nil
        terminateLocked()
    }

    static func acceptActivity(
        at now: ContinuousClock.Instant, since activity: inout ContinuousClock.Instant,
        duration: Duration, sliding: Bool
    ) -> Bool {
        guard remaining(until: duration, since: activity, now: now) != nil else { return false }
        if sliding { activity = now }
        return true
    }

    static func remaining(
        until duration: Duration, since activity: ContinuousClock.Instant, now: ContinuousClock.Instant
    ) -> Duration? {
        let remaining = duration - activity.duration(to: now)
        return remaining > .zero ? remaining : nil
    }

    private func terminateLocked() {
        guard !terminating, !exited, let process else { return }
        terminating = true
        Signals.send(Signals.terminate, to: process.processIdentifier)
        timers.append(
            scheduleTimerLocked(after: configuration.timeouts.terminationGrace) { [weak self] in
                guard let self else { return }
                lock.withLock {
                    if !exited, let process = self.process {
                        Signals.send(Signals.forceKill, to: process.processIdentifier)
                    }
                }
            })
    }

    private func scheduleTimerLocked(
        after duration: Duration, _ work: @escaping @Sendable () -> Void
    ) -> RunTimer {
        let timer = RunTimer(queue: timerQueue, work: work)
        timer.schedule(after: duration)
        return timer
    }

    /// Dispatch keeps the watchdog independent of cooperative executor load and wall-clock
    /// adjustments. Its uptime clock pauses while asleep, so a continuous sleep also wakes
    /// the same timer. Both paths claim a single firing. Scan lines only update lastActivity.
    final class RunTimer: @unchecked Sendable {
        private let source: any DispatchSourceTimer
        private let queue: DispatchQueue
        private let work: @Sendable () -> Void
        private let lock = NSLock()
        private var deadline: ContinuousClock.Instant?
        private var sleep: Task<Void, Never>?

        init(queue: DispatchQueue, work: @escaping @Sendable () -> Void) {
            self.queue = queue
            self.work = work
            source = DispatchSource.makeTimerSource(queue: queue)
            source.setEventHandler { [weak self] in self?.fireIfDue() }
            source.activate()
        }

        func schedule(after duration: Duration) {
            let target = ContinuousClock.now.advanced(by: duration)
            lock.withLock {
                deadline = target
                sleep?.cancel()
                source.schedule(deadline: .now() + HelperRun.dispatchInterval(duration), leeway: .milliseconds(5))
                sleep = Task.detached { [weak self, queue] in
                    do { try await Task.sleep(until: target, clock: .continuous) } catch { return }
                    queue.async { [weak self] in self?.fireIfDue() }
                }
            }
        }

        /// Return the new delay when a one-shot callback arrived early. Even if
        /// cooperative threads are busy, Dispatch must still own a pending wakeup.
        @discardableResult
        func fireIfDue() -> Duration? {
            var rearmed: Duration?
            let claimed = lock.withLock {
                guard let deadline else { return false }
                let now = ContinuousClock.now
                if now < deadline {
                    let remaining = now.duration(to: deadline)
                    source.schedule(deadline: .now() + HelperRun.dispatchInterval(remaining), leeway: .milliseconds(5))
                    rearmed = remaining
                    return false
                }
                self.deadline = nil
                sleep?.cancel()
                sleep = nil
                return true
            }
            if claimed { work() }
            return rearmed
        }

        func cancel() {
            lock.withLock {
                deadline = nil
                sleep?.cancel()
                sleep = nil
                source.cancel()
            }
        }
        deinit { cancel() }
    }

    private static func dispatchInterval(_ duration: Duration) -> DispatchTimeInterval {
        let (seconds, attoseconds) = duration.components
        if seconds < 0 || (seconds == 0 && attoseconds <= 0) { return .nanoseconds(0) }
        let nanosFromAtto = attoseconds / 1_000_000_000
        let (secNanos, mulOverflow) = seconds.multipliedReportingOverflow(by: 1_000_000_000)
        if !mulOverflow {
            let (totalNanos, addOverflow) = secNanos.addingReportingOverflow(nanosFromAtto)
            if !addOverflow, totalNanos <= Int64(Int.max) {
                return .nanoseconds(Int(totalNanos))
            }
        }
        return .seconds(Int(min(seconds, Int64(Int.max))))
    }

    private func finishIfReady(force: Bool = false) {
        lock.lock()
        guard !completed, exited, force || (stdoutEOF && stderrEOF) else { lock.unlock(); return }
        completed = true
        deadlineTimer?.cancel()
        deadlineTimer = nil
        timers.forEach { $0.cancel() }
        timers.removeAll()
        let tail = stderr.tail, byteCount = stderr.byteCount, timerCount = deadlineTimerCount
        var error: EngineError?
        if terminal {
            error = failure
        } else if cancelled {
            error = nil
        } else if let duration = timedOut {
            error = .timedOut(after: duration, stderrTail: tail)
        } else if let failure {
            error = failure
        } else if partialLine {
            error = .protocolViolation("truncated line", stderrTail: tail)
        } else if exitCode == 0 {
            error = .protocolViolation("helper exited without a result", stderrTail: tail)
        } else if exitCode == 143 || exitCode == 130 || signal.map(Signals.interrupted.contains) == true {
            error = .interrupted(exitCode: exitCode, signal: signal, stderrTail: tail)
        } else {
            error = .crashed(exitCode: exitCode, signal: signal, stderrTail: tail)
        }
        if case .protocolViolation(let message, _) = error { error = .protocolViolation(message, stderrTail: tail) }
        let result: Result<EngineHello?, EngineError> = error.map(Result.failure) ?? .success(hello)
        let pid = process?.processIdentifier
        let shouldClean = !terminal
        let mismatch = terminal && (signal != nil || (exitCode != 0 && failure == nil))
        lock.unlock()
        // NATIVE-7: run filesystem cleanup off cooperative threads before signalling completion.
        Self.cleanupQueue.async { [self] in
            if shouldClean, let pid {
                _ = Leftovers.remove(
                    temporaryDirectory: configuration.temporaryDirectory,
                    outputDirectories: outputDirectory.map { [$0] } ?? [],
                    pid: pid, log: configuration.logHandler
                )
            }
            if mismatch { log("terminal event takes precedence over helper exit status") }
            let waiters = lock.withLock {
                finished = true
                let pending = finishWaiters
                finishWaiters.removeAll()
                return pending
            }
            onFinish(result, byteCount, timerCount)
            for waiter in waiters { waiter.resume() }
        }
    }

    private func log(_ message: String) { configuration.logHandler?("[EngineClient] \(message)") }
}
