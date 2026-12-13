import AppKit
import FPCore
import Testing

@testable import FPAppUI

@MainActor struct AccessibilityTextTests {
    @Test("UI-13: custom controls expose meaningful labels") func ui13LabelsForCustomControls() throws {
        #expect(RecipeText.moreActionsAccessibilityLabel(family: "PingFang SC") == "More actions for PingFang SC")
        #expect(
            RecipeText.dotAccessibilityLabel(index: 1, locale: Locale(identifier: "en"))
                == "Font #2, double underline in Colour by Font"
        )
        #expect(
            RecipeText.dotAccessibilityLabel(
                index: 1, family: "PingFang SC", style: "Regular", locale: Locale(identifier: "en"))
                == "Font #2, double underline — PingFang SC Regular"
        )
        #expect(
            RecipeText.cardAccessibilityLabel(role: "MAIN FONT", family: "Helvetica", style: "Regular")
                == "MAIN FONT: Helvetica Regular")
        #expect(PickerText.searchAccessibilityLabel == "Search fonts" && PickerText.tableLabel == "Fonts")
        #expect(
            PickerText.rowAccessibilityLabel(family: "Helvetica", nativeName: "", inRecipe: true)
                == "Helvetica, in your font")
        #expect(
            PickerText.rowAccessibilityLabel(family: "PingFang SC", nativeName: "苹方", inRecipe: true)
                == "PingFang SC, 苹方, in your font")
        #expect(PickerText.sampleHelp("abc") == "Sample: abc")
        #expect(PickerText.headerAccessibilityLabel("All Chinese fonts · 37") == "All Chinese fonts, 37")
        #expect(
            PickerText.diagnosticsTitle == "Font Diagnostics"
                && PickerText.diagnosticsAccessibilityHint == "Show font diagnostics")
        #expect(PreviewText.editorAccessibilityLabel == "Preview text")
        #expect(
            PreviewText.sizeAccessibilityLabel == "Preview size"
                && PreviewText.sizeAccessibilityValue(30) == "30 points")
        #expect(PreviewText.colourByFont == "Colour by Font" && PreviewText.sampleText == "Sample Text")
        #expect(
            PreviewText.sampleInputLabels("Mixed (English, Chinese, Japanese)")
                == ["Mixed (English, Chinese, Japanese)", "Sample Text"])
        #expect(PreviewText.sampleInputLabels("Custom Text") == ["Custom Text", "Sample Text"])
        #expect(PreviewText.builtBadgeAccessibilityLabel == "Showing the built font")
        #expect(BuildText.nameAccessibilityLabel == "Font name" && BuildText.styleAccessibilityLabel == "Style name")
        #expect(
            BuildText.fullPath == "Full Path" && BuildText.savedPathTitle == "Saved Path"
                && BuildText.fullPathAccessibilityHint == "Show full saved path")
        #expect(
            BuildText.progressAccessibilityLabel == "Building your font"
                && BuildText.progressAccessibilityValue(0.45) == "45 percent"
                && BuildText.progressInProgressAccessibilityValue == "In progress")
        #expect(
            ShellText.dismiss == "Dismiss" && ShellText.showAdvanced == "Show Advanced"
                && ShellText.hideAdvanced == "Hide Advanced")
        #expect(
            ShellText.addFontFolderAccessibilityLabel == "Add Font Folder"
                && ShellText.removeFolderAccessibilityLabel == "Remove Selected Folder")
        let rig = try ShellRig(), model = AppModel(services: rig.services)
        model.edit { $0.add(ShellFaces.make(text: "a")) }
        let row = try #require(AdvancedIntents.state(model).rows.first)
        #expect(row.label == ModelText.groupLabel(row.id) && !row.drawnByText.isEmpty)
        #expect(SizePercentText.rangeInstruction == "10% to 1000%")
        #expect(SizePercentText.rangeAccessibilityHint == "Allowed range: 10% to 1000%.")
        #expect(SizePercentText.emptyError == "Type a size from 10% to 1000%.")
        #expect(SizePercentText.nonNumericError == "Use a whole number from 10% to 1000%.")
        #expect(SizePercentText.belowMinimumError == "Size must be at least 10%.")
        #expect(SizePercentText.aboveMaximumError == "Size must be at most 1000%.")
        #expect(RecipeText.sizeHelp.contains("10% to 1000%"))
        #expect(AdvancedText.defaultSizeHelp.contains("10% to 1000%"))
    }
}
