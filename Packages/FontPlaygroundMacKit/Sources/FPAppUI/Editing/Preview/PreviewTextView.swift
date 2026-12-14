import AppKit
import FPCore

final class PreviewTextView: NSTextView {
    var pointSize = PreviewZoom.defaultSize
    var onZoom: (Int) -> Void = { _ in }
    var syncPendingSample: () -> Void = {}
    var deferPreset: (String) -> Bool = { _ in false }
    var attributionConfiguration: PreviewConfiguration? {
        didSet {
            // A new mix or built preview can replace the run without moving the caret.
            if oldValue?.mode != attributionConfiguration?.mode {
                cancelAttributionAnnouncement()
                lastAnnouncedAttribution = nil
            }
        }
    }
    var announcementDelay: Duration = .milliseconds(120)
    /// Speaks a caret readout when its delay ends. PreviewTextEditor routes it to `AppModel.announceCaretAttribution`;
    /// tests record it.
    var announcementHandler: ((String) -> Void)?
    /// Called with the delay when a readout is scheduled, so the model can hold back speech that would talk over it.
    var announcementScheduled: ((Duration) -> Void)?
    private var startSize = PreviewZoom.defaultSize
    private var magnification = 0.0
    private var scrollCarry = 0.0
    private var lastAnnouncedAttribution: PreviewCaretAttribution?
    private(set) var announcementTask: Task<Void, Never>?
    /// Set by an edit and cleared on the next main-actor turn, so the selection changes the edit causes don't speak.
    private(set) var isEditingText = false
    private(set) var compositionID: UInt64 = 0
    override func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        if !hasMarkedText() { compositionID &+= 1 }
        super.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange)
    }
    func replaceSampleUndoably(with text: String) {
        guard !string.utf8.elementsEqual(text.utf8) else { return }
        let range = NSRange(location: 0, length: (string as NSString).length)
        breakUndoCoalescing()
        // An IME commit and several menu actions can settle together. Split the edits while
        // preserving the outer group that AppKit will close at the end of this event.
        if let undo = undoManager, undo.groupsByEvent, undo.groupingLevel == 1, !undo.isUndoing, !undo.isRedoing {
            undo.endUndoGrouping()
            undo.beginUndoGrouping()
        }
        if shouldChangeText(in: range, replacementString: text) {
            textStorage?.replaceCharacters(in: range, with: text); didChangeText()
        }
        breakUndoCoalescing()
    }
    // UI-6: Tab follows the window key-view loop; marked-text commands still belong to the input method.
    override func insertTab(_ sender: Any?) {
        if hasMarkedText() { super.insertTab(sender) } else { window?.selectNextKeyView(self) }
    }
    override func insertBacktab(_ sender: Any?) {
        if hasMarkedText() { super.insertBacktab(sender) } else { window?.selectPreviousKeyView(self) }
    }
    // Typing, IME composition, deletion and pasting all pass through here before the storage changes.
    override func shouldChangeText(inRanges affectedRanges: [NSValue], replacementStrings: [String]?) -> Bool {
        let allowed = super.shouldChangeText(inRanges: affectedRanges, replacementStrings: replacementStrings)
        if allowed { noteTextEdit() }
        return allowed
    }
    /// Marks the rest of this main-actor turn as an edit. Navigation always arrives as a later event.
    func noteTextEdit() {
        cancelAttributionAnnouncement()
        guard !isEditingText else { return }
        isEditingText = true
        Task { @MainActor [weak self] in self?.isEditingText = false }
    }
    override var readablePasteboardTypes: [NSPasteboard.PasteboardType] { [.string] }
    override var acceptableDragTypes: [NSPasteboard.PasteboardType] { [.string] }
    override func magnify(with event: NSEvent) {
        if event.phase.contains(.began) { startSize = pointSize; magnification = 0 }
        magnification += Double(event.magnification)
        let next = PreviewZoom.size(from: startSize, magnification: magnification)
        guard next != pointSize else { return }
        pointSize = next
        onZoom(next)
    }
    override func scrollWheel(with event: NSEvent) {
        guard event.modifierFlags.contains(.command) else { super.scrollWheel(with: event); return }
        let steps = PreviewZoom.scrollSteps(
            delta: Double(event.scrollingDeltaY), precise: event.hasPreciseScrollingDeltas, carry: &scrollCarry)
        if steps != 0 {
            let next = min(96, max(10, pointSize + steps))
            if next != pointSize {
                pointSize = next
                onZoom(next)
            }
        }
    }
    override func accessibilityAttributedString(for range: NSRange) -> NSAttributedString? {
        guard let storage = textStorage, range.location != NSNotFound, range.length > 0,
            NSMaxRange(range) <= storage.length
        else {
            return super.accessibilityAttributedString(for: range)
        }
        let base = super.accessibilityAttributedString(for: range) ?? storage.attributedSubstring(from: range)
        guard let configuration = attributionConfiguration, let mix = configuration.mix, !mix.fonts.isEmpty else {
            return base
        }
        let mutable = NSMutableAttributedString(attributedString: base)
        let axFontKey = NSAttributedString.Key(rawValue: "AXFont")
        for run in PreviewAttribution.runs(in: storage.string, range: range, configuration: configuration) {
            let localRange = NSRange(location: run.range.location - range.location, length: run.range.length)
            guard localRange.location >= 0, NSMaxRange(localRange) <= mutable.length else { continue }
            let label = PreviewText.runAccessibilityLabel(run.attribution, showsPattern: configuration.colourByFont)
            // A standard AX text attribute, so clients read the run's font (or missing notice) without the caret.
            mutable.addAttribute(.accessibilityCustomText, value: [label], range: localRange)
            switch run.attribution {
            case .attributed(let token, let family, let style):
                let material = mix.fonts.indices.contains(token.materialIndex) ? mix.fonts[token.materialIndex] : nil
                let fontName = material?.face.postscriptName ?? (style.isEmpty ? family : "\(family) \(style)")
                let fontSize = CGFloat(configuration.pointSize) * (material?.scale ?? 1.0)
                let visibleName =
                    material.map { PreviewText.runToolTip(token: token, face: $0.face) } ?? label
                let axFont: [String: Any] = [
                    "AXFontName": fontName,
                    "AXFontFamily": family,
                    "AXVisibleName": visibleName,
                    "AXFontSize": fontSize,
                ]
                mutable.addAttribute(axFontKey, value: axFont, range: localRange)
                mutable.addAttribute(.toolTip, value: visibleName, range: localRange)
            case .missing:
                mutable.addAttribute(.toolTip, value: PreviewText.missingRunToolTip, range: localRange)
            }
        }
        return mutable
    }
    func cancelAttributionAnnouncement() {
        announcementTask?.cancel()
        announcementTask = nil
    }
    override func resignFirstResponder() -> Bool {
        guard super.resignFirstResponder() else { return false }
        cancelAttributionAnnouncement()
        lastAnnouncedAttribution = nil
        return true
    }
    func scheduleAttributionAnnouncement(for attribution: PreviewCaretAttribution?) {
        // Cancel first: after A → B → A within the delay, the pending B must not be spoken over A.
        cancelAttributionAnnouncement()
        guard let attribution else {
            lastAnnouncedAttribution = nil
            return
        }
        guard !attribution.announcesSameRun(as: lastAnnouncedAttribution) else { return }
        let delay = announcementDelay
        announcementScheduled?(delay)
        announcementTask = Task { @MainActor [weak self] in
            if delay > .zero {
                try? await Task.sleep(for: delay)
            }
            guard !Task.isCancelled, let self else { return }
            self.announcementTask = nil
            // Stale speech would also suppress the new mix's pending missing-character note.
            guard self.window?.firstResponder === self, !self.hasMarkedText(),
                let configuration = self.attributionConfiguration,
                PreviewAttribution.caretAttribution(
                    in: self.string, selectedRange: self.selectedRange(), configuration: configuration) == attribution
            else { return }
            self.lastAnnouncedAttribution = attribution
            self.announcementHandler?(
                PreviewText.runAccessibilityLabel(attribution, showsPattern: configuration.colourByFont))
        }
    }
}
