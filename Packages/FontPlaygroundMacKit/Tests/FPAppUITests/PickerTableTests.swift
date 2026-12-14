import AppKit
import FPCore
import FPMacServices
import ObjectiveC
import SwiftUI
import Testing

@testable import FPAppUI

@MainActor struct PickerTableTests {
    typealias F = PickerTestFaces
    @Test("UI-14: native scrollers and selection") func ui14NativeScrollersAndSelection() {
        let rig = PickerTableRig(model: F.model("latin"))
        #expect(rig.table.style == .inset && rig.table.selectionHighlightStyle == .regular)
        #expect(rig.scroll.autohidesScrollers && rig.scroll.scrollerStyle == NSScroller.preferredScrollerStyle)
        let inset = rig.scroll.contentInsets
        #expect(inset.top == 0 && inset.bottom == 0 && inset.left == 0 && inset.right == 0)
        let row = rig.coordinator.tableView(rig.table, rowViewForRow: 1)
        #expect(row is PickerRowView)
        for selector in ["drawSelectionInRect:", "drawBackgroundInRect:", "drawSeparatorInRect:"] {
            let native = class_getInstanceMethod(NSTableRowView.self, NSSelectorFromString(selector))!
            let actual = class_getInstanceMethod(PickerRowView.self, NSSelectorFromString(selector))!
            #expect(method_getImplementation(native) == method_getImplementation(actual))
        }
    }
    @Test func returnDoubleClickAndTyping() {
        let model = F.model("latin"), rig = PickerTableRig(model: F.model("latin"))
        var chosen: FaceRecord?
        rig.model.onUse = { chosen = $0 }; rig.table.keyDown(with: pickerKey(36, "\r"))
        #expect(chosen == F.l)
        rig.model.open(F.context("latin"), catalog: F.catalog, status: .init()); rig.coordinator.update()
        rig.table.onFirstClick(2)
        rig.coordinator.handleDoubleClick(row: 2); #expect(chosen == F.z)
        chosen = nil; rig.table.onFirstClick(0); rig.coordinator.handleDoubleClick(row: 0); #expect(chosen == nil)
        model.onUse = { chosen = $0 }
        let host = NSHostingView(rootView: SearchFieldView(model: model))
        host.frame = NSRect(x: 0, y: 640, width: 360, height: 28); rig.window.contentView?.addSubview(host)
        host.layoutSubtreeIfNeeded()
        @MainActor func search(in view: NSView) -> NSSearchField? {
            if let field = view as? NSSearchField { return field }
            return view.subviews.lazy.compactMap { search(in: $0) }.first
        }
        let field = search(in: host)!
        rig.table.model = model; rig.window.makeFirstResponder(rig.table)
        rig.table.keyDown(with: pickerKey(0, "a"))
        #expect(field.stringValue == "a" && model.query == "a")
        #expect((rig.window.firstResponder as? NSTextView)?.delegate as AnyObject? === field)
    }
    @Test func pendingSearchCannotRedirectADoubleClick() {
        let rig = PickerTableRig(model: F.model("latin"))
        defer { rig.cache.removeAll(); rig.window.close() }
        var chosen: FaceRecord?
        rig.model.onUse = { chosen = $0 }
        rig.model.setTypedQuery("zeta")
        rig.table.onFirstClick(1)
        rig.coordinator.handleDoubleClick(row: 1)
        #expect(chosen == nil && rig.model.isOpen && rig.model.currentFace == F.z)
        rig.coordinator.update()
        rig.table.onFirstClick(1)
        rig.coordinator.handleDoubleClick(row: 1)
        #expect(chosen == F.z)
    }
    @Test func filteringBetweenClicksDoesNotUseTheReplacementRow() {
        let rig = PickerTableRig(model: F.model("latin"))
        defer { rig.cache.removeAll(); rig.window.close() }
        var chosen: FaceRecord?
        rig.model.onUse = { chosen = $0 }
        rig.model.setTypedQuery("zeta")
        rig.table.onFirstClick(1)
        rig.model.flushPendingQuery()
        rig.coordinator.update()
        rig.coordinator.handleDoubleClick(row: 1)
        #expect(chosen == nil && rig.model.isOpen && rig.model.currentFace == F.z)
        rig.table.onFirstClick(1)
        rig.coordinator.handleDoubleClick(row: 1)
        #expect(chosen == F.z)
    }
    @Test func selectionScrollsAndPendingTableCallbacksUseTheDisplayedSnapshot() {
        let faces = (0..<40).map { F.make("Family \($0)") }
        let rig = PickerTableRig(model: F.model(catalog: faces))
        rig.model.moveToEnd(); rig.coordinator.update()
        #expect(rig.table.visibleRect.intersects(rig.table.rect(ofRow: 40)))
        rig.model.query = "no matches"
        #expect(rig.coordinator.tableView(rig.table, viewFor: rig.table.tableColumns[0], row: 40) != nil)
        var used = false; rig.model.onUse = { _ in used = true }
        rig.table.onFirstClick(40)
        rig.coordinator.handleDoubleClick(row: 40); #expect(!used)
        rig.coordinator.update(); #expect(rig.table.numberOfRows == 0)
    }
    @Test func unchangedScanKeepsViewportAwayFromSelection() {
        let faces = (0..<40).map { F.make("Family \($0)") }
        let rig = PickerTableRig(model: F.model(catalog: faces))
        defer { rig.cache.removeAll(); rig.window.close() }
        var status = rig.model.status
        status.isScanning = true
        rig.model.statusChanged(status)
        rig.table.scrollRowToVisible(40)
        let origin = rig.table.visibleRect.origin
        let reloads = rig.table.reloadCount
        #expect(origin.y > 0)
        rig.model.statusChanged(.init())
        rig.coordinator.update()
        #expect(rig.table.reloadCount == reloads)
        #expect(rig.table.visibleRect.origin == origin)
        rig.model.query = "Family 0"
        rig.model.query = ""
        rig.coordinator.update()
        #expect(rig.table.reloadCount == reloads)
        #expect(rig.table.visibleRect.origin == origin)
    }
    @Test func resizingWhileBrowsingKeepsTheTopVisibleFamilyAwayFromSelection() {
        let rig = PickerTableRig(model: F.model(catalog: (0..<50).map { F.make("Family \($0)") }))
        defer { rig.cache.removeAll(); rig.window.close() }
        let selected = rig.table.selectedRow
        rig.table.scroll(NSPoint(x: 0, y: rig.table.rect(ofRow: 20).minY + 16))
        let first = rig.table.rows(in: rig.table.visibleRect).location
        #expect(first == 20 && selected < first)
        for scale: CGFloat in [2, 1.25, 1] {
            rig.coordinator.update(textScale: scale)
            rig.draw()
            #expect(rig.table.rows(in: rig.table.visibleRect).location == first)
            #expect(rig.table.selectedRow == selected)
            #expect(abs(rig.table.visibleRect.minY - rig.table.rect(ofRow: first).minY - 16 * scale) < 1)
        }
        rig.model.moveToEnd()
        rig.coordinator.update(textScale: 2)
        #expect(rig.table.visibleRect.intersects(rig.table.rect(ofRow: 50)))
    }
    @Test func enlargingTextKeepsTheVisibleReturnTargetOnScreen() {
        let rig = PickerTableRig(model: F.model(catalog: (0..<40).map { F.make("Family \($0)") }))
        defer { rig.cache.removeAll(); rig.window.close() }
        rig.model.move(by: 8)
        rig.coordinator.update()
        let selected = rig.table.selectedRow
        #expect(selected == 9)
        #expect(rig.table.visibleRect.contains(rig.table.rect(ofRow: selected)))
        for scale: CGFloat in [2, 1.25, 1] {
            rig.coordinator.update(textScale: scale)
            rig.draw()
            #expect(rig.table.selectedRow == selected)
            let row = rig.table.rect(ofRow: selected)
            #expect(rig.table.visibleRect.minY <= row.minY && rig.table.visibleRect.maxY >= row.maxY)
        }
    }

