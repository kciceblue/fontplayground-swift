import AppKit
import FPCore
import SwiftUI
import Testing

@testable import FPAppUI

@MainActor struct SizePercentFieldTests {
    @Test func validBoundsParseSuccessfully() {
        #expect(SizePercentValidation.parse("10") == .success(10))
        #expect(SizePercentValidation.parse("100") == .success(100))
        #expect(SizePercentValidation.parse("1000") == .success(1000))
        #expect(SizePercentValidation.parse(" 250 \n") == .success(250))
        #expect(SizePercentValidation.parse("+100") == .success(100))
    }

    @Test func belowMinimumFailsWithoutClamping() {
        #expect(SizePercentValidation.parse("9") == .failure(.belowMinimum))
        #expect(SizePercentValidation.parse("0") == .failure(.belowMinimum))
        #expect(SizePercentValidation.parse("-5") == .failure(.belowMinimum))
        #expect(SizePercentValidation.parse("-99999999999999999999999") == .failure(.belowMinimum))
    }

    @Test func aboveMaximumFailsWithoutClamping() {
        #expect(SizePercentValidation.parse("1001") == .failure(.aboveMaximum))
        #expect(SizePercentValidation.parse("99999999999999999999999") == .failure(.aboveMaximum))
    }

    @Test func nonNumericAndEmptyInputsFailWithTypedErrors() {
        #expect(SizePercentValidation.parse("abc") == .failure(.nonNumeric))
        #expect(SizePercentValidation.parse("12.5") == .failure(.nonNumeric))
        #expect(SizePercentValidation.parse("100%") == .failure(.nonNumeric))
        #expect(SizePercentValidation.parse("-") == .failure(.nonNumeric))
        #expect(SizePercentValidation.parse("+") == .failure(.nonNumeric))
        #expect(SizePercentValidation.parse("") == .failure(.empty))
        #expect(SizePercentValidation.parse("   \t\n") == .failure(.empty))
    }

    @Test func localeFormattedWholeNumbersParseLikeTheOldNumberField() {
        let english = Locale(identifier: "en_US"), german = Locale(identifier: "de_DE")
        #expect(SizePercentValidation.parse("1,000", locale: english) == .success(1000))
        #expect(SizePercentValidation.parse("1.000", locale: german) == .success(1000))
        #expect(SizePercentValidation.parse("1,001", locale: english) == .failure(.aboveMaximum))
        #expect(SizePercentValidation.parse("１２０", locale: english) == .success(120))
        #expect(SizePercentValidation.parse("1,0,0", locale: english) == .failure(.nonNumeric))
        #expect(SizePercentValidation.parse("12.5", locale: english) == .failure(.nonNumeric))
        #expect(SizePercentValidation.parse("12,5", locale: german) == .failure(.nonNumeric))
        #expect(SizePercentValidation.parse("100abc", locale: english) == .failure(.nonNumeric))
        var state = SizePercentFieldState(committed: 100)
        state.draft = "1,000"
        #expect(state.commit(locale: english).committedValue == 1000)
        #expect(state.draft == "1000" && state.error == nil)
    }

    @Test func startOverRecreatesTheDefaultSizeFieldButOtherEditsKeepIt() {
        var withFont = Recipe()
        withFont.add(ShellFaces.make())
        var reset = withFont
        reset.reset()
        #expect(AdvancedInspectorView.startedOver(from: withFont, to: reset))
        var bolder = withFont
        bolder.setDefaults(weight: 700, scale: 1)
        #expect(!AdvancedInspectorView.startedOver(from: withFont, to: bolder))
        var newSample = reset
        newSample.setSampleText("xyz")
        #expect(!AdvancedInspectorView.startedOver(from: reset, to: newSample))
    }

    @Test func invalidCommitPreservesDraftAndDeduplicatesAnnouncements() {
        var state = SizePercentFieldState(committed: 100)
        state.draft = "abc"
        let first = state.commit()
        #expect(first.committedValue == nil)
        #expect(first.announcement == SizePercentText.nonNumericError)
        #expect(state.committed == 100)
        #expect(state.draft == "abc")
        #expect(state.error == .nonNumeric)

        let repeatCommit = state.commit()
        #expect(repeatCommit.committedValue == nil)
        #expect(repeatCommit.announcement == nil)
        #expect(state.error == .nonNumeric)

        state.draft = "5"
        let changedError = state.commit()
        #expect(changedError.committedValue == nil)
        #expect(changedError.announcement == SizePercentText.belowMinimumError)
        #expect(state.committed == 100)
        #expect(state.draft == "5")
        #expect(state.error == .belowMinimum)

        state.draft = "120"
        let recovered = state.commit()
        #expect(recovered.committedValue == 120)
        #expect(recovered.announcement == nil)
        #expect(state.committed == 120)
        #expect(state.draft == "120")
        #expect(state.error == nil)
    }

    @Test func stepperOrExternalSyncClearsPriorError() {
        var state = SizePercentFieldState(committed: 100)
        state.draft = "1001"
        _ = state.commit()
        #expect(state.error == .aboveMaximum)
        #expect(state.draft == "1001")

        state.syncFromExternal(105)
        #expect(state.committed == 105)
        #expect(state.draft == "105")
        #expect(state.error == nil)
    }

    @Test func revertRestoresCommittedValueAndClearsError() {
        var state = SizePercentFieldState(committed: 120)
        state.draft = ""
        _ = state.commit()
        #expect(state.error == .empty)

        state.revert()
        #expect(state.committed == 120)
        #expect(state.draft == "120")
        #expect(state.error == nil)
    }

    @Test func restoredOutOfRangeValueDisplaysWithoutTrappingAndValidatesOnCommit() {
        var state = SizePercentFieldState(committed: 2000)
        #expect(state.draft == "2000")
        #expect(state.error == nil)

        let result = state.commit()
        #expect(result.committedValue == nil)
        #expect(result.announcement == SizePercentText.aboveMaximumError)
        #expect(state.error == .aboveMaximum)
    }

    @Test func rendersWithinNarrowInspectorWidth() {
        _ = NSApplication.shared.setActivationPolicy(.prohibited)
        // The production row: no fixed frame, so the fitting width is what its label and controls need. The
        // inspector's minimum is 260 pt and the grouped form takes about 40 pt of insets.
        let host = NSHostingView(
            rootView: LabeledContent(AdvancedText.defaultSize) {
                SizePercentField(
                    title: AdvancedText.defaultSize,
                    value: 100,
                    step: 1,
                    helpText: AdvancedText.defaultSizeHelp,
                    accessibilityLabel: AdvancedText.defaultSize,
                    alignment: .trailing,
                    announce: { _ in },
                    onCommit: { _ in }
                )
            }
        )
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 220, height: 80), styleMask: [.borderless], backing: .buffered,
            defer: true)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        #expect(host.fittingSize.width > 0 && host.fittingSize.width <= 220, "\(host.fittingSize)")
        #expect(!window.isVisible)
    }
}
