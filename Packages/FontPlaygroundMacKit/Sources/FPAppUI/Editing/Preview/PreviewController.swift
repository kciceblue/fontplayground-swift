import AppKit
import CoreText
import FPCore
import FPMacServices
import Observation

@MainActor @Observable final class PreviewController {
    @ObservationIgnored weak var textView: PreviewTextView?
    private struct BuiltCache {
        let url: URL
        let stamp: FontFileStamp?
        let coverage: CharacterSet?
        // A transient read error can clear without any change to file identity.
        let retryAfter: Duration
    }
    @ObservationIgnored private var builtCache: BuiltCache?
    @ObservationIgnored var onBuiltCoverageChanged: ((URL, Bool) -> Void)?
    @ObservationIgnored private var failedURLs = Set<URL>()
    private(set) var builtFileRevision = 0
    private let elapsed: () -> Duration

    init(clock: some Clock<Duration>) {
        let start = clock.now
        elapsed = { start.duration(to: clock.now) }
    }

    // A refresh inside the editor can discover a new file without any structural recipe edit.
    // Publish after the current view update so the badge, missing note and editor refresh together.
    private func builtFileChanged() {
        Task { @MainActor [weak self] in self?.builtFileRevision &+= 1 }
    }
    func replaceAllUndoably(with text: String) -> Bool {
        guard let view = textView else { return false }
        if view.hasMarkedText() { return view.deferPreset(text) }
        // An explicit preset starts its own undoable edit. Settle any earlier document or
        // IME update first, so undo restores that sample and a queued callback cannot replace this edit.
        view.syncPendingSample()
        view.replaceSampleUndoably(with: text)
        return true
    }
    func focus() { if let view = textView { view.window?.makeFirstResponder(view) } }
    func builtCoverage(for url: URL, renderer: any FontRendering) -> CharacterSet? {
        // Cache failures as well as successes. A replacement bypasses the retry delay immediately.
        let stamp = try? FontFileStamp(url: url)
        let previous = builtCache.flatMap { $0.url == url ? $0 : nil }
        if let previous, previous.stamp == stamp, previous.coverage != nil || elapsed() < previous.retryAfter {
            return previous.coverage
        }
        let coverage: CharacterSet?
        do {
            let font = try renderer.builtFont(at: url, pointSize: 30)
            coverage = CTFontCopyCharacterSet(font.ctFont) as CharacterSet
        } catch {
            coverage = nil
            if failedURLs.insert(url).inserted {
                AppLog.app.error(
                    "Couldn't preview the built font at \(url.path, privacy: .public): \(error.localizedDescription, privacy: .public)"
                )
            }
        }
        builtCache = BuiltCache(url: url, stamp: stamp, coverage: coverage, retryAfter: elapsed() + .seconds(1))
        if let previous, previous.coverage != nil || coverage != nil {
            if previous.coverage != coverage { onBuiltCoverageChanged?(url, coverage != nil) }
            builtFileChanged()
        }
        return coverage
    }
}
extension AppModel {
    var previewConfiguration: PreviewConfiguration {
        let coverage = builtFont.flatMap { built -> CharacterSet? in
            guard trial == nil, built.spec == structuralAnalysis.forgeSpec else { return nil }
            return previewController.builtCoverage(for: built.url, renderer: renderer)
        }
        var configuration = PreviewConfiguration.make(
            recipe: structuralRecipe, mix: structuralAnalysis.mix, forgeSpec: structuralAnalysis.forgeSpec,
            trial: trial, built: builtFont, builtCoverage: coverage, pointSize: previewPointSize,
            colourByFont: colourByFont)
        if builtFont != nil {
            // Also observe while falling back to the mix, so a restored output brings its badge back.
            let revision = previewController.builtFileRevision
            if configuration.isBuilt { configuration.builtFileRevision = revision }
        }
        return configuration
    }
}