    @Test func editingTextSizeScalesPickerRowsFontsAndPageNavigation() async throws {
        let faces = (0..<20).map { F.make("Family \($0)", names: ["测试黑体"]) }
        let renderer = RecipeTestRenderer()
        let rig = PickerTableRig(model: F.model(catalog: faces), renderer: renderer)
        defer { rig.cache.removeAll(); rig.window.close() }
        let selected = rig.table.selectedRow
        let page = rig.table.visibleRowCount
        let headerHeight = rig.table.rect(ofRow: 0).height
        let rowHeight = rig.table.rect(ofRow: 1).height
        rig.coordinator.update(textScale: 2)
        rig.draw()
        #expect(rig.table.selectedRow == selected)
        #expect(rig.table.rect(ofRow: 0).height == 2 * headerHeight)
        #expect(rig.table.rect(ofRow: 1).height == 2 * rowHeight)
        #expect(rig.model.visibleRowCount() == page / 2)
        try await pickerEventually { Set(renderer.requestedSizes).isSuperset(of: [22, 28, 36]) }
        let reloads = rig.table.reloadCount
        rig.coordinator.update(textScale: 2)
        #expect(rig.table.reloadCount == reloads)
        rig.coordinator.update(textScale: 1)
        #expect(rig.table.rect(ofRow: 1).height == rowHeight)
        #expect(rig.model.visibleRowCount() == page)
    }
    @Test func taggedBilingualNamesKeepTheFullLineInAMinimumSidebar() throws {
        let metrics = PickerRowMetrics(scale: 2)
        let bounds = CGRect(x: 0, y: 0, width: 260 - 24, height: metrics.height)
        let layout = metrics.labels(in: bounds, nativeWidth: 100, tagWidth: 400)
        #expect(layout.namesWidth == bounds.width - 16)
        #expect(layout.familyWidth >= 4 * metrics.family)
        #expect(layout.namesWidth - layout.familyWidth - 8 >= 4 * metrics.detail)
        #expect(layout.namesBaseline - layout.tagBaseline >= metrics.family)
        #expect(layout.tagBaseline - layout.sampleBaseline >= metrics.sample)
        let rig = PickerTableRig(model: F.model(context: F.context("latin", keys: [F.z.key])))
        defer { rig.cache.removeAll(); rig.window.close() }
        rig.scroll.frame.size.width = bounds.width
        rig.coordinator.update(textScale: 2)
        rig.draw()
        let cell = try #require(rig.table.view(atColumn: 0, row: 2, makeIfNecessary: true))
        #expect(cell.toolTip == "Picker Zeta, 测试黑体, in your font")
        let header = try #require(rig.table.view(atColumn: 0, row: 0, makeIfNecessary: true))
        #expect(header.toolTip == "All Latin fonts · 2")
        rig.model.query = "Zeta"
        rig.coordinator.update(textScale: 2)
        rig.draw()
        let filtered = try #require(rig.table.view(atColumn: 0, row: 0, makeIfNecessary: true))
        #expect(filtered.toolTip == "All Latin fonts · 1")
    }
    @Test func arrowMovesSkipTableReloadData() {
        let emptyModel = PickerModel(locale: Locale(identifier: "en_US"))
        #expect(emptyModel.rowsVersion == 0)
        let emptyRig = PickerTableRig(model: emptyModel)
        defer { emptyRig.cache.removeAll(); emptyRig.window.close() }
        #expect(emptyRig.table.reloadCount == 1)

        let faces = (0..<10).map { F.make("Family \($0)") }
        let rig = PickerTableRig(model: F.model(catalog: faces))
        defer { rig.cache.removeAll(); rig.window.close() }
        let reloads = rig.table.reloadCount
        let version = rig.model.rowsVersion
        #expect(reloads >= 1)
        rig.model.move(by: 1); rig.coordinator.update()
        #expect(rig.model.rowsVersion == version)
        #expect(rig.table.reloadCount == reloads)
        #expect(rig.table.selectedRow == 2)
        rig.model.move(by: 2); rig.coordinator.update()
        #expect(rig.table.reloadCount == reloads)
        #expect(rig.table.selectedRow == 4)
        rig.model.query = "Family 9"; rig.coordinator.update()
        #expect(rig.model.rowsVersion == version + 1)
        #expect(rig.table.reloadCount == reloads + 1)
        #expect(rig.table.numberOfRows == 2)
    }
    @Test func voiceOverLabels() {
        let rig = PickerTableRig(model: F.model(context: F.context("latin", keys: [F.z.key])))
        let zeta = rig.table.view(atColumn: 0, row: 2, makeIfNecessary: true)!
        #expect(zeta.accessibilityLabel() == "Picker Zeta, 测试黑体, in your font")
        #expect(zeta.accessibilityHelp() == "Sample: Aa Bb Cc 0123")
        let header = rig.table.view(atColumn: 0, row: 0, makeIfNecessary: true)!
        #expect(header.accessibilityLabel() == "All Latin fonts, 2")
        #expect(PickerText.searchAccessibilityLabel == "Search fonts")
    }
    @Test func filteringToAnEmptyViewportDropsQueuedFonts() {
        let faces = (0..<30).map { F.make("Family \($0)") }
        let rig = PickerTableRig(model: F.model(catalog: faces), renderer: PickerTestRenderer(delay: 0.01))
        defer { rig.cache.removeAll(); rig.window.close() }
        rig.draw()
        #expect(rig.cache.pendingCount > 0)
        rig.model.query = "absent"
        rig.coordinator.update()
        #expect(rig.cache.pendingCount == 0)
    }
    @Test func fontsReadyRedrawsVisibleCellsWithoutPartialTableReload() async throws {
        let renderer = PickerTestRenderer(delay: 0.03)
        let rig = PickerTableRig(model: F.model("latin"), renderer: renderer)
        defer { rig.cache.removeAll(); rig.window.close() }
        rig.draw()
        let cellBefore = try #require(
            rig.table.view(atColumn: 0, row: 1, makeIfNecessary: false) as? FontRowCellView)
        #expect(!cellBefore.drewInOwnFace)
        let invalidate = rig.cache.onFontsReady
        var invalidated = false
        rig.cache.onFontsReady = { keys in
            if keys.contains(F.l.key) {
                cellBefore.needsDisplay = false
                invalidate(keys)
                invalidated = cellBefore.needsDisplay
            } else {
                invalidate(keys)
            }
        }
        try await pickerEventually { invalidated && rig.cache.font(for: F.l, size: 18) != nil }
        #expect(rig.table.partialReloadCount == 0)
        let cellAfter = try #require(
            rig.table.view(atColumn: 0, row: 1, makeIfNecessary: false) as? FontRowCellView)
        #expect(cellBefore === cellAfter)
        rig.draw()
        #expect(cellAfter.drewInOwnFace)
    }
    @Test func changingAFilteredOutFaceRestartsVisibleLoadsWithoutATableUpdate() async throws {
        let temp = try ShellTempDirectory()
        let renderer = PickerTestRenderer()
        let app = AppModel(services: .testing(root: temp.url, defaults: temp.defaults, renderer: renderer))
        app.catalogFaces = F.catalog
        app.openPicker(.init(languageID: "latin"))
        app.picker.query = "Zeta"
        let rig = PickerTableRig(model: app.picker, cache: app.rowFontCache)
        defer { app.cancelPicker(); rig.cache.removeAll(); rig.window.close() }
        rig.draw()
        try await pickerEventually { rig.cache.isIdle && rig.cache.cachedCount > 0 }
        let loads = renderer.count
        let version = app.picker.rowsVersion
        app.catalogFaces.append(F.make("Another Latin"))
        app.picker.catalogChanged(app.catalogFaces, status: app.catalogStatus)
        #expect(app.picker.rowsVersion == version)
        try await pickerEventually { renderer.count > loads && rig.cache.isIdle && rig.cache.cachedCount > 0 }
        rig.draw()
        let cell = try #require(rig.table.view(atColumn: 0, row: 1, makeIfNecessary: false) as? FontRowCellView)
        #expect(cell.drewInOwnFace)
    }
    @Test func outgoingCellsCannotRestartLoadsAndFailuresRemainInDiagnosticsUntilRescan() async throws {
        let temp = try ShellTempDirectory()
        let renderer = PickerTestRenderer(failurePath: F.l.path)
        let app = AppModel(services: .testing(root: temp.url, defaults: temp.defaults, renderer: renderer))
        app.catalogFaces = F.catalog
        app.openPicker(.init(languageID: "latin"))
        let cache = app.rowFontCache
        defer { app.cancelPicker(); cache.removeAll() }
        cache.updateViewport(visible: [F.l, F.z], margin: [], sizes: [14, 18])
        try await pickerEventually { cache.isIdle }
        let failure = PickerText.previewFailure(family: F.l.family, path: F.l.key.description)
        #expect(app.picker.statusHelp == failure)
        #expect(FontPickerView.showsDiagnosticTrigger(statusHelp: app.picker.statusHelp))
        let calls = renderer.count

        app.cancelPicker()
        #expect(cache.font(for: F.z, size: 18) != nil)
        #expect(cache.font(for: F.z, size: 22) == nil)
        cache.updateViewport(visible: [F.z], margin: [], sizes: [22])
        #expect(cache.isIdle && renderer.count == calls)
        app.openPicker(.init(languageID: "latin"))
        #expect(app.picker.statusHelp == failure)
        #expect(cache.font(for: F.l, size: 18) == nil && cache.isIdle)
        var scanning = CatalogStatus()
        scanning.isScanning = true
        app.catalogStatus = scanning
        #expect(app.picker.statusHelp.isEmpty)
    }
    @Test func reopeningValidatesRetainedFilesBeforeDrawing() async throws {
        let fixtures = try PreviewFixtureFonts(), renderer = CountingFontRenderer()
        let app = AppModel(
            services: .testing(root: fixtures.root, defaults: fixtures.temp.defaults, renderer: renderer))
        let face = fixtures.a, file = URL(fileURLWithPath: face.path), cache = app.rowFontCache
        app.catalogFaces = [face]
        defer { app.cancelPicker(); cache.removeAll() }
        func reopen() async throws {
            app.cancelPicker()
            app.openPicker(.init(languageID: "latin"))
            #expect(cache.font(for: face, size: 18) == nil)
            try await pickerEventually { cache.isIdle }
        }
        try await reopen()
        #expect(cache.font(for: face, size: 18) != nil && renderer.fontCalls == 1)
        try await reopen()
        #expect(cache.font(for: face, size: 18) != nil && renderer.fontCalls == 1)
        // Replace the file at the same path without sending a new catalog snapshot.
        try Data(contentsOf: file).write(to: file, options: .atomic)
        try await reopen()
        #expect(cache.font(for: face, size: 18) != nil && renderer.fontCalls == 2)
        try FileManager.default.removeItem(at: file)
        try await reopen()
        #expect(cache.font(for: face, size: 18) == nil && renderer.fontCalls == 3)
        #expect(app.picker.statusHelp == PickerText.previewFailure(family: face.family, path: face.key.description))
    }
    @Test func reopeningInPlaceInvalidatesVisibleCellsEvenWhenTheFileIsGone() async throws {
        let f = try PreviewFixtureFonts()
        let app = AppModel(services: .testing(root: f.root, defaults: f.temp.defaults, renderer: f.renderer))
        let face = f.a
        app.catalogFaces = [face]
        app.openPicker(.init(languageID: "any"))
        let rig = PickerTableRig(model: app.picker, cache: app.rowFontCache)
        defer { app.cancelPicker(); rig.cache.removeAll(); rig.window.close() }
        rig.draw()
        try await pickerEventually { rig.cache.isIdle && rig.cache.isCached(face, size: 18) }
        rig.draw()
        let index = try #require(app.picker.rows.firstIndex { $0.familyRow?.face.key == face.key })
        let cell = try #require(rig.table.view(atColumn: 0, row: index, makeIfNecessary: false) as? FontRowCellView)
        #expect(cell.drewInOwnFace)
        try FileManager.default.removeItem(atPath: face.path)
        let invalidate = rig.cache.onInvalidated
        var redrawn = false
        rig.cache.onInvalidated = {
            cell.needsDisplay = false
            invalidate()
            redrawn = cell.needsDisplay
        }
        app.openPicker(.init(languageID: "any"))
        try await pickerEventually { redrawn && rig.cache.isIdle && !app.picker.statusHelp.isEmpty }
        rig.draw()
        #expect(!cell.drewInOwnFace && !rig.cache.isCached(face, size: 18))
    }
    @Test func staleMetadataCannotHideCachedFailure() async throws {
        let temp = try ShellTempDirectory(), renderer = PickerTestRenderer(failurePath: F.l.path)
        let app = AppModel(services: .testing(root: temp.url, defaults: temp.defaults, renderer: renderer))
        var current = F.l
        current.localNames = ["Updated"]
        current.family = "Updated Family"
        app.catalogFaces = [current]
        app.openPicker(.init(languageID: "latin"))
        let cache = app.rowFontCache
        defer { app.cancelPicker(); cache.removeAll() }
        var stale = F.l
        stale.mtime += 1
        app.picker.recordPreviewFailure(stale)
        #expect(app.picker.statusHelp.isEmpty)
        _ = cache.font(for: F.l, size: 18)
        try await pickerEventually { cache.isIdle }
        #expect(cache.font(for: current, size: 18) == nil && cache.isIdle && renderer.count == 1)
        #expect(
            app.picker.statusHelp == PickerText.previewFailure(family: current.family, path: current.key.description))
    }
    @Test func appModelRetainsRowFontCacheAcrossReopenAndClearsOnRescan() async throws {
        let temp = try ShellTempDirectory()
        let renderer = PickerTestRenderer()
        let app = AppModel(services: .testing(root: temp.url, defaults: temp.defaults, renderer: renderer))
        defer { app.rowFontCache.removeAll() }
        app.catalogFaces = F.catalog

        app.openPicker(.init(languageID: "latin"))
        let firstRig = PickerTableRig(model: app.picker, cache: app.rowFontCache)
        firstRig.draw()
        try await pickerEventually {
            [F.l, F.z].allSatisfy { face in
                [CGFloat(18), 14, 11].allSatisfy { app.rowFontCache.font(for: face, size: $0) != nil }
            }
        }
        let cachedAfterFirstOpen = app.rowFontCache.cachedCount
        let loadsAfterFirstOpen = renderer.count
        #expect(cachedAfterFirstOpen >= 6 && app.picker.indexBuildCount == 1)
        app.cancelPicker()
        firstRig.window.close()

        // Reopening with unchanged catalog keeps cached fonts and does not rebuild PickerRows.Index.
        app.openPicker(.init(languageID: "latin"))
        let secondRig = PickerTableRig(model: app.picker, cache: app.rowFontCache)
        defer { secondRig.window.close() }
        secondRig.draw()
        #expect(app.picker.indexBuildCount == 1)
        #expect(renderer.count == loadsAfterFirstOpen)
        let cell = try #require(
            secondRig.table.view(atColumn: 0, row: 1, makeIfNecessary: false) as? FontRowCellView)
        #expect(cell.drewInOwnFace)

        app.cancelPicker()
        app.receiveSnapshot(ShellSnapshot.make(faces: [F.z], facesRevision: 1))
        #expect(app.rowFontCache.cachedCount == 0)
        app.receiveSnapshot(ShellSnapshot.make(faces: F.catalog, facesRevision: 2))
        app.openPicker(.init(languageID: "latin"))
        #expect(app.rowFontCache.font(for: F.l, size: 18) == nil)
        try await pickerEventually { app.rowFontCache.font(for: F.l, size: 18) != nil }
        #expect(renderer.count > loadsAfterFirstOpen)

        // Starting a catalog rescan clears the hoisted cache.
        var scanning = CatalogStatus()
        scanning.isScanning = true
        app.catalogStatus = scanning
        #expect(app.rowFontCache.cachedCount == 0)
    }
}

