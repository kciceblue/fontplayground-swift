import FPCore
import Foundation

/// A cancellation handler cannot wait for the callback it interrupted. Start
/// cleanup once, and let the consumer or another owner join the same task.
private final class OperationCleanup: @unchecked Sendable {
    private let lock = NSLock()
    private let signal: (@Sendable () -> Void)?
    private let cleanup: @Sendable () async -> Void
    private var task: Task<Void, Never>?

    init(signal: (@Sendable () -> Void)? = nil, cleanup: @escaping @Sendable () async -> Void) {
        self.signal = signal
        self.cleanup = cleanup
    }

    func start() -> Task<Void, Never> {
        lock.withLock {
            if let task { return task }
            // All cooperative threads may be inside synchronous callbacks. Submit
            // the stop request directly to Dispatch before scheduling the join.
            let sent = DispatchGroup()
            if let signal {
                DispatchQueue.global(qos: .userInitiated).async(group: sent, execute: signal)
            }
            let started = Task.detached(priority: .userInitiated) { [cleanup] in
                await withCheckedContinuation { done in
                    sent.notify(queue: .global(qos: .userInitiated)) { done.resume() }
                }
                await cleanup()
            }
            task = started
            return started
        }
    }
}

/// A cancelled AsyncThrowingStream iterator may stop without invoking its unfolding closure again.
/// Callers that own files or promise to wait for helper exit need a separate cleanup handle.
public struct EngineOperation<Event: Sendable>: Sendable {
    public let events: AsyncThrowingStream<Event, any Error>
    public let cancelAndWait: @Sendable () async -> Void
    private let cleanup: OperationCleanup

    public init(
        events: AsyncThrowingStream<Event, any Error>,
        requestCancellation: (@Sendable () -> Void)? = nil,
        cancelAndWait: @escaping @Sendable () async -> Void
    ) {
        self.init(events: events, cleanup: OperationCleanup(signal: requestCancellation, cleanup: cancelAndWait))
    }

    private init(events: AsyncThrowingStream<Event, any Error>, cleanup: OperationCleanup) {
        self.events = events
        self.cleanup = cleanup
        self.cancelAndWait = { await cleanup.start().value }
    }

    /// Adapt stream-only engines. Decorators of a process-backed engine must forward its operation.
    init(forwarding source: AsyncThrowingStream<Event, any Error>) {
        let pair = AsyncThrowingStream<Event, any Error>.makeStream()
        let continuation = pair.continuation
        let pump = Task {
            do {
                for try await event in source { continuation.yield(event) }
                continuation.finish()
            } catch { continuation.finish(throwing: error) }
        }
        // Cancelling the pump can synchronously invoke a source's termination
        // handler. Keep that work off both the watchdog and cooperative executor.
        let stop = OperationCleanup(signal: { pump.cancel() }) { await pump.value }
        continuation.onTermination = { reason in
            if case .cancelled = reason { _ = stop.start() }
        }
        self.init(events: pair.stream, cleanup: stop)
    }

    /// Cancellation between deliveries can bypass the iterator's cancellation handler.
    public func consume(
        isolation: isolated (any Actor)? = #isolation, _ receive: (Event) throws -> Void
    ) async throws {
        try await withTaskCancellationHandler {
            do {
                for try await event in events {
                    try Task.checkCancellation()
                    try receive(event)
                    try Task.checkCancellation()
                }
                try Task.checkCancellation()
            } catch {
                await cancelAndWait()
                throw error
            }
        } onCancel: {
            _ = cleanup.start()
        }
    }
}

extension EngineRunning {
    /// In-process doubles can ignore cancellation. Process owners override this to join their child.
    public func startHello() -> EngineOperation<EngineHello> { helloOperation(waitForExit: false) }

    fileprivate func helloOperation(waitForExit: Bool) -> EngineOperation<EngineHello> {
        let (events, continuation) = AsyncThrowingStream<EngineHello, any Error>.makeStream()
        let worker = Task {
            do {
                try Task.checkCancellation()
                continuation.yield(try await hello())
                continuation.finish()
            } catch { continuation.finish(throwing: error) }
        }
        // The deadline continuation can run this callback synchronously. A helper or
        // decorator may still be holding its startup lock when cancellation arrives.
        let requestCancellation: @Sendable () -> Void = {
            DispatchQueue.global(qos: .userInitiated).async { worker.cancel() }
        }
        continuation.onTermination = { reason in
            if case .cancelled = reason { requestCancellation() }
        }
        return EngineOperation(events: events, requestCancellation: { worker.cancel() }) {
            if waitForExit { await worker.value }
        }
    }

