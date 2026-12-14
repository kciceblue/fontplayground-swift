import AppKit
import CoreText
import FPCore
import FPMacServices
import Observation

@MainActor @Observable final class PreviewController {
    @ObservationIgnored weak var textView: PreviewTextView?
    // Keep only the active output. A new build can replace a file without changing its URL.
    @ObservationIgnored private var builtCache: (url: URL, font: RenderedFont, coverage: CharacterSet)?
    @ObservationIgnored private var failedURLs = Set<URL>()
    private(set) var builtFileRevision = 0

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
        let previous = builtCache.flatMap { $0.url == url ? $0 : nil }
        if let previous, previous.font.isFileCurrent { return previous.coverage }
        builtCache = nil
        do {
            let font = try renderer.builtFont(at: url, pointSize: 30)
            let coverage = CTFontCopyCharacterSet(font.ctFont) as CharacterSet
            builtCache = (url, font, coverage)
            if let previous {
                if previous.font.hasFileStamp || previous.coverage != coverage { builtFileChanged() }
            } else if failedURLs.contains(url) {
                builtFileChanged()
            }
            return coverage
        } catch {
            if previous != nil { builtFileChanged() }
            // Log once, but a restored file must become available again.
            if failedURLs.insert(url).inserted {
                AppLog.app.error(
                    "Couldn't preview the built font at \(url.path, privacy: .public): \(error.localizedDescription, privacy: .public)"
                )
            }
            return nil
        }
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
