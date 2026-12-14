import AppKit
import FPCore
import FPMacServices
import SwiftUI
import os

struct FontListView: NSViewRepresentable {
    @Environment(\.editingTextScale) private var textScale
    let model: PickerModel
    let cache: RowFontCache
    func makeCoordinator() -> Coordinator { Coordinator(model: model, cache: cache) }
    func makeNSView(context: Context) -> NSScrollView { context.coordinator.makeScrollView(textScale: textScale) }
    func updateNSView(_ scroll: NSScrollView, context: Context) { context.coordinator.update(textScale: textScale) }

    @MainActor final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate {
        let model: PickerModel
        let cache: RowFontCache
        let table = PickerTableView()
        private var firstClick: (index: Int, row: PickerRow)?
        private var previousRows: [PickerRow] = []
        private var previousRowsVersion: UInt64?
        private var previousLanguage: String?
        private var metrics = PickerRowMetrics()
        private var notification: PickerObservationToken?
        private var synchronizing = false
        init(model: PickerModel, cache: RowFontCache) { self.model = model; self.cache = cache; super.init() }
        func makeScrollView(textScale: CGFloat = 1) -> NSScrollView {
            metrics.scale = textScale
            let scroll = NSScrollView()
            scroll.hasVerticalScroller = true; scroll.autohidesScrollers = true
            scroll.scrollerStyle = NSScroller.preferredScrollerStyle
            table.model = model; table.delegate = self; table.dataSource = self
            table.style = .inset; table.headerView = nil; table.selectionHighlightStyle = .regular
            table.floatsGroupRows = false; table.allowsTypeSelect = false; table.usesAutomaticRowHeights = false
            table.rowHeight = metrics.height; table.intercellSpacing = .zero;
            table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
            table.setAccessibilityLabel(PickerText.tableLabel)
            let column = NSTableColumn(identifier: .init("font")); column.resizingMask = .autoresizingMask
            table.addTableColumn(column); table.target = self; table.doubleAction = #selector(doubleClick)
            table.onFirstClick = { [weak self] row in self?.recordFirstClick(row: row) }
            scroll.documentView = table
            scroll.contentView.postsBoundsChangedNotifications = true
            notification = PickerObservationToken(
                NotificationCenter.default.addObserver(
                    forName: NSView.boundsDidChangeNotification,
                    object: scroll.contentView, queue: .main
                ) { [weak self] _ in
                    MainActor.assumeIsolated { self?.prefetch() }
                })
            cache.onFontsReady = { [weak self] keys in self?.redrawPreparedRows(matching: keys) }
            cache.onInvalidated = { [weak self] in
                self?.prefetch()
                self?.redrawPreparedRows()
            }
            model.visibleRowCount = { [weak table] in table?.visibleRowCount ?? 1 }
            model.scanStarted = { [weak cache] in cache?.invalidateCatalog() }
            update(textScale: textScale); return scroll
        }
        private func redrawPreparedRows(matching keys: Set<FaceKey>? = nil) {
            guard model.isOpen else { return }
            // Responsive scrolling keeps some rows prepared just outside visibleRect. Refresh
            // those instances too, without creating cells for unprepared rows or reloading data.
            let rows = previousRows
            table.enumerateAvailableRowViews { rowView, index in
                guard rows.indices.contains(index), let face = rows[index].familyRow?.face,
                    keys?.contains(face.key) != false,
                    let cell = rowView.view(atColumn: 0) as? FontRowCellView
                else { return }
                cell.needsDisplay = true
            }
        }
        func update(textScale: CGFloat = 1) {
            // SwiftUI can coalesce a filter change and its reversal. Compare snapshots only when
            // revisions were skipped. Navigation and a single changed revision both stay constant-time.
            let rowsChanged =
                previousRowsVersion.map { version in
                    version != model.rowsVersion && (version &+ 1 == model.rowsVersion || previousRows != model.rows)
                } ?? true
            let changed = rowsChanged || previousLanguage != model.languageID
            let resizing = metrics.scale != textScale
            let current = model.rows.firstIndex { $0.id == model.currentRowID }
            let selectionChanged = table.selectedRow != (current ?? -1)
            // The user may be inspecting a different part of the list from the selection.
            // Preserve the top row and the fraction already scrolled through it.
            var anchor: (row: Int, fraction: CGFloat)?
            var selectionWasVisible = false
            if resizing && !changed && !selectionChanged {
                let visible = table.visibleRect
                if let current { selectionWasVisible = visible.intersects(table.rect(ofRow: current)) }
                let first = table.rows(in: visible).location
                if previousRows.indices.contains(first) {
                    let bounds = table.rect(ofRow: first)
                    if bounds.height > 0 { anchor = (first, (visible.minY - bounds.minY) / bounds.height) }
                }
            }
            previousRowsVersion = model.rowsVersion
            synchronizing = true
            if changed || resizing {
                if resizing {
                    metrics.scale = textScale
                    table.rowHeight = metrics.height
                }
                previousRows = model.rows
                previousLanguage = model.languageID
                table.reloadData()
            }
            if let current {
                table.selectRowIndexes(IndexSet(integer: current), byExtendingSelection: false)
            } else {
                table.deselectAll(nil)
            }
            if let anchor {
                let bounds = table.rect(ofRow: anchor.row)
                table.scroll(NSPoint(x: table.visibleRect.minX, y: bounds.minY + anchor.fraction * bounds.height))
            }
            // Keep a previously visible Return target on screen, but don't jump to an
            // offscreen selection when the user is reading another part of the list.
            if let current, changed || selectionChanged || selectionWasVisible {
                table.scrollRowToVisible(current)
            }
            synchronizing = false
            prefetch()
        }
        func numberOfRows(in tableView: NSTableView) -> Int { previousRows.count }
        func tableView(_ tableView: NSTableView, isGroupRow row: Int) -> Bool {
            if case .header = previousRows[row] { true } else { false }
        }
        func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
            previousRows[row].familyRow == nil ? metrics.headerHeight : metrics.height
        }
        func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool {
            previousRows.indices.contains(row) && previousRows[row].isSelectable
        }
        func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? { PickerRowView() }
        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            let identifier = NSUserInterfaceItemIdentifier("pickerCell")
            let cell =
                tableView.makeView(withIdentifier: identifier, owner: self) as? FontRowCellView ?? FontRowCellView()
            cell.identifier = identifier;
            cell.configure(
                row: previousRows[row],
                language: Languages.language(rawID: previousLanguage ?? "any") ?? Languages.language(.any),
                cache: cache,
                metrics: metrics
            )
            return cell
        }
        func tableViewSelectionDidChange(_ notification: Notification) {
            guard !synchronizing, previousRows.indices.contains(table.selectedRow) else { return }
            model.select(previousRows[table.selectedRow].id)
        }
        private func recordFirstClick(row: Int) {
            firstClick = previousRows.indices.contains(row) ? (row, previousRows[row]) : nil
        }
        @objc private func doubleClick() { handleDoubleClick(row: table.clickedRow) }
        func handleDoubleClick(row: Int) {
            defer { firstClick = nil }
            guard let click = firstClick, click.index == row, click.row.isSelectable,
                previousRows.indices.contains(row), previousRows[row] == click.row
            else { return }
            model.flushPendingQuery()
            guard model.rows.indices.contains(row), model.rows[row] == click.row else { return }
            model.select(click.row.id)
            model.choose()
        }
        private func prefetch() {
            guard model.isOpen else { return }
            let visibleRect = table.visibleRect
            let visibleRange = table.rows(in: visibleRect)
            guard visibleRect.height > 0, visibleRange.length > 0, previousRows.indices.contains(visibleRange.location)
            else {
                cache.clearViewport()
                return
            }
            let visibleIndices = visibleRange.location..<min(previousRows.count, NSMaxRange(visibleRange))
            var needsDetail = false
            func record(at index: Int) -> FaceRecord? {
                guard let row = previousRows[index].familyRow else { return nil }
                if !row.nativeName.isEmpty { needsDetail = true }
                return row.face
            }
            let visibleFaces = visibleIndices.compactMap { record(at: $0) }

            let expandedRange = table.rows(in: visibleRect.insetBy(dx: 0, dy: -visibleRect.height))
            var marginFaces: [FaceRecord] = []
            if expandedRange.location != NSNotFound {
                let expandedIndices = expandedRange.location..<min(previousRows.count, NSMaxRange(expandedRange))
                let belowStart = min(expandedIndices.upperBound, visibleIndices.upperBound)
                let below = belowStart..<expandedIndices.upperBound
                let aboveEnd = max(expandedIndices.lowerBound, visibleIndices.lowerBound)
                let above = (expandedIndices.lowerBound..<aboveEnd).reversed()
                var belowIterator = below.makeIterator()
                var aboveIterator = above.makeIterator()
                while true {
                    let belowIndex = belowIterator.next()
                    let aboveIndex = aboveIterator.next()
                    if belowIndex == nil && aboveIndex == nil { break }
                    if let belowIndex, let face = record(at: belowIndex) {
                        marginFaces.append(face)
                    }
                    if let aboveIndex, let face = record(at: aboveIndex) {
                        marginFaces.append(face)
                    }
                }
            }
            // The detail face is only used for native names. Tags use the system font.
            var sizes = [metrics.sample, metrics.family]
            if needsDetail { sizes.append(metrics.detail) }
            cache.updateViewport(
                visible: visibleFaces, margin: marginFaces, sizes: sizes,
                preview: (model.language.pickerSample, metrics.sample, metrics.family))
        }

    }
}

