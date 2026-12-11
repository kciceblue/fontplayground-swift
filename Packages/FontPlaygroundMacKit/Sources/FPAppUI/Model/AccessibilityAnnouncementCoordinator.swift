import Foundation

public enum AnnouncementChannel: Hashable, Sendable {
    case buildStatus
    case buildProgress
    case buildWarning
    case notice
    case previewBuilt
    case missingGlyphs
    case trialBanner
    case pickerFilter
    case pickerScan
    case reportCopy
    case weightSwap
}

/// Routes dynamic status messages to macOS accessibility announcements with per-channel deduplication and debouncing.
@MainActor public final class AccessibilityAnnouncementCoordinator {
    private let system: any SystemActions
    private let clock: any Clock<Duration>
    public let debounceDelay: Duration
    private var lastAnnounced: [AnnouncementChannel: String] = [:]
    private(set) var pendingTasks: [AnnouncementChannel: Task<Void, Never>] = [:]

    public init(
        system: any SystemActions,
        clock: any Clock<Duration> = ContinuousClock(),
        debounceDelay: Duration = .milliseconds(400)
    ) {
        self.system = system
        self.clock = clock
        self.debounceDelay = debounceDelay
    }

    public func announce(
        _ message: String,
        priority: AnnouncementPriority,
        channel: AnnouncementChannel,
        deduplicate: Bool = true
    ) {
        pendingTasks.removeValue(forKey: channel)?.cancel()
        guard !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        if deduplicate, lastAnnounced[channel] == message { return }
        lastAnnounced[channel] = message
        system.announce(message, priority: priority)
    }

    public func announceDebounced(
        _ message: String,
        priority: AnnouncementPriority,
        channel: AnnouncementChannel,
        delay: Duration? = nil
    ) {
        announceDebounced(priority: priority, channel: channel, delay: delay) { message }
    }

    /// Resolves `message` when the delay ends, so the text describes the state at delivery, not at scheduling.
    /// Returning nil drops the announcement. `deduplicate: false` suits channels where every settled user action
    /// deserves feedback, even when it repeats the last text.
    public func announceDebounced(
        priority: AnnouncementPriority,
        channel: AnnouncementChannel,
        delay: Duration? = nil,
        deduplicate: Bool = true,
        message: @escaping @MainActor () -> String?
    ) {
        pendingTasks.removeValue(forKey: channel)?.cancel()
        let wait = delay ?? debounceDelay
        pendingTasks[channel] = Task { [weak self, clock] in
            do { try await clock.sleep(for: wait) } catch { return }
            guard let self, !Task.isCancelled else { return }
            self.pendingTasks.removeValue(forKey: channel)
            guard let text = message(), !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                self.lastAnnounced.removeValue(forKey: channel)
                return
            }
            self.announce(text, priority: priority, channel: channel, deduplicate: deduplicate)
        }
    }

    public func clear(_ channel: AnnouncementChannel) {
        pendingTasks.removeValue(forKey: channel)?.cancel()
        lastAnnounced.removeValue(forKey: channel)
    }

    public func cancel(_ channel: AnnouncementChannel) {
        clear(channel)
    }

    public func cancelAll() {
        for task in pendingTasks.values { task.cancel() }
        pendingTasks.removeAll()
        lastAnnounced.removeAll()
    }
}