@MainActor final class PickerTableRig {
    let window: NSWindow
    let model: PickerModel
    let cache: RowFontCache
    let coordinator: FontListView.Coordinator
    let scroll: NSScrollView
    var table: PickerTableView { coordinator.table }
    init(
        model: PickerModel, renderer: any FPMacServices.FontRendering = PickerTestRenderer(),
        cache: RowFontCache? = nil
    ) {
        NSApplication.shared.setActivationPolicy(.prohibited)
        self.model = model; self.cache = cache ?? RowFontCache(renderer: renderer)
        coordinator = FontListView.Coordinator(model: model, cache: self.cache)
        scroll = coordinator.makeScrollView(); scroll.frame = NSRect(x: 0, y: 0, width: 360, height: 640)
        window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 360, height: 680), styleMask: .borderless, backing: .buffered,
            defer: true)
        window.isReleasedWhenClosed = false; window.contentView?.addSubview(scroll)
        table.frame.size.width = scroll.contentSize.width
        coordinator.update(); window.contentView?.layoutSubtreeIfNeeded()
    }
    func draw() {
        scroll.layoutSubtreeIfNeeded()
        if let bitmap = scroll.bitmapImageRepForCachingDisplay(in: scroll.bounds) {
            scroll.cacheDisplay(in: scroll.bounds, to: bitmap)
        }
    }
}