@MainActor final class PickerTableView: NSTableView {
    weak var model: PickerModel?
    var onFirstClick: (Int) -> Void = { _ in }
    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 1 {
            onFirstClick(row(at: convert(event.locationInWindow, from: nil)))
        }
        super.mouseDown(with: event)
    }
    private(set) var reloadCount = 0
    private(set) var partialReloadCount = 0
    override func reloadData() {
        reloadCount += 1
        super.reloadData()
    }
    override func reloadData(forRowIndexes rowIndexes: IndexSet, columnIndexes: IndexSet) {
        partialReloadCount += 1
        super.reloadData(forRowIndexes: rowIndexes, columnIndexes: columnIndexes)
    }
    var visibleRowCount: Int {
        // An unattached AppKit view may report an unbounded visibleRect; use the viewport's actual height.
        let height = enclosingScrollView?.contentSize.height ?? bounds.height
        guard height.isFinite, height > 0 else { return 1 }
        return max(1, Int(min(height / rowHeight, CGFloat(max(1, model?.rows.count ?? 1)))))
    }
    override func draw(_ dirtyRect: NSRect) { super.draw(dirtyRect); model?.firstTableDraw() }
    override func keyDown(with event: NSEvent) {
        guard let model else { super.keyDown(with: event); return }
        let command = event.modifierFlags.contains(.command)
        let selector: String?
        switch event.keyCode {
        case 126: selector = command ? "moveToBeginningOfDocument:" : "moveUp:"
        case 125: selector = command ? "moveToEndOfDocument:" : "moveDown:"
        case 116: selector = "pageUp:"
        case 121: selector = "pageDown:"
        case 115: selector = "scrollToBeginningOfDocument:"
        case 119: selector = "scrollToEndOfDocument:"
        case 36, 76: selector = "insertNewline:"
        case 53: selector = "cancelOperation:"
        case 47 where command: selector = "cancelOperation:"
        default: selector = nil
        }
        if let selector,
            SearchFieldView.Coordinator.handle(
                NSSelectorFromString(selector), model: model, visibleRows: visibleRowCount)
        {
            return
        }
        if !command, !event.modifierFlags.contains(.control), let text = event.characters, !text.isEmpty,
            text.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) })
        {
            model.insertSearchText(text); return
        }
        super.keyDown(with: event)
    }
}

@MainActor final class PickerRowView: NSTableRowView {
    override var isEmphasized: Bool {
        get { window?.isKeyWindow ?? false }
        set {}
    }
}

// The token is immutable; Foundation permits removing an observer from any thread.
private final class PickerObservationToken: @unchecked Sendable {
    let token: any NSObjectProtocol
    init(_ token: any NSObjectProtocol) { self.token = token }
    deinit { NotificationCenter.default.removeObserver(token) }
}
