import AppKit
import SwiftUI

struct PreviewTextEditor: NSViewRepresentable {
    let model: AppModel
    var configuration: PreviewConfiguration?
    var externalSampleTextRevision = 0
    func makeCoordinator() -> Coordinator { Coordinator(model: model) }
    func makeNSView(context: Context) -> NSScrollView {
        Self.buildEditor(model: model, coordinator: context.coordinator).scrollView
    }
    func updateNSView(_ nsView: NSScrollView, context: Context) { context.coordinator.refreshFromViewUpdate() }
    static func dismantleNSView(_ nsView: NSScrollView, coordinator: Coordinator) {
        coordinator.cancelPendingRefresh()
        coordinator.textView?.cancelAttributionAnnouncement()
        if coordinator.model.previewController.textView === coordinator.textView {
            coordinator.model.previewController.textView = nil
        }
    }
    @MainActor static func makeEditor(model: AppModel, recordHistory: Bool = false) -> (
        scrollView: NSScrollView, textView: PreviewTextView, coordinator: Coordinator
    ) {
        let coordinator = Coordinator(model: model)
        coordinator.recordsHistory = recordHistory
        let editor = buildEditor(model: model, coordinator: coordinator)
        return (editor.scrollView, editor.textView, coordinator)
    }
    private static func buildEditor(model: AppModel, coordinator: Coordinator) -> (
        scrollView: NSScrollView, textView: PreviewTextView
    ) {
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 700, height: 500))
        scroll.hasVerticalScroller = true; scroll.hasHorizontalScroller = false; scroll.autohidesScrollers = true
        scroll.borderType = .bezelBorder; scroll.drawsBackground = true; scroll.backgroundColor = .textBackgroundColor
        scroll.wantsLayer = true; scroll.layer?.cornerRadius = 8
        let view = PreviewTextView(usingTextLayoutManager: true)
        view.identifier = NSUserInterfaceItemIdentifier("FPPreviewTextView")
        view.frame = scroll.contentView.bounds; view.minSize = NSSize(width: 0, height: scroll.contentSize.height)
        view.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        view.isVerticallyResizable = true; view.isHorizontallyResizable = false; view.autoresizingMask = [.width]
        view.textContainer?.widthTracksTextView = true;
        view.textContainer?.containerSize = NSSize(
            width: scroll.contentSize.width, height: CGFloat.greatestFiniteMagnitude)
        view.isRichText = true; view.isEditable = true; view.isSelectable = true; view.allowsUndo = true
        view.usesFontPanel = false; view.usesRuler = false; view.usesInspectorBar = false; view.importsGraphics = false
        view.allowsImageEditing = false; view.allowsDocumentBackgroundColorChange = false
        view.isAutomaticQuoteSubstitutionEnabled = false; view.isAutomaticDashSubstitutionEnabled = false
        view.isAutomaticTextReplacementEnabled = false; view.isAutomaticSpellingCorrectionEnabled = false
        view.isContinuousSpellCheckingEnabled = false; view.isGrammarCheckingEnabled = false
        view.isAutomaticLinkDetectionEnabled = false; view.isAutomaticDataDetectionEnabled = false
        view.isAutomaticTextCompletionEnabled = false; view.smartInsertDeleteEnabled = false
        view.textContainerInset = NSSize(width: 14, height: 14); view.backgroundColor = .textBackgroundColor
        view.setAccessibilityLabel(PreviewText.editorAccessibilityLabel);
        view.setAccessibilityHelp(PreviewText.editorHelp)
        view.delegate = coordinator; coordinator.textView = view; scroll.documentView = view
        view.string = model.previewSampleText
        coordinator.syncedSampleTextRevision = model.sampleTextRevision
        coordinator.styler = PreviewStyler(
            textView: view, renderer: model.renderer, configuration: model.previewConfiguration,
            recordsHistory: coordinator.recordsHistory)
        view.pointSize = model.previewPointSize
        view.syncPendingSample = { [weak coordinator] in
            guard let coordinator, coordinator.needsSampleSync else { return }
            coordinator.refresh()
        }
        view.deferPreset = { [weak coordinator] text in
            guard let coordinator else { return false }
            coordinator.deferPreset(text)
            return true
        }
        view.onZoom = { [weak model, weak view, weak coordinator] size in
            guard let model else { return }
            if model.previewPointSize != size { model.previewPointSize = size }
            view?.pointSize = size
            coordinator?.schedulePointSizeRefresh()
        }
        // Through the model's announcement coordinator, so the readout and the missing-characters note never both
        // speak for the same moment: a scheduled readout holds a pending note back past its delay
        // (AppModel.caretReadoutScheduled), and a spoken one drops it (AppModel.announceCaretAttribution).
        view.announcementScheduled = { [weak model] delay in model?.caretReadoutScheduled(after: delay) }
        view.announcementHandler = { [weak model] message in model?.announceCaretAttribution(message) }
        model.previewController.textView = view
        coordinator.updateCaretAttribution(announce: false)
        return (scroll, view)
    }
    @MainActor final class Coordinator: NSObject, NSTextViewDelegate {
        let model: AppModel
        weak var textView: PreviewTextView?
        var styler: PreviewStyler!
        private let undo = UndoManager()
        private var isApplyingModelText = false
        // A document replaces the undo baseline. Presets chosen after it are distinct edits.
        private struct DeferredSample {
            var revision: Int
            var document: String?
            var presets: [String] = []
            var firstCommit: (composition: UInt64, text: String)?
        }
        private var deferredSample: DeferredSample?
        private var lastCommittedComposition: UInt64 = 0
        fileprivate var needsSampleSync: Bool {
            syncedSampleTextRevision != model.sampleTextRevision || deferredSample != nil
        }
        private func pendingSample() -> DeferredSample {
            if let deferredSample, deferredSample.revision == model.sampleTextRevision { return deferredSample }
            return DeferredSample(
                revision: model.sampleTextRevision,
                document: syncedSampleTextRevision == model.sampleTextRevision ? nil : model.previewSampleText)
        }
        fileprivate func deferPreset(_ text: String) {
            // Capture any unrendered document before updating the recipe. Even reselecting the
            // current preset must replace the composition once it commits.
            var pending = pendingSample()
            model.setSampleText(text)
            pending.revision = model.sampleTextRevision
            pending.firstCommit = nil
            if pending.presets.last != text { pending.presets.append(text) }
            deferredSample = pending
        }
        var syncedSampleTextRevision = 0
        var recordsHistory = false
        private(set) var recipeUpdates: [String] = []
        private(set) var sampleTextSyncCount = 0
        private(set) var caretAttributionUpdateCount = 0
        private(set) var pointSizeRefreshTask: Task<Void, Never>?
        init(model: AppModel) {
            self.model = model
            super.init()
            // TextKit may restore undo text without textDidChange, notably in an off-screen editor.
            for name in [Notification.Name.NSUndoManagerDidUndoChange, Notification.Name.NSUndoManagerDidRedoChange] {
                NotificationCenter.default.addObserver(
                    self, selector: #selector(undoDidFinish(_:)), name: name, object: undo)
            }
            // Undo edits the storage without shouldChangeText, so mark it here to keep its caret move silent.
            for name in [Notification.Name.NSUndoManagerWillUndoChange, Notification.Name.NSUndoManagerWillRedoChange] {
                NotificationCenter.default.addObserver(
                    self, selector: #selector(undoWillStart(_:)), name: name, object: undo)
            }
        }
        @objc private func undoWillStart(_ notification: Notification) { textView?.noteTextEdit() }
        @objc private func undoDidFinish(_ notification: Notification) { textDidChange(notification) }
        func undoManager(for view: NSTextView) -> UndoManager? { undo }
        func textDidChange(_ notification: Notification) {
            guard !isApplyingModelText, let view = textView, !view.hasMarkedText() else { return }
            let text = view.string
            if lastCommittedComposition != view.compositionID {
                lastCommittedComposition = view.compositionID
                // The first unmarked callback can beat SwiftUI's update for a newly loaded document.
                if deferredSample == nil && needsSampleSync { deferredSample = pendingSample() }
            }
            // Ignore repeated notifications for this IME commit only. A new edit (including a
            // preset chosen before the queued refresh) must supersede the deferred sample.
            if let pending = deferredSample {
                let revision = model.sampleTextRevision
                if let first = pending.firstCommit, !text.utf8.elementsEqual(first.text.utf8),
                    first.composition == view.compositionID || pending.revision == revision
                {
                    deferredSample = nil
                } else {
                    // A document can change between SwiftUI updates, including during a second composition.
                    deferredSample = pendingSample()
                    deferredSample?.firstCommit = (view.compositionID, text)
                    Task { @MainActor [weak self] in
                        guard let self, self.deferredSample?.revision == revision,
                            self.textView?.hasMarkedText() == false
                        else { return }
                        self.refresh()
                    }
                    return
                }
            }
            let changed = model.setSampleText(text, fromEditor: true)
            syncedSampleTextRevision = model.sampleTextRevision
            guard changed else { return }
            if recordsHistory { recipeUpdates.append(text) }
            updateCaretAttribution(announce: false)
        }
        func textViewDidChangeSelection(_ notification: Notification) {
            // Only navigation speaks. Caret moves caused by typing, deleting, an IME composition or a model update
            // are echoed by VoiceOver already; announcing the font on each keystroke would talk over that echo.
            guard let view = textView else { return }
            let isNavigation = !view.isEditingText && !view.hasMarkedText() && !isApplyingModelText
            if !isNavigation { view.cancelAttributionAnnouncement() }
            // Replacing the storage can synchronously move the selection. Refresh once after styling settles.
            guard !isApplyingModelText else { return }
            updateCaretAttribution(announce: isNavigation)
        }
        func updateCaretAttribution(announce: Bool) {
            // The styler's configuration is what is drawn, and reading it skips the built font's staleness check.
            guard let view = textView, let configuration = styler?.configuration else { return }
            caretAttributionUpdateCount += 1
            let next = PreviewAttribution.caretAttribution(
                in: view.string, selectedRange: view.selectedRange(), configuration: configuration)
            if model.previewCaretAttribution != next {
                model.previewCaretAttribution = next
            }
            if announce, view.window?.firstResponder === view {
                view.scheduleAttributionAnnouncement(for: next)
            }
        }
        func cancelPendingRefresh() {
            pointSizeRefreshTask?.cancel()
            pointSizeRefreshTask = nil
        }
        func schedulePointSizeRefresh() {
            guard pointSizeRefreshTask == nil else { return }
            pointSizeRefreshTask = Task { @MainActor [weak self] in
                await Task.yield()
                guard !Task.isCancelled, let self else { return }
                self.refresh()
            }
        }
        func refreshFromViewUpdate() {
            guard let view = textView else { return }
            let nextConfiguration = model.previewConfiguration
            let hasSampleChange = needsSampleSync
            let hasNonSizeChange =
                hasSampleChange
                || styler.configuration.mode != nextConfiguration.mode
                || styler.configuration.builtFileRevision != nextConfiguration.builtFileRevision
                || styler.configuration.colourByFont != nextConfiguration.colourByFont
            if hasNonSizeChange {
                refresh()
                return
            }
            if view.pointSize != model.previewPointSize {
                view.pointSize = model.previewPointSize
            }
            if styler.configuration.pointSize != nextConfiguration.pointSize {
                schedulePointSizeRefresh()
            }
        }
        private func replace(_ pending: DeferredSample, in view: PreviewTextView) {
            if let document = pending.document {
                undo.disableUndoRegistration()
                view.textStorage?.replaceCharacters(
                    in: NSRange(location: 0, length: (view.string as NSString).length), with: document)
                undo.enableUndoRegistration()
                undo.removeAllActions()
            }
            for preset in pending.presets { view.replaceSampleUndoably(with: preset) }
        }
        private func sampleChange(for view: PreviewTextView) -> DeferredSample? {
            guard needsSampleSync else { return nil }
            var pending = pendingSample()
            if view.hasMarkedText() {
                deferredSample = pending
                return nil
            }
            deferredSample = nil
            sampleTextSyncCount += 1
            syncedSampleTextRevision = pending.revision
            if let document = pending.document, view.string.utf8.elementsEqual(document.utf8) {
                // The new document can happen to equal the IME commit. Its undo history is still new.
                undo.removeAllActions()
                pending.document = nil
            }
            return pending.document == nil && pending.presets.isEmpty ? nil : pending
        }
        func refresh() {
            let hadPendingZoom = pointSizeRefreshTask != nil
            cancelPendingRefresh()
            guard let view = textView else { return }
            var needsCaretUpdate = false
            let nextConfiguration = model.previewConfiguration
            let configurationChanged = styler.configuration != nextConfiguration
            if let change = sampleChange(for: view) {
                isApplyingModelText = true
                view.noteTextEdit()
                if configurationChanged || hadPendingZoom {
                    styler.apply(nextConfiguration) { self.replace(change, in: view) }
                } else {
                    replace(change, in: view)
                }
                isApplyingModelText = false
                needsCaretUpdate = true
            } else if configurationChanged {
                styler.apply(nextConfiguration)
                needsCaretUpdate = true
            } else if hadPendingZoom {
                // A coalesced zoom can return to the starting size while the displayed file changes on disk.
                styler.revalidateDisplayedFonts()
            }
            if view.pointSize != model.previewPointSize {
                view.pointSize = model.previewPointSize
                needsCaretUpdate = true
            }
            if needsCaretUpdate {
                updateCaretAttribution(announce: false)
            }
        }
    }
}