    public func startScan(files: [String], maxWorkers: Int?) -> EngineOperation<ScanEvent> {
        EngineOperation(forwarding: scan(files: files, maxWorkers: maxWorkers))
    }

    public func startForge(_ request: ForgeRequest) -> EngineOperation<ForgeEvent> {
        EngineOperation(forwarding: forge(request))
    }
}

public final class EngineClient: EngineRunning {
    public static let supportedProtocol = 1
    private let configuration: EngineConfiguration
    private let gate = HelloGate()
    private let diagnostics = Diagnostics()
    var lastStderrByteCount: Int { diagnostics.read() }
    var lastDeadlineTimerCount: Int { diagnostics.deadlineTimers() }
    /// Events of a type this client does not know, skipped for forward compatibility since the client was created.
    /// A newer helper on the same protocol version can send them; the count keeps each skip visible without a
    /// log handler.
    public var skippedUnknownEventCount: Int { diagnostics.skippedEvents() }

    public init(configuration: EngineConfiguration) {
        Signals.ignoreSIGPIPE()
        self.configuration = configuration
    }

    public convenience init(temporaryDirectory: URL? = nil) throws {
        self.init(configuration: .init(launch: try EngineLaunch.resolve(), temporaryDirectory: temporaryDirectory))
    }

    public func startHello() -> EngineOperation<EngineHello> { helloOperation(waitForExit: true) }

    public func hello() async throws -> EngineHello {
        let value = try await performHello()
        await gate.record(value)
        return value
    }

    fileprivate func performHello() async throws -> EngineHello {
        try Task.checkCancellation()
        let control = RunControl()
        let value: EngineHello? = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let run = HelperRun(
                    configuration: configuration, command: "hello", request: Data("{}".utf8), onEvent: { _ in },
                    onSkippedEvent: { [diagnostics] in diagnostics.recordSkippedEvent() }
                ) {
                    [diagnostics] result, count, timerCount in
                    diagnostics.record(count, deadlineTimers: timerCount)
                    continuation.resume(with: result.mapError { $0 as any Error })
                }
                control.install(run)
                run.start()
            }
        } onCancel: {
            control.cancel()
        }
        try Task.checkCancellation()
        guard let value else {
            throw EngineError.protocolViolation("hello ended without a hello event", stderrTail: "")
        }
        return value
    }

    public func scan(files: [String]) -> AsyncThrowingStream<ScanEvent, any Error> {
        scan(files: files, maxWorkers: nil)
    }

    public func scan(files: [String], maxWorkers: Int?) -> AsyncThrowingStream<ScanEvent, any Error> {
        startScan(files: files, maxWorkers: maxWorkers).events
    }

    public func startScan(files: [String], maxWorkers: Int?) -> EngineOperation<ScanEvent> {
        struct Request: Encodable {
            let files: [String]
            enum CodingKeys: String, CodingKey { case files }
        }
        let extraEnvironment = maxWorkers.map { ["FPENGINE_SCAN_WORKERS": String(max(1, $0))] } ?? [:]
        return stream(
            command: "scan",
            extraEnvironment: extraEnvironment,
            encode: {
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.withoutEscapingSlashes]
                return try encoder.encode(Request(files: files))
            }
        ) { event in
            switch event {
            case .progress(let value): return .progress(value)
            case .face(let value): return .face(value)
            case .fileError(let value): return .fileError(value)
            case .result(_, let summary?, _): return .finished(summary)
            default: return nil
            }
        }
    }

    public func forge(_ request: ForgeRequest) -> AsyncThrowingStream<ForgeEvent, any Error> {
        startForge(request).events
    }

    public func startForge(_ request: ForgeRequest) -> EngineOperation<ForgeEvent> {
        stream(
            command: "forge", outputDirectory: URL(fileURLWithPath: request.outputPath).deletingLastPathComponent(),
            encode: { try request.encodedJSON() }
        ) { event in
            switch event {
            case .progress(let value): return .progress(value)
            case .result(_, _, let report?): return .finished(report)
            default: return nil
            }
        }
    }

    private func stream<Event: Sendable>(
        command: String, outputDirectory: URL? = nil, extraEnvironment: [String: String] = [:],
        encode: @escaping @Sendable () throws -> Data,
        map: @escaping @Sendable (DecodedEvent) -> Event?
    ) -> EngineOperation<Event> {
        let session = StreamSession<Event>()
        let worker = Task { [self] in
            do {
                try await gate.verify(self)
                guard !Task.isCancelled else { session.finish(); return }
                let data: Data
                do { data = try encode() } catch {
                    throw EngineError.launchFailed("could not encode the request: \(error)")
                }
                let run = HelperRun(
                    configuration: configuration, command: command, request: data, outputDirectory: outputDirectory,
                    extraEnvironment: extraEnvironment,
                    onEvent: { event in if let value = map(event) { session.yield(value) } },
                    onSkippedEvent: { [diagnostics] in diagnostics.recordSkippedEvent() }
                ) { [diagnostics] result, count, timerCount in
                    diagnostics.record(count, deadlineTimers: timerCount)
                    switch result {
                    case .success: session.finish()
                    case .failure(let error): session.finish(throwing: error)
                    }
                }
                guard session.install(run) else { session.finish(); return }
                run.start()
            } catch {
                if Task.isCancelled { session.finish() } else { session.finish(throwing: error) }
            }
        }
        session.install(worker)
        let handle = StreamHandle(session)
        let events = AsyncThrowingStream<Event, any Error>(unfolding: {
            try await withTaskCancellationHandler {
                try await handle.session.produce()
            } onCancel: {
                handle.session.cancel()
            }
        })
        return EngineOperation(events: events, requestCancellation: { session.cancel() }) {
            await session.cancelAndWait()
        }
    }

    @discardableResult
    public static func sweepLeftovers(
        temporaryDirectory: URL, outputDirectories: [URL] = [], now: Date = Date(), fileManager: FileManager = .default
    ) -> Int {
        Leftovers.remove(
            temporaryDirectory: temporaryDirectory, outputDirectories: outputDirectories, now: now,
            fileManager: fileManager
        )
    }
}

