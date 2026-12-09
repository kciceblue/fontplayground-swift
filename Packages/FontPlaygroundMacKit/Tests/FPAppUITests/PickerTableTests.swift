import AppKit
import CoreText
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
        rig.coordinator.handleDoubleClick(row: 2); #expect(chosen == F.z)
        chosen = nil; rig.coordinator.handleDoubleClick(row: 0); #expect(chosen == nil)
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
    @Test func selectionScrollsAndPendingTableCallbacksUseTheDisplayedSnapshot() {
        let faces = (0..<40).map { F.make("Family \($0)") }
        let rig = PickerTableRig(model: F.model(catalog: faces))
        rig.model.moveToEnd(); rig.coordinator.update()
        #expect(rig.table.visibleRect.intersects(rig.table.rect(ofRow: 40)))
        rig.model.query = "no matches"
        #expect(rig.coordinator.tableView(rig.table, viewFor: rig.table.tableColumns[0], row: 40) != nil)
        var used = false; rig.model.onUse = { _ in used = true }
        rig.coordinator.handleDoubleClick(row: 40); #expect(!used)
        rig.coordinator.update(); #expect(rig.table.numberOfRows == 0)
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

    @Test func dynamicScalingMetricsAndBaselines() {
        let m100 = PickerRowMetrics(scale: 1.0)
        let m150 = PickerRowMetrics(scale: 1.5)
        let m200 = PickerRowMetrics(scale: 2.0)

        #expect(PickerRowMetrics(scale: 0.5) == m100)
        #expect(PickerRowMetrics(scale: 3.0) == m200)
        #expect(PickerRowMetrics(scale: .nan) == m100)

        #expect(m100.headerSize == 13 && m100.nameSize == 14 && m100.secondarySize == 11 && m100.sampleSize == 18)
        #expect(m150.headerSize == 19.5 && m150.nameSize == 21 && m150.secondarySize == 16.5 && m150.sampleSize == 27)
        #expect(m200.headerSize == 26 && m200.nameSize == 28 && m200.secondarySize == 22 && m200.sampleSize == 36)
        #expect(m100.searchFontSize == 13 && m150.searchFontSize == 19.5 && m200.searchFontSize == 26)

        #expect(m100.headerRowHeight < m150.headerRowHeight && m150.headerRowHeight < m200.headerRowHeight)
        #expect(m100.familyRowHeight < m150.familyRowHeight && m150.familyRowHeight < m200.familyRowHeight)

        for metrics in [m100, m150, m200] {
            let headerFont = CTFontCreateUIFontForLanguage(.system, metrics.headerSize, nil)!
            let nameFont = CTFontCreateUIFontForLanguage(.system, metrics.nameSize, nil)!
            let sampleFont = CTFontCreateUIFontForLanguage(.system, metrics.sampleSize, nil)!

            #expect(metrics.headerBaseline > CTFontGetDescent(headerFont))
            #expect(metrics.headerBaseline + CTFontGetAscent(headerFont) < metrics.headerRowHeight)

            #expect(metrics.nameBaselineFromTop > CTFontGetAscent(nameFont))
            #expect(
                metrics.sampleBaselineFromTop - CTFontGetAscent(sampleFont)
                    > metrics.nameBaselineFromTop + CTFontGetDescent(nameFont))
            #expect(metrics.sampleBaselineFromTop + CTFontGetDescent(sampleFont) < metrics.familyRowHeight)
        }
    }

    @Test func tableHeightsAndVisibleRowCountScale() {
        let faces = (0..<40).map { F.make("Scaled \($0)") }
        let rig = PickerTableRig(model: F.model(catalog: faces))
        let m100 = PickerRowMetrics(scale: 1.0)
        let m150 = PickerRowMetrics(scale: 1.5)
        let m200 = PickerRowMetrics(scale: 2.0)

        #expect(rig.coordinator.tableView(rig.table, heightOfRow: 0) == m100.headerRowHeight)
        #expect(rig.coordinator.tableView(rig.table, heightOfRow: 1) == m100.familyRowHeight)
        #expect(rig.table.familyRowHeight == m100.familyRowHeight)
        let count100 = rig.table.visibleRowCount
        #expect(count100 == Int(640 / m100.familyRowHeight))

        rig.coordinator.update(metrics: m150)
        #expect(rig.coordinator.tableView(rig.table, heightOfRow: 0) == m150.headerRowHeight)
        #expect(rig.coordinator.tableView(rig.table, heightOfRow: 1) == m150.familyRowHeight)
        #expect(rig.table.familyRowHeight == m150.familyRowHeight)
        let count150 = rig.table.visibleRowCount
        #expect(count150 < count100 && count150 == Int(640 / m150.familyRowHeight))
        rig.draw()

        rig.coordinator.update(metrics: m200)
        #expect(rig.coordinator.tableView(rig.table, heightOfRow: 0) == m200.headerRowHeight)
        #expect(rig.coordinator.tableView(rig.table, heightOfRow: 1) == m200.familyRowHeight)
        #expect(rig.table.familyRowHeight == m200.familyRowHeight)
        let count200 = rig.table.visibleRowCount
        #expect(count200 < count150 && count200 == Int(640 / m200.familyRowHeight))
        rig.draw()

        let cell = FontRowCellView(frame: .zero)
        cell.configure(row: rig.model.rows[1], language: Languages.language(.latin), cache: rig.cache, metrics: m200)
        cell.draw(.zero)
        #expect(!cell.drewInOwnFace)
    }

    @Test func rowFontCachePrunesInactiveSizesAndQuantizes() {
        let renderer = PickerTestRenderer()
        let cache = RowFontCache(renderer: renderer, capacity: 64, budgetPerTurn: .seconds(1))
        let m100 = PickerRowMetrics(scale: 1.0)
        let m200 = PickerRowMetrics(scale: 2.0)

        let f1 = cache.font(for: F.l, size: 18.0)
        let f2 = cache.font(for: F.l, size: 18.001)
        #expect(f1 != nil && f1 === f2 && renderer.count == 1)

        cache.prefetch([F.z, F.s], sizes: m100.prefetchSizes)
        #expect(cache.cachedCount == 1 && cache.pendingCount > 0)

        cache.updateActiveSizes(m200.activeFontSizes)
        #expect(cache.cachedCount == 0 && cache.pendingCount == 0)

        #expect(cache.font(for: F.l, size: m200.sampleSize) != nil)
        cache.updateActiveSizes(m200.activeFontSizes)
        #expect(cache.cachedCount == 1)
    }

    @Test func searchFieldGrowsWithScaledFontSize() {
        let model = F.model("latin")
        let rig = PickerTableRig(model: model)
        @MainActor func searchField(in view: NSView) -> NSSearchField? {
            if let field = view as? NSSearchField { return field }
            return view.subviews.lazy.compactMap { searchField(in: $0) }.first
        }
        @MainActor func measure(fontSize: CGFloat) -> (pointSize: CGFloat, height: CGFloat) {
            let host = NSHostingView(rootView: SearchFieldView(model: model, fontSize: fontSize))
            host.frame = NSRect(x: 0, y: 0, width: 360, height: 64)
            rig.window.contentView?.addSubview(host)
            host.layoutSubtreeIfNeeded()
            let field = searchField(in: host)!
            let result = (field.font?.pointSize ?? 0, field.intrinsicContentSize.height)
            host.removeFromSuperview()
            return result
        }
        let m100 = PickerRowMetrics(scale: 1.0)
        let m150 = PickerRowMetrics(scale: 1.5)
        let m200 = PickerRowMetrics(scale: 2.0)
        let s100 = measure(fontSize: m100.searchFontSize)
        let s150 = measure(fontSize: m150.searchFontSize)
        let s200 = measure(fontSize: m200.searchFontSize)
        #expect(s100.pointSize == m100.searchFontSize)
        #expect(s150.pointSize == m150.searchFontSize)
        #expect(s200.pointSize == m200.searchFontSize)
        #expect(s100.height < s150.height && s150.height < s200.height)
    }
}

@MainActor final class PickerTableRig {
    let window: NSWindow
    let model: PickerModel
    let cache: RowFontCache
    let coordinator: FontListView.Coordinator
    let scroll: NSScrollView
    var table: PickerTableView { coordinator.table }
    init(model: PickerModel, renderer: any FPMacServices.FontRendering = PickerTestRenderer()) {
        NSApplication.shared.setActivationPolicy(.prohibited)
        self.model = model; cache = RowFontCache(renderer: renderer)
        coordinator = FontListView.Coordinator(model: model, cache: cache)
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
