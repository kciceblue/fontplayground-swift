import AppKit
import CoreText
import FPCore
import FPMacServices

@MainActor final class PreviewController {
    weak var textView: PreviewTextView?
    private var coverages: [URL: CharacterSet] = [:]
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
        if let coverage = coverages[url] { return coverage }
        if failedURLs.contains(url) { return nil }
        do {
            let font = try renderer.builtFont(at: url, pointSize: 30);
            let coverage = CTFontCopyCharacterSet(font.ctFont) as CharacterSet; coverages[url] = coverage;
            return coverage
        } catch {
            failedURLs.insert(url);
            AppLog.app.error(
                "Couldn't preview the built font at \(url.path, privacy: .public): \(error.localizedDescription, privacy: .public)"
            ); return nil
        }
    }
}
extension AppModel {
    var previewConfiguration: PreviewConfiguration {
        let coverage = builtFont.flatMap { previewController.builtCoverage(for: $0.url, renderer: renderer) }
        return .make(
            recipe: structuralRecipe, mix: structuralAnalysis.mix, forgeSpec: structuralAnalysis.forgeSpec,
            trial: trial, built: builtFont, builtCoverage: coverage, pointSize: previewPointSize,
            colourByFont: colourByFont)
    }
}
