import AppKit
import Testing

/// Run the offscreen window's layout observers, then stop the nested loop before it sleeps.
/// A zero-duration poll would skip the before-waiting phase.
@MainActor func drainOffscreenDisplayCycle() {
    let loop = CFRunLoopGetMain()
    let observer = CFRunLoopObserverCreateWithHandler(
        nil, CFRunLoopActivity.beforeWaiting.rawValue, false, CFIndex.max
    ) { _, _ in
        CFRunLoopStop(CFRunLoopGetMain())
    }
    CFRunLoopAddObserver(loop, observer, .defaultMode)
    defer { CFRunLoopRemoveObserver(loop, observer, .defaultMode) }
    let result = CFRunLoopRunInMode(.defaultMode, 1, false)
    // A one-shot observer becomes invalid after firing. A timeout or unrelated stop must fail the test.
    #expect(result == .stopped && !CFRunLoopObserverIsValid(observer))
    CATransaction.flush()
}