private actor HelloGate {
    private typealias Waiter = CheckedContinuation<EngineHello, any Error>
    private struct Flight {
        let id: UUID
        let task: Task<EngineHello, any Error>
        var waiters: [UUID: Waiter]
    }
    private var cached: Result<EngineHello, EngineError>?
    private var inFlight: Flight?

    func record(_ hello: EngineHello) { cached = .success(hello) }

    func verify(_ client: EngineClient) async throws {
        try Task.checkCancellation()
        let hello: EngineHello
        if let cached {
            hello = try cached.get()
        } else {
            let waiter = UUID()
            hello = try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    if inFlight != nil {
                        inFlight?.waiters[waiter] = continuation
                        return
                    }
                    let id = UUID()
                    let task = Task { try await client.performHello() }
                    inFlight = Flight(id: id, task: task, waiters: [waiter: continuation])
                    Task { finish(id, result: await task.result) }
                }
            } onCancel: {
                Task { await self.cancel(waiter: waiter) }
            }
            try Task.checkCancellation()
        }
        for capability in ["scan", "forge"] where !hello.capabilities.contains(capability) {
            let error = EngineError.protocolViolation("helper lacks capability '\(capability)'", stderrTail: "")
            cached = .failure(error)
            throw error
        }
    }

    private func finish(_ id: UUID, result: Result<EngineHello, any Error>) {
        guard let flight = inFlight, flight.id == id else { return }
        inFlight = nil
        switch result {
        case .success(let hello): cached = .success(hello)
        case .failure(let error):
            if let error = error as? EngineError, case .incompatibleHelper = error { cached = .failure(error) }
        }
        for waiter in flight.waiters.values { waiter.resume(with: result) }
    }

    private func cancel(waiter: UUID) async {
        guard var flight = inFlight, let pending = flight.waiters.removeValue(forKey: waiter) else { return }
        if flight.waiters.isEmpty {
            // Only the last owner waits for the shared helper. A new flight can start while this one drains.
            inFlight = nil
            flight.task.cancel()
            _ = await flight.task.result
        } else {
            inFlight = flight
        }
        pending.resume(throwing: CancellationError())
    }
}

private final class StreamHandle<Event: Sendable>: @unchecked Sendable {
    let session: StreamSession<Event>
    init(_ session: StreamSession<Event>) { self.session = session }
    deinit { session.cancel() }
}

