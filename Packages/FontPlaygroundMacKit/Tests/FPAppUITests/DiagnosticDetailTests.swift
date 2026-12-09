import AppKit
import FPCore
import Foundation
import SwiftUI
import Testing

@testable import FPAppUI

@MainActor struct DiagnosticDetailTests {
    @Test func pickerDiagnosticTriggerTracksStatusHelp() {
        #expect(!FontPickerView.showsDiagnosticTrigger(statusHelp: ""))
        #expect(!FontPickerView.showsDiagnosticTrigger(statusHelp: "   \n  "))
        #expect(FontPickerView.showsDiagnosticTrigger(statusHelp: "/x/bad.ttf: TTLibError: bad"))

        let model = PickerModel(locale: Locale(identifier: "en_US"))
        model.open(PickerTestFaces.context(), catalog: PickerTestFaces.catalog, status: CatalogStatus())
        #expect(!FontPickerView.showsDiagnosticTrigger(statusHelp: model.statusHelp))

        var unreadable = CatalogStatus()
        unreadable.unreadable = [.init(path: "/x/bad.ttf", message: "TTLibError: bad")]
        model.catalogChanged(PickerTestFaces.catalog, status: unreadable)
        #expect(FontPickerView.showsDiagnosticTrigger(statusHelp: model.statusHelp))

        var hiddenOnly = CatalogStatus()
        hiddenOnly.hiddenCount = 2
        model.catalogChanged(PickerTestFaces.catalog, status: hiddenOnly)
        #expect(FontPickerView.showsDiagnosticTrigger(statusHelp: model.statusHelp))

        model.catalogChanged(PickerTestFaces.catalog, status: CatalogStatus())
        #expect(!FontPickerView.showsDiagnosticTrigger(statusHelp: model.statusHelp))
    }

    @Test func actionBarSavedDetailPathRequiresSavedStateAndURL() {
        let url = URL(fileURLWithPath: "/Users/example/Documents/Very Long Folder/MyFont.ttf")
        #expect(ActionBarView.savedDetailPath(state: .idle, savedURL: url) == nil)
        #expect(ActionBarView.savedDetailPath(state: .installed, savedURL: url) == nil)
        #expect(ActionBarView.savedDetailPath(state: .cancelled, savedURL: url) == nil)
        #expect(ActionBarView.savedDetailPath(state: .saved, savedURL: nil) == nil)
        #expect(ActionBarView.savedDetailPath(state: .saved, savedURL: url) == url.path)
    }

    @Test func diagnosticViewsAndReportSheetRenderOffscreen() throws {
        let rig = try ShellRig()
        let detail = NSHostingController(
            rootView: DiagnosticDetailButton(
                title: BuildText.details,
                popoverTitle: PickerText.diagnosticsTitle,
                detailText: "/x/bad.ttf: TTLibError: bad",
                accessibilityLabel: PickerText.diagnosticsAccessibilityLabel,
                system: rig.services.system
            )
        )
        let detailSize = detail.sizeThatFits(in: CGSize(width: 400, height: 100))
        #expect(detailSize.width > 0 && detailSize.height > 0)

        let report = NSHostingController(
            rootView: ReportSheet(text: "Font: Test\nCharacters: 10", system: rig.services.system)
        )
        let reportSize = report.sizeThatFits(in: CGSize(width: 650, height: 520))
        #expect(reportSize.width >= 520 && reportSize.height >= 360)
    }

    @Test func pickerWithDiagnosticsKeepsMinimumWindowHeight() throws {
        let fixtures = try PreviewFixtureFonts()
        let model = fixtures.model([fixtures.a, fixtures.b], text: "abc 1, 漢")
        var status = CatalogStatus()
        status.unreadable = [.init(path: "/x/bad.ttf", message: "TTLibError: bad")]
        status.hiddenCount = 3
        model.catalogFaces = [fixtures.a, fixtures.b]
        model.catalogStatus = status
        model.setLaunchPhase(.ready)
        defer {
            model.terminated = true
            model.autosaveTask?.cancel()
            model.preferenceTask?.cancel()
        }

        model.openPicker(PickRequest(languageID: "southeast_asian"))
        #expect(FontPickerView.showsDiagnosticTrigger(statusHelp: model.picker.statusHelp))
        let minimum = NSHostingController(rootView: FontPickerView(model: model)).sizeThatFits(in: .zero)
        #expect(minimum.height <= MainWindowGeometry.minContentSize.height)
        model.cancelPicker()
    }
}
