import AppKit
import CoreText
import FPCore
import FPMacServices

@MainActor final class PreviewController {
    weak var textView: PreviewTextView?
    // Keep only the active output. A new build can replace a file without changing its URL.
    private var builtCache: (url: URL, font: RenderedFont, coverage: CharacterSet)?
    private var failedURLs = Set<URL>()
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
        if let cached = builtCache, cached.url == url, cached.font.isFileCurrent { return cached.coverage }
        builtCache = nil
        do {
            let font = try renderer.builtFont(at: url, pointSize: 30)
            let coverage = CTFontCopyCharacterSet(font.ctFont) as CharacterSet
            builtCache = (url, font, coverage)
            return coverage
        } catch {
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
        return .make(
            recipe: structuralRecipe, mix: structuralAnalysis.mix, forgeSpec: structuralAnalysis.forgeSpec,
            trial: trial, built: builtFont, builtCoverage: coverage, pointSize: previewPointSize,
            colourByFont: colourByFont)
    }
}