private final class StreamSession<Event: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var run: HelperRun?
    private var worker: Task<Void, Never>?
    private var buffer: [Event] = []
    private var bufferHead = 0
    private var waiter: CheckedContinuation<Event?, any Error>?
    private var finished = false
    private var terminalError: (any Error)?
    private var cancelled = false

    func install(_ worker: Task<Void, Never>) {
        let shouldCancel = lock.withLock {
            guard !finished else { return cancelled }
            self.worker = worker
            return cancelled
        }
        if shouldCancel { worker.cancel() }
    }

    func install(_ run: HelperRun) -> Bool {
        lock.withLock {
            guard !cancelled, !finished else { return false }
            self.run = run
            return true
        }
    }

    func yield(_ value: Event) {
        let continuation: CheckedContinuation<Event?, any Error>? = lock.withLock {
            guard !cancelled, !finished else { return nil }
            if let pending = waiter {
                waiter = nil
                return pending
            }
            buffer.append(value)
            return nil
        }
        continuation?.resume(returning: value)
    }

    func finish(throwing error: (any Error)? = nil) {
        let pending: (CheckedContinuation<Event?, any Error>, Result<Event?, any Error>)? = lock.withLock {
            guard !finished else { return nil }
            finished = true
            // HelperRun owns the delivery closures. Break the cycle only after its cleanup callback.
            run = nil
            worker = nil
            if cancelled {
                buffer.removeAll()
                bufferHead = 0
                terminalError = nil
            } else {
                terminalError = error
            }
            guard let waiter else { return nil }
            self.waiter = nil
            if !cancelled, let buffered = dequeueLocked() {
                return (waiter, .success(buffered))
            }
            if let error = terminalError {
                terminalError = nil
                return (waiter, .failure(error))
            }
            return (waiter, .success(nil))
        }
        if let (continuation, result) = pending {
            continuation.resume(with: result)
        }
    }

    func cancel() {
        let action: (HelperRun?, Task<Void, Never>?) = lock.withLock {
            guard !cancelled else { return (nil, nil) }
            cancelled = true
            buffer.removeAll()
            bufferHead = 0
            terminalError = nil
            // NATIVE-7: finish resumes the iterator after either the run or the gate has drained.
            return (run, worker)
        }
        action.1?.cancel()
        action.0?.cancel()
    }

    func cancelAndWait() async {
        cancel()
        // Once cancelled no new run can be installed. A cleared run has already completed cleanup.
        let (active, starting) = lock.withLock { (run, worker) }
        await starting?.value
        await active?.waitUntilFinished()
    }

    func produce() async throws -> Event? {
        try await withCheckedThrowingContinuation { continuation in
            let immediate: Result<Event?, any Error>? = lock.withLock {
                if !cancelled, let value = dequeueLocked() {
                    return .success(value)
                }
                if finished {
                    if let error = terminalError {
                        terminalError = nil
                        return .failure(error)
                    }
                    return .success(nil)
                }
                waiter = continuation
                return nil
            }
            if let immediate { continuation.resume(with: immediate) }
        }
    }

    private func dequeueLocked() -> Event? {
        guard bufferHead < buffer.count else { return nil }
        let value = buffer[bufferHead]
        bufferHead += 1
        if bufferHead == buffer.count {
            buffer.removeAll(keepingCapacity: true)
            bufferHead = 0
        } else if bufferHead >= 64, bufferHead * 2 >= buffer.count {
            buffer.removeFirst(bufferHead)
            bufferHead = 0
        }
        return value
    }
}

private final class RunControl: @unchecked Sendable {
    private let lock = NSLock()
    private var run: HelperRun?
    private var cancelled = false
    func install(_ value: HelperRun) {
        let shouldCancel = lock.withLock {
            run = value; return cancelled
        }
        if shouldCancel { value.cancel() }
    }
    func cancel() {
        let run = lock.withLock {
            cancelled = true; return self.run
        }
        run?.cancel()
    }
}

private final class Diagnostics: @unchecked Sendable {
    private let lock = NSLock()
    private var byteCount = 0
    private var skipped = 0
    private var lastDeadlineTimers = 0
    func record(_ value: Int, deadlineTimers: Int = 0) {
        lock.withLock {
            byteCount = value
            lastDeadlineTimers = deadlineTimers
        }
    }
    func read() -> Int { lock.withLock { byteCount } }
    func deadlineTimers() -> Int { lock.withLock { lastDeadlineTimers } }
    func recordSkippedEvent() { lock.withLock { skipped += 1 } }
    func skippedEvents() -> Int { lock.withLock { skipped } }
}
