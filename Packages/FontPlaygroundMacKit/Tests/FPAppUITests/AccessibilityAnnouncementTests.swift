import AppKit
import FPCore
import FPEngineClient
import FPMacServices
import Foundation
import SwiftUI
import Testing

@testable import FPAppUI

@MainActor struct AccessibilityAnnouncementTests {
    @Test func coordinatorSuppressesEmptyDeduplicatesAndDebounces() async throws {
        let system = ShellFakeSystemActions()
        let clock = ManualClock()
        let coordinator = AccessibilityAnnouncementCoordinator(system: system, clock: clock)

        // Empty and whitespace-only messages are suppressed.
        coordinator.announce("", priority: .medium, channel: .notice)
        coordinator.announce("   \n\t ", priority: .high, channel: .notice)
        #expect(system.announcements.isEmpty)

        // Consecutive identical messages on the same channel are deduplicated.
        coordinator.announce("First notice", priority: .medium, channel: .notice)
        coordinator.announce("First notice", priority: .medium, channel: .notice)
        #expect(system.announcements == [.init(message: "First notice", priority: .medium)])

        // Same text on a different channel is announced, and clearing allows re-announcement.
        coordinator.announce("First notice", priority: .high, channel: .buildStatus)
        coordinator.clear(.notice)
        coordinator.announce("First notice", priority: .medium, channel: .notice)
        #expect(
            system.announcements == [
                .init(message: "First notice", priority: .medium),
                .init(message: "First notice", priority: .high),
                .init(message: "First notice", priority: .medium),
            ])

        // Debounce waits 400 ms and coalesces rapid updates to the latest message.
        system.announcements.removeAll()
        coordinator.announceDebounced("First filter", priority: .low, channel: .pickerFilter)
        try await pickerEventually { clock.waiting == [.milliseconds(400)] }
        clock.advance(by: .milliseconds(200))
        #expect(system.announcements.isEmpty)

        coordinator.announceDebounced("Second filter", priority: .low, channel: .pickerFilter)
        try await pickerEventually { clock.waiting == [.milliseconds(400)] && clock.cancelled == 1 }
        clock.advance(by: .milliseconds(399))
        #expect(system.announcements.isEmpty && clock.waiting == [.milliseconds(1)])

        clock.advance(by: .milliseconds(1))
        try await pickerEventually { system.announcements.count == 1 }
        #expect(system.announcements == [.init(message: "Second filter", priority: .low)])

        // Cancelling a channel or all channels prevents pending debounced messages from firing.
        system.announcements.removeAll()
        coordinator.announceDebounced("Cancelled filter", priority: .low, channel: .pickerFilter)
        try await pickerEventually { clock.waiting == [.milliseconds(400)] }
        coordinator.cancel(.pickerFilter)
        #expect(clock.waiting.isEmpty && clock.cancelled == 2)
        clock.advance(by: .seconds(1))
        #expect(system.announcements.isEmpty)

        coordinator.announceDebounced("Terminated warning", priority: .high, channel: .missingGlyphs)
        try await pickerEventually { clock.waiting == [.milliseconds(400)] }
        coordinator.cancelAll()
        #expect(clock.waiting.isEmpty && clock.cancelled == 3)
        clock.advance(by: .seconds(1))
        #expect(system.announcements.isEmpty)

        // `cancel` drops pending speech only, so a repeat of the last text stays quiet; `clear` also forgets it.
        let note = RecordedAnnouncement(message: "Note", priority: .medium)
        coordinator.announce("Note", priority: .medium, channel: .missingGlyphs)
        coordinator.announceDebounced("Other", priority: .medium, channel: .missingGlyphs)
        try await pickerEventually { clock.waiting == [.milliseconds(400)] }
        coordinator.cancel(.missingGlyphs)
        #expect(clock.waiting.isEmpty && clock.cancelled == 4)
        coordinator.announce("Note", priority: .medium, channel: .missingGlyphs)
        #expect(system.announcements == [note])
        coordinator.clear(.missingGlyphs)
        coordinator.announce("Note", priority: .medium, channel: .missingGlyphs)
        #expect(system.announcements == [note, note])

        // `cancel(_:keepingMemoryOf:)` keeps the last text only while it is still the current one.
        coordinator.announceDebounced("Other", priority: .medium, channel: .missingGlyphs)
        try await pickerEventually { clock.waiting == [.milliseconds(400)] }
        coordinator.cancel(.missingGlyphs, keepingMemoryOf: "Note")
        #expect(clock.waiting.isEmpty && clock.cancelled == 5)
        coordinator.announce("Note", priority: .medium, channel: .missingGlyphs)
        #expect(system.announcements == [note, note])
        coordinator.cancel(.missingGlyphs, keepingMemoryOf: nil)
        coordinator.announce("Note", priority: .medium, channel: .missingGlyphs)
        #expect(system.announcements == [note, note, note])
    }

    @Test func buildProgressStagesAndOutcomesAnnounceWithExpectedPriorities() async throws {
        // The rig's sample text has characters no fixture covers. A manual clock keeps that debounced
        // high-priority note out of the exact build-channel lists below however long the build steps take.
        let rig = try BuildTestRig(clock: ManualClock())
        defer { rig.cleanup() }
        rig.system.announcements.removeAll()

        // Start install: distinct stages announce at low priority; raw fraction ticks do not repeat.
        await rig.startInstall()
        rig.engine.emitProgress(.validate, 0.1)
        rig.engine.emitProgress(.validate, 0.2)
        rig.engine.emitProgress(.validate, 0.3)
        rig.engine.emitProgress(.merge, 0.5)
        rig.engine.emitProgress(.merge, 0.8)
        try await pickerEventually {
            rig.system.announcements.contains(
                .init(message: BuildText.buildingStatus(StageText.lowerFirst(BuildText.merge)), priority: .low))
        }

        let validateStatus = BuildText.buildingStatus(StageText.lowerFirst(BuildText.validate))
        let mergeStatus = BuildText.buildingStatus(StageText.lowerFirst(BuildText.merge))
        #expect(rig.system.announcements.filter { $0.message == validateStatus }.count == 1)
        #expect(rig.system.announcements.filter { $0.message == mergeStatus }.count == 1)
        #expect(rig.system.announcements.allSatisfy { $0.priority == .low })

        // Finish install: announces built-font preview mode and installed outcome at medium priority.
        try await rig.finishInstall()
        #expect(
            rig.system.announcements.contains(
                .init(message: PreviewText.builtBadgeAccessibilityLabel, priority: .medium)))
        #expect(
            rig.system.announcements.contains(
                .init(message: BuildText.installedStatus("Test Mix Regular"), priority: .medium)))

        // Save a copy: announces saved status at medium priority.
        rig.system.announcements.removeAll()
        let copyURL = rig.temp.url.appendingPathComponent("Out.ttf")
        try await rig.save(copyURL)
        #expect(
            rig.system.announcements.contains(
                .init(
                    message: BuildText.savedStatus(ShellText.shortPath(copyURL.path, home: NSHomeDirectory())),
                    priority: .medium)))

        // Uninstall: announces removal outcome at medium priority.
        rig.system.announcements.removeAll()
        await rig.installer.scriptUninstall(.success(.movedToTrash(nil)))
        rig.build.uninstall()
        await shellEventually { rig.build.installed == nil }
        #expect(rig.system.announcements == [.init(message: BuildText.removed, priority: .medium)])
    }

    @Test func buildCancellationFailureValidationAndMissingEngineAnnounce() async throws {
        let rig = try BuildTestRig(clock: ManualClock())
        defer { rig.cleanup() }
        rig.system.announcements.removeAll()

        // Cancellation announces stopping at low priority and cancelled at medium priority.
        await rig.startInstall()
        rig.build.cancel()
        await shellEventually { rig.build.state == .cancelled }
        #expect(
            rig.system.announcements.contains(
                .init(
                    message: BuildText.buildingStatus(StageText.lowerFirst(BuildText.stopping)),
                    priority: .low)))
        #expect(rig.system.announcements.contains(.init(message: BuildText.cancelled, priority: .medium)))

        // Build failure announces at high priority.
        rig.system.announcements.removeAll()
        await rig.startInstall()
        rig.engine.fail(.timedOut(after: .seconds(1), stderrTail: ""))
        await rig.failed()
        #expect(
            rig.system.announcements.contains(
                .init(message: BuildText.buildError(BuildText.timedOut), priority: .high)))

        // Validation problems announce at medium priority, since typing triggers them and high-priority speech
        // would interrupt VoiceOver's echo of the keystrokes. They deduplicate while unchanged.
        rig.system.announcements.removeAll()
        rig.model.edit { $0.setStyle(".Hidden", byUser: true) }
        #expect(rig.system.announcements == [.init(message: BuildText.styleLeadingDot, priority: .medium)])
        rig.model.edit { $0.setStyle(".StillHidden", byUser: true) }
        #expect(rig.system.announcements.count == 1)

        // Fixing and re-introducing the problem announces again.
        rig.model.edit { $0.setStyle("Regular", byUser: true) }
        rig.model.edit { $0.setStyle(".Again", byUser: true) }
        #expect(rig.system.announcements.count == 2)

        // An unavailable engine is spoken by its notice (engineGoingUnavailableIsAnnouncedOnce), not by the status
        // change. The action bar then shows only the engine problem, so recipe problems stay quiet too.
        rig.system.announcements.removeAll()
        rig.model.edit { $0.setStyle("Regular", byUser: true) }
        rig.model.setEngineStatus(.unavailable("missing"))
        rig.model.edit { $0.setStyle(".Hidden", byUser: true) }
        #expect(rig.bar.status == BuildText.engineMissing)
        #expect(rig.system.announcements.isEmpty)

        // The engine coming back shows the recipe problem in the bar again, so it is spoken again.
        rig.model.setEngineStatus(.available(Self.hello))
        #expect(rig.bar.status == BuildText.styleLeadingDot)
        #expect(rig.system.announcements == [.init(message: BuildText.styleLeadingDot, priority: .medium)])
    }

    static let hello = EngineHello(
        fpengineVersion: "0.1.0", python: "3.12", fonttools: "4", platform: "darwin", capabilities: ["scan", "forge"])

    @Test func engineGoingUnavailableIsAnnouncedOnce() async throws {
        let rig = try ShellRig()
        rig.engine.helloResult = .failure(.helperNotFound(searched: []))
        let model = AppModel(services: rig.services, clock: ManualClock())
        defer { model.prepareForTermination() }
        await model.start()
        await shellEventually { if case .unavailable = model.engineStatus { true } else { false } }
        let notice = try #require(model.notices.first { $0.kind == .engineUnavailable })

        // The notice speaks; the engine status change before it does not repeat the news.
        #expect(
            rig.system.announcements.filter { $0.message == notice.text } == [
                .init(message: notice.text, priority: .high)
            ])
        #expect(!rig.system.announcements.contains { $0.message == BuildText.engineMissing })

        // Nor do later edits, though the action bar keeps showing the engine problem.
        model.edit { $0.add(ShellFaces.make()) }
        model.edit { $0.setStyle(".Hidden", byUser: true) }
        #expect(!rig.system.announcements.contains { $0.message == BuildText.engineMissing })
        #expect(!rig.system.announcements.contains { $0.message == BuildText.styleLeadingDot })
    }

    @Test func engineUnavailableFromTheCheckAndTheCatalogIsAnnouncedOnce() async throws {
        // AC-501-32's launch: the engine check fails, then so does the first catalog refresh, each with its own
        // reason. The banner takes the later reason; VoiceOver hears the news once, not again in other words.
        let rig = try ShellRig()
        rig.engine.helloResult = .failure(.helperNotFound(searched: []))
        let model = AppModel(services: rig.services, clock: ManualClock())
        defer { model.prepareForTermination() }
        await model.start()
        await shellEventually {
            await rig.catalog.refreshModes.count == 1 && model.notices.contains { $0.kind == .engineUnavailable }
        }
        let checkText = ShellText.engineUnavailable(reason: "its files are missing from the app")
        #expect(model.notices.map(\.text) == [checkText])
        await rig.catalog.failRefresh(CatalogError.engineUnavailable("x"))
        await shellEventually { model.launchPhase == .ready }
        #expect(model.notices.map(\.text) == [ShellText.engineUnavailable(reason: "x")])
        #expect(rig.system.announcements == [.init(message: checkText, priority: .high)])

        // Dismissed, the banner speaks again when the engine is reported unavailable once more.
        model.dismissNotice(try #require(model.notices.first).id)
        model.postEngineUnavailable("y")
        #expect(
            rig.system.announcements == [
                .init(message: checkText, priority: .high),
                .init(message: ShellText.engineUnavailable(reason: "y"), priority: .high),
            ])
    }

    @Test func engineUnavailableFromTheCatalogAndThenTheCheckIsAnnouncedOnce() async throws {
        // The same launch in the other order: the first catalog refresh fails before the engine check answers.
        let rig = try ShellRig()
        rig.engine.helloResult = .failure(.helperNotFound(searched: []))
        rig.engine.holdHello()
        let model = AppModel(services: rig.services, clock: ManualClock())
        defer { model.prepareForTermination() }
        await model.start()
        await shellEventually { await rig.catalog.refreshModes.count == 1 }
        await rig.catalog.failRefresh(CatalogError.engineUnavailable("x"))
        await shellEventually { model.launchPhase == .ready }
        let catalogText = ShellText.engineUnavailable(reason: "x")
        #expect(model.notices.map(\.text) == [catalogText])
        rig.engine.releaseHello()
        await shellEventually { if case .unavailable = model.engineStatus { true } else { false } }
        let checkText = ShellText.engineUnavailable(reason: "its files are missing from the app")
        #expect(model.notices.map(\.text) == [checkText])
        #expect(rig.system.announcements == [.init(message: catalogText, priority: .high)])

        // Only the launch pair is merged: a later report with a new reason, here a failed Rescan, is spoken.
        model.rescanFonts()
        await shellEventually { await rig.catalog.refreshModes.count == 2 }
        await rig.catalog.failRefresh(CatalogError.engineUnavailable("z"))
        let rescanText = ShellText.engineUnavailable(reason: "z")
        await shellEventually { model.notices.map(\.text) == [rescanText] }
        #expect(
            rig.system.announcements == [
                .init(message: catalogText, priority: .high), .init(message: rescanText, priority: .high),
            ])
    }

    @Test func aCatalogWarningReplacingAnEngineUnavailableBannerIsAnnounced() async throws {
        // A failed Rescan shows the engine-unavailable banner; installing then can't refresh the font list. The
        // install's warning takes the same banner with new text, and VoiceOver hears it.
        let r = try BuildTestRig(clock: ManualClock()); defer { r.cleanup() }
        r.model.rescanFonts()
        await shellEventually { await r.catalog.refreshModes.count == 1 }
        await r.catalog.failRefresh(CatalogError.engineUnavailable("scan stopped"))
        let rescanText = ShellText.engineUnavailable(reason: "scan stopped")
        await shellEventually { r.model.notices.contains { $0.text == rescanText } }
        await r.catalog.scriptNoteInstalledError(ShellTestError("scan failed"))
        try await r.install()
        let warning = BuildText.installedCatalogWarning("scan failed")
        #expect(r.model.notices.filter { $0.kind == .engineUnavailable }.map(\.text) == [warning])
        #expect(
            r.system.announcements.filter { $0.priority == .high } == [
                .init(message: rescanText, priority: .high), .init(message: warning, priority: .high),
            ])
    }

    @Test func noticesAnnounceBySeverityAndResetAfterDismiss() throws {
        let rig = try ShellRig()
        let model = AppModel(services: rig.services)
        defer { model.prepareForTermination() }

        // Informational notices use medium priority.
        let info = AppNotice(kind: .fileDropped, text: ShellText.fileDropped)
        model.postNotice(info)
        #expect(rig.system.announcements == [.init(message: ShellText.fileDropped, priority: .medium)])

        // Error/warning notices use high priority.
        let error = AppNotice(kind: .engineUnavailable, text: ShellText.engineUnavailable(reason: "stopped"))
        model.postNotice(error)
        #expect(
            rig.system.announcements.last
                == .init(message: ShellText.engineUnavailable(reason: "stopped"), priority: .high))

        // Consecutive identical notices are deduplicated; dismissing lets it announce again.
        model.postNotice(error)
        #expect(rig.system.announcements.count == 2)
        model.dismissNotice(error.id)
        model.postNotice(error)
        #expect(rig.system.announcements.count == 3)
    }

    @Test func previewTrialAndDebouncedMissingGlyphsAnnounce() async throws {
        let rig = try ShellRig()
        let clock = ManualClock()
        let model = AppModel(services: rig.services, clock: clock)
        defer { model.prepareForTermination() }

        let latin = ShellFaces.make("Fixture Latin", path: "/fixture/latin.ttf", text: "abc")
        model.edit {
            $0.add(latin)
            $0.setSampleText("abc")
        }
        clock.advance(by: .milliseconds(400))
        rig.system.announcements.removeAll()

        // Trial banner announces at low priority with deduplication.
        let banner = PickerText.trialBanner(family: "Fixture Latin", languageID: nil, replacedFamily: nil, first: true)
        let trial = PreviewTrial(mix: model.recipe.mix(), banner: banner)
        model.trial = trial
        model.trial = trial
        #expect(rig.system.announcements == [.init(message: banner, priority: .low)])
        model.trial = nil
        rig.system.announcements.removeAll()

        // Typing uncovered text debounces MissingNoteStrip announcements by 400 ms, at medium priority so they don't
        // interrupt VoiceOver's echo of the typing.
        model.recipe.setSampleText("abc 漢")
        try await pickerEventually { clock.waiting == [.milliseconds(400)] }
        clock.advance(by: .milliseconds(399))
        #expect(rig.system.announcements.isEmpty)

        model.recipe.setSampleText("abc 漢字")
        try await pickerEventually { clock.waiting == [.milliseconds(400)] }
        clock.advance(by: .milliseconds(400))
        try await pickerEventually { rig.system.announcements.count == 1 }

        let expectedMissing = try #require(
            PreviewText.missingNote(model.previewConfiguration, text: model.recipe.sampleText)?.text)
        #expect(rig.system.announcements == [.init(message: expectedMissing, priority: .medium)])
        // The announcement read the note through the memo MissingNoteStrip uses, so the strip finds it computed.
        let evaluations = model.missingNoteEvalCount
        #expect(model.missingNote()?.text == expectedMissing)
        #expect(model.missingNoteEvalCount == evaluations)
    }

    @Test func pickerFilterDebounceScanLifecycleAndCloseCancellation() async throws {
        let rig = try ShellRig()
        let clock = ManualClock()
        let model = AppModel(services: rig.services, clock: clock)
        defer { model.prepareForTermination() }

        let faces = PickerTestFaces.catalog
        model.catalogFaces = faces
        model.openPicker(.init(languageID: "latin"))
        rig.system.announcements.removeAll()

        // Typing in the search field debounces picker filter status by 400 ms at low priority.
        model.picker.query = "no-such-font"
        try await pickerEventually { clock.waiting.contains(.milliseconds(400)) }
        clock.advance(by: .milliseconds(399))
        #expect(rig.system.announcements.filter { $0.message == model.picker.statusText }.isEmpty)

        clock.advance(by: .milliseconds(1))
        try await pickerEventually {
            rig.system.announcements.contains(.init(message: model.picker.statusText, priority: .low))
        }

        // Closing the picker cancels pending filter debounce tasks.
        rig.system.announcements.removeAll()
        model.picker.query = "another-missing-font"
        let cancelledText = model.picker.statusText
        try await pickerEventually { clock.waiting.contains(.milliseconds(400)) }
        model.cancelPicker()
        clock.advance(by: .seconds(1))
        #expect(!rig.system.announcements.contains { $0.message == cancelledText })

        // Catalog scan start announces at low priority and completion announces at medium priority.
        model.openPicker(.init(languageID: "any"))
        rig.system.announcements.removeAll()
        var scanning = CatalogStatus()
        scanning.isScanning = true
        scanning.done = 1
        scanning.total = 4
        model.picker.catalogChanged(faces, status: scanning)
        #expect(rig.system.announcements.contains(.init(message: PickerText.scanStart, priority: .low)))

        scanning.done = 2
        model.picker.catalogChanged(faces, status: scanning)
        #expect(rig.system.announcements.filter { $0.message == PickerText.scanStart }.count == 1)

        var done = CatalogStatus()
        done.isScanning = false
        model.picker.catalogChanged(faces, status: done)
        #expect(
            rig.system.announcements.contains(.init(message: model.picker.statusText, priority: .medium)))
    }

    @Test func reportSheetCopyAnnouncesConfirmation() {
        let system = ShellFakeSystemActions()
        let sheet = ReportSheet(text: "Font: Test Mix", system: system)
        sheet.copyReport()
        #expect(system.copied == ["Font: Test Mix"])
        #expect(system.announcements == [.init(message: ShellText.reportCopied, priority: .medium)])
    }

    @Test func weightSwapWorkflowsAnnounceUndoAvailability() throws {
        let rig = try ShellRig()
        let model = AppModel(services: rig.services)
        defer { model.prepareForTermination() }

        let regular = try RecipeTestFaces.make(
            "R.ttf", family: "Swap Family", chars: "abc", style: "Regular", weight: 400)
        let bold = try RecipeTestFaces.make("B.ttf", family: "Swap Family", chars: "abc", style: "Bold", weight: 700)
        model.catalogFaces = [regular, bold]
        model.edit { $0.add(regular) }
        rig.system.announcements.removeAll()

        // RecipeColumn weight swap via model.perform(.setWeight).
        let swaps = model.perform(.setWeight(regular.key, 700))
        #expect(!swaps.isEmpty)
        let expected = ShellText.weightSwapAnnouncement(swaps.map(ModelText.weightSwap).joined(separator: " "))
        #expect(rig.system.announcements == [.init(message: expected, priority: .medium)])

        // AdvancedInspectorView default weight swap via AdvancedIntents.applyDefaults.
        model.edit {
            $0 = Recipe()
            $0.add(regular)
        }
        rig.system.announcements.removeAll()
        let boldIndex = try #require(
            AdvancedIntents.state(model).weightChoices.firstIndex { $0.weight == 700 })
        let defaultSwaps = AdvancedIntents.applyDefaults(model, weightIndex: boldIndex, sizePercent: nil)
        #expect(!defaultSwaps.isEmpty)
        let expectedDefault = ShellText.weightSwapAnnouncement(
            defaultSwaps.map(ModelText.weightSwap).joined(separator: " "))
        #expect(rig.system.announcements == [.init(message: expectedDefault, priority: .medium)])
    }

    @Test func builtPreviewAnnouncementFollowsTheShownMode() throws {
        let rig = try ShellRig()
        let model = AppModel(services: rig.services)
        defer { model.prepareForTermination() }
        model.edit { $0.add(ShellFaces.make(path: rig.temp.url.appendingPathComponent("A.ttf").path, text: "abc")) }
        let badge = RecordedAnnouncement(message: PreviewText.builtBadgeAccessibilityLabel, priority: .medium)
        rig.system.announcements.removeAll()

        // Entering built mode announces once; typing that keeps it does not repeat it.
        model.builtFont = BuiltFontPreview(
            url: rig.temp.url.appendingPathComponent("Built.ttf"), displayName: "Test", spec: model.recipe.forgeSpec())
        model.recipe.setSampleText("abc ab")
        #expect(rig.system.announcements == [badge])

        // A trial hides the built font; cancelling it shows the built font again, so it is announced again.
        model.trial = PreviewTrial(mix: model.recipe.mix(), banner: "Trying")
        model.trial = nil
        #expect(rig.system.announcements.filter { $0 == badge }.count == 2)
    }

    @Test func restoringAnOutputRearmsBuiltSpeechWithoutReparsingAnUnchangedBrokenFile() throws {
        let f = try PreviewFixtureFonts()
        let rig = try ShellRig()
        var services = rig.services
        let spy = CountingFontRenderer()
        services.renderer = spy
        let m = AppModel(services: services, clock: ManualClock())
        defer { m.prepareForTermination() }
        m.edit { $0.add(f.a) }
        let url = rig.temp.url.appendingPathComponent("Output.ttf")
        let data = try Data(contentsOf: URL(fileURLWithPath: f.a.path))
        try data.write(to: url, options: .atomic)
        let badge = RecordedAnnouncement(message: PreviewText.builtBadgeAccessibilityLabel, priority: .medium)
        m.builtFont = .init(url: url, displayName: "Built", spec: m.recipe.forgeSpec())
        #expect(m.previewConfiguration.isBuilt)
        #expect(rig.system.announcements.filter { $0 == badge }.count == 1)

        try Data([0, 1, 2]).write(to: url, options: .atomic)
        spy.resetCounts()
        #expect(!m.previewConfiguration.isBuilt)
        for _ in 0..<12 { _ = m.previewConfiguration }
        #expect(spy.builtFontCalls == 1)
        try data.write(to: url, options: .atomic)
        #expect(m.previewConfiguration.isBuilt)
        #expect(spy.builtFontCalls == 2)
        #expect(rig.system.announcements.filter { $0 == badge }.count == 2)

        try FileManager.default.removeItem(at: url)
        #expect(!m.previewConfiguration.isBuilt)
        try data.write(to: url, options: .atomic)
        #expect(m.previewConfiguration.isBuilt)
        m.recipe.setSampleText("abc")
        _ = m.previewConfiguration
        #expect(rig.system.announcements.filter { $0 == badge }.count == 3)
    }

    @Test func builtPreviewIsNotAnnouncedWhenTheBuiltFontCannotBeShown() throws {
        let rig = try ShellRig()
        var services = rig.services
        services.renderer = FontRenderer()
        let model = AppModel(services: services)
        defer { model.prepareForTermination() }
        model.edit { $0.add(ShellFaces.make(path: rig.temp.url.appendingPathComponent("A.ttf").path, text: "abc")) }

        // The preview falls back to the mix when the built file can't be loaded, so no badge is announced.
        model.builtFont = BuiltFontPreview(
            url: rig.temp.url.appendingPathComponent("missing.ttf"), displayName: "Test",
            spec: model.recipe.forgeSpec())
        #expect(!model.previewConfiguration.isBuilt)
        #expect(!rig.system.announcements.contains { $0.message == PreviewText.builtBadgeAccessibilityLabel })
    }

    @Test func repeatedBuildOperationsEachAnnounceTheirOutcome() async throws {
        let rig = try BuildTestRig(clock: ManualClock())
        defer { rig.cleanup() }
        let copyURL = rig.temp.url.appendingPathComponent("Out.ttf")
        try await rig.save(copyURL)
        let saving = RecordedAnnouncement(message: BuildText.savingStatus, priority: .low)
        let saved = RecordedAnnouncement(
            message: BuildText.savedStatus(ShellText.shortPath(copyURL.path, home: NSHomeDirectory())),
            priority: .medium)
        #expect(rig.system.announcements.contains(saved))

        // A second save of the fresh result to the same file skips the forge but still reports progress and outcome.
        rig.system.announcements.removeAll()
        rig.panels.saveAnswers = [copyURL]
        rig.build.saveCopy()
        await shellEventually { rig.system.announcements.contains(saved) }
        #expect(rig.system.announcements.contains(saving))
    }

    @Test func pickerFilterAnnouncesMatchesAndYieldsToScans() async throws {
        let rig = try ShellRig()
        let clock = ManualClock()
        let model = AppModel(services: rig.services, clock: clock)
        defer { model.prepareForTermination() }
        let faces = PickerTestFaces.catalog
        model.catalogFaces = faces
        model.openPicker(.init(languageID: "any"))
        rig.system.announcements.removeAll()
        func matches(_ count: Int, _ query: String) -> String {
            PickerText.status(
                scanning: false, done: 0, total: 0, empty: false, query: query, language: model.picker.language,
                count: count, unreadable: 0, locale: model.picker.locale)
        }
        // Other debounces (candidate, missing characters) share the clock, so step it until the result is heard.
        func settle(_ query: String, until heard: @escaping () -> Bool) async throws {
            model.picker.query = query
            try await pickerEventually {
                if heard() { return true }
                clock.advance(by: .milliseconds(100))
                return false
            }
        }

        // The announcement counts the families the search leaves, not the whole catalog.
        let one = matches(1, "Zeta")
        try await settle("Zeta") { rig.system.announcements.contains(.init(message: one, priority: .low)) }
        #expect(one != model.picker.statusText)

        // Another settled search with the same result count is still confirmed.
        try await settle("Zet") { rig.system.announcements.filter { $0.message == one }.count == 2 }

        // A scan that starts before the filter settles drops the stale result.
        let noMatch = PickerText.status(
            scanning: false, done: 0, total: 0, empty: true, query: "no-such-font", language: model.picker.language,
            count: 0, unreadable: 0, locale: model.picker.locale)
        model.picker.query = "no-such-font"
        #expect(model.announcements.pendingTasks[.pickerFilter] != nil)
        var scanning = CatalogStatus()
        scanning.isScanning = true
        model.picker.catalogChanged(faces, status: scanning)
        #expect(model.announcements.pendingTasks[.pickerFilter] == nil)
        for _ in 0..<10 {
            clock.advance(by: .milliseconds(200))
            await Task.yield()
        }
        #expect(rig.system.announcements.contains(.init(message: PickerText.scanStart, priority: .low)))
        #expect(!rig.system.announcements.contains { $0.message == noMatch })
    }

    @Test func noticesSpeakWhenTheirBannerAppears() throws {
        let rig = try ShellRig()
        let model = AppModel(services: rig.services)
        defer { model.prepareForTermination() }
        let unavailable = AppNotice(kind: .fontsUnavailable, text: ShellText.unavailableOne(name: "Fixture A"))
        model.postNotice(unavailable)
        #expect(rig.system.announcements.count == 1)

        // Reconcile removes the banner when the font returns; losing it again shows and speaks it again.
        model.notices.removeAll { $0.kind == .fontsUnavailable }
        model.postNotice(unavailable)
        #expect(rig.system.announcements.count == 2)

        // Dismissing an unrelated banner does not make a still-visible one speak again.
        let dropped = AppNotice(kind: .fileDropped, text: ShellText.fileDropped)
        model.postNotice(dropped)
        model.dismissNotice(dropped.id)
        model.postNotice(unavailable)
        #expect(rig.system.announcements.count == 3)
    }

    @Test func reportCopyIsNotConfirmedWhenThePasteboardRefuses() {
        let system = ShellFakeSystemActions()
        system.pasteboardAccepts = false
        ReportSheet(text: "Font: Test Mix", system: system).copyReport()
        #expect(system.copied == ["Font: Test Mix"])
        #expect(system.announcements.isEmpty)
    }

    @Test func terminationLeavesNoPendingAnnouncement() async throws {
        let rig = try ShellRig()
        let clock = ManualClock()
        let model = AppModel(services: rig.services, clock: clock)
        model.edit { $0.add(ShellFaces.make(path: rig.temp.url.appendingPathComponent("A.ttf").path, text: "abc")) }
        model.builtFont = BuiltFontPreview(
            url: rig.temp.url.appendingPathComponent("Built.ttf"), displayName: "Test", spec: model.recipe.forgeSpec())
        try await pickerEventually { clock.waiting == [.milliseconds(400)] }

        // Result cleanup clears `builtFont`; that must not schedule speech after teardown.
        model.prepareForTermination()
        #expect(model.builtFont == nil)
        #expect(model.announcements.pendingTasks.isEmpty)
    }

    @Test func scanEndIsAnnouncedFromTheStatusPathWithoutRebuildingThePickerIndex() async throws {
        let rig = try ShellRig()
        let model = AppModel(services: rig.services, clock: ManualClock())
        defer { model.prepareForTermination() }
        let faces = PickerTestFaces.catalog
        model.receiveSnapshot(ShellSnapshot.make(faces: faces, generation: 1, facesRevision: 1))
        model.openPicker(.init(languageID: "any"))
        let builds = model.picker.indexBuildCount
        rig.system.announcements.removeAll()

        // Progress ticks whose faces revision is already applied take the status-only path: the start is heard
        // once and the index is kept.
        for (generation, done) in [(2, 0), (3, 50)] {
            model.receiveSnapshot(
                ShellSnapshot.make(
                    faces: faces, isComplete: false, scanning: true, generation: generation, facesRevision: 1,
                    done: done, total: 100))
        }
        #expect(rig.system.announcements == [.init(message: PickerText.scanStart, priority: .low)])
        #expect(model.picker.indexBuildCount == builds)

        // The scan ends with the same faces, so catalogChanged has nothing to see; the status path announces it.
        model.receiveSnapshot(ShellSnapshot.make(faces: faces, generation: 4, facesRevision: 1))
        #expect(model.picker.indexBuildCount == builds)
        let finished = RecordedAnnouncement(message: model.picker.statusText, priority: .medium)
        #expect(rig.system.announcements.last == finished)
        #expect(rig.system.announcements.filter { $0 == finished }.count == 1)

        // FontPickerView's own calls after the model's find nothing new: no second announcement.
        model.picker.statusChanged(model.catalogStatus)
        model.picker.catalogChanged(model.catalogFaces, status: model.catalogStatus)
        #expect(rig.system.announcements.count == 2)

        // A scan whose last snapshot brings new faces rebuilds the index once, before the end is announced, so the
        // spoken count includes them.
        let extra = PickerTestFaces.make("Picker Extra")
        model.receiveSnapshot(
            ShellSnapshot.make(
                faces: faces, isComplete: false, scanning: true, generation: 5, facesRevision: 1, done: 0, total: 1))
        model.receiveSnapshot(ShellSnapshot.make(faces: faces + [extra], generation: 6, facesRevision: 2))
        #expect(model.picker.indexBuildCount == builds + 1)
        #expect(model.picker.statusText != finished.message)
        #expect(rig.system.announcements.last == .init(message: model.picker.statusText, priority: .medium))
    }

    @Test func caretReadoutGoesThroughTheCoordinatorAndSupersedesAPendingMissingNote() async throws {
        let f = try PreviewFixtureFonts()
        let clock = ManualClock()
        let model = f.model([f.a, f.b], text: "漢a", clock: clock)
        defer { model.prepareForTermination() }
        model.colourByFont = true
        let system = try #require(model.services.system as? ShellFakeSystemActions)
        let editor = PreviewTextEditor.makeEditor(model: model)
        let view = editor.textView
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 700, height: 500), styleMask: [.titled], backing: .buffered,
            defer: true)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = editor.scrollView
        #expect(window.makeFirstResponder(view))
        view.announcementDelay = .milliseconds(5)
        let end = NSRange(location: NSNotFound, length: 0)
        // Each step is its own event, as at the keyboard: an edit only silences the turn it happens in.
        func step(_ action: () -> Void) async throws {
            action()
            try await Task.sleep(for: .milliseconds(40))
        }
        system.announcements.removeAll()

        // Typing a character no font covers schedules the missing-characters note; #24's gate keeps the readout
        // quiet while typing.
        try await step { view.insertText("한", replacementRange: end) }
        try await pickerEventually { clock.waiting == [.milliseconds(400)] }
        #expect(system.announcements.isEmpty)

        // Navigating schedules a readout, which holds the pending note back past its delay. Once spoken, it drops
        // the note: the two never both speak. The readout reaches VoiceOver through the model's coordinator.
        let missing = RecordedAnnouncement(
            message: "Missing character “한”, not covered by any font", priority: .medium)
        view.moveLeft(nil)
        #expect(model.announcements.pendingTasks[.missingGlyphs] != nil)
        try await pickerEventually { system.announcements == [missing] }
        #expect(model.announcements.pendingTasks[.missingGlyphs] == nil)
        clock.advance(by: .seconds(1))
        try await Task.sleep(for: .milliseconds(40))
        #expect(system.announcements == [missing])

        // The dropped note was never heard, so the next edit speaks it.
        let note = try #require(model.missingNote()?.text)
        try await step { view.insertText("a", replacementRange: end) }
        try await pickerEventually { clock.waiting == [.milliseconds(400)] }
        clock.advance(by: .milliseconds(400))
        try await pickerEventually { system.announcements.count == 2 }
        #expect(system.announcements == [missing, .init(message: note, priority: .medium)])

        // A readout keeps the note's memory: after more navigation, an edit that leaves the note as it was stays
        // quiet instead of repeating it.
        let fontA = RecordedAnnouncement(message: "Font #1, Fixture A Regular, solid underline", priority: .medium)
        try await step { view.moveLeft(nil) }
        try await pickerEventually { system.announcements.count == 3 }
        #expect(system.announcements.last == fontA)
        try await step { view.insertText("b", replacementRange: end) }
        try await pickerEventually { clock.waiting == [.milliseconds(400)] }
        clock.advance(by: .milliseconds(400))
        try await pickerEventually { model.announcements.pendingTasks[.missingGlyphs] == nil }
        #expect(model.missingNote()?.text == note)
        #expect(system.announcements == [missing, .init(message: note, priority: .medium), fontA])
    }

    @Test func aSupersededCaretReadoutLeavesThePendingMissingNote() async throws {
        let preview = try await CaretAnnouncementRig()
        defer { preview.close() }
        let (view, clock, system) = (preview.view, preview.clock, preview.system)

        // Typing a character no font covers schedules the note.
        try await preview.step { view.insertText("한", replacementRange: preview.end) }
        try await pickerEventually { clock.waiting == [.milliseconds(400)] }
        let note = RecordedAnnouncement(message: try #require(preview.model.missingNote()?.text), priority: .medium)

        // Moving onto the missing character schedules a readout; moving straight back to the run last announced
        // drops it. Nothing was spoken, so the note stays pending and speaks when its time comes.
        try await preview.step {
            view.moveLeft(nil)
            view.moveLeft(nil)
        }
        #expect(preview.model.announcements.pendingTasks[.missingGlyphs] != nil)
        #expect(system.announcements.isEmpty)
        clock.advance(by: .milliseconds(400))
        try await pickerEventually { !system.announcements.isEmpty }
        #expect(system.announcements == [note])
    }

    @Test func aMissingNoteDueInsideACaretReadoutsDelayWaitsAndOnlyTheReadoutSpeaks() async throws {
        let preview = try await CaretAnnouncementRig()
        defer { preview.close() }
        let (view, clock, system) = (preview.view, preview.clock, preview.system)

        // Typing a character no font covers schedules the note, due 400 ms later.
        try await preview.step { view.insertText("한", replacementRange: preview.end) }
        try await pickerEventually { clock.waiting == [.milliseconds(400)] }

        // 300 ms later the caret moves onto the character; its readout waits 300 ms (real time). The note's own
        // wait ends 100 ms into that delay, so it is held back until after the readout instead.
        clock.advance(by: .milliseconds(300))
        view.announcementDelay = .milliseconds(300)
        try await preview.step { view.moveLeft(nil) }
        #expect(preview.model.announcements.pendingTasks[.missingGlyphs] != nil)
        #expect(clock.waiting.allSatisfy { $0 > .milliseconds(300) } && clock.waiting.count == 1)

        // The note's clock passes its old deadline while the readout is still waiting: the note stays quiet.
        clock.advance(by: .milliseconds(200))
        let readout = RecordedAnnouncement(
            message: "Missing character “한”, not covered by any font", priority: .medium)
        try await pickerEventually { system.announcements.contains(readout) }

        // The readout, once spoken, dropped the held-back note: it never speaks for this moment.
        #expect(preview.model.announcements.pendingTasks[.missingGlyphs] == nil)
        clock.advance(by: .seconds(1))
        try await Task.sleep(for: .milliseconds(40))
        #expect(system.announcements == [readout])
    }

    @Test func aMissingNoteThatWentAwayWhileItsSpeechWasDroppedSpeaksWhenItReturns() async throws {
        let preview = try await CaretAnnouncementRig()
        defer { preview.close() }
        let (view, clock, system) = (preview.view, preview.clock, preview.system)

        // The note is heard.
        try await preview.step { view.insertText("한", replacementRange: preview.end) }
        try await pickerEventually { clock.waiting == [.milliseconds(400)] }
        let note = RecordedAnnouncement(message: try #require(preview.model.missingNote()?.text), priority: .medium)
        clock.advance(by: .milliseconds(400))
        try await pickerEventually { system.announcements == [note] }

        // Deleting the character takes the note away; a readout then drops the pending (empty) note speech. The
        // channel must not keep remembering the note that is gone.
        try await preview.step { view.deleteBackward(nil) }
        try await pickerEventually { clock.waiting == [.milliseconds(400)] }
        #expect(preview.model.missingNote() == nil)
        try await preview.step { view.moveToBeginningOfDocument(nil) }
        try await pickerEventually { system.announcements.count == 2 }
        #expect(preview.model.announcements.pendingTasks[.missingGlyphs] == nil)
        try await preview.step { view.moveToEndOfDocument(nil) }
        try await pickerEventually { system.announcements.count == 3 }

        // Typing the character again brings the note back, and it is spoken again.
        try await preview.step { view.insertText("한", replacementRange: preview.end) }
        try await pickerEventually { clock.waiting == [.milliseconds(400)] }
        clock.advance(by: .milliseconds(400))
        try await pickerEventually { system.announcements.count == 4 }
        #expect(system.announcements.first == note && system.announcements.last == note)
    }

    @Test func sizeFieldErrorsAreSpokenThroughTheCoordinator() throws {
        _ = NSApplication.shared.setActivationPolicy(.prohibited)
        let f = try PreviewFixtureFonts()
        let model = f.model([f.a, f.b], text: "ab", clock: ManualClock())
        defer { model.prepareForTermination() }
        let system = try #require(model.services.system as? ShellFakeSystemActions)
        // The second card shows Size; it is the column's only text field.
        let host = NSHostingView(rootView: RecipeColumn(model: model))
        host.frame = NSRect(x: 0, y: 0, width: 320, height: 700)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = host
        PercentStepperFieldTests.settle(host)
        let field = try #require(PercentStepperFieldTests.textField(in: host))
        let recipe = model.recipe
        system.announcements.removeAll()

        #expect(window.makeFirstResponder(field))
        let editor = try #require(field.currentEditor() as? NSTextView)
        editor.selectAll(nil)
        editor.insertText("5000", replacementRange: editor.selectedRange())
        editor.insertNewline(nil)
        PercentStepperFieldTests.settle(host)
        #expect(model.recipe == recipe)
        #expect(system.announcements == [.init(message: SizePercentText.aboveMaximumError, priority: .high)])
    }

    @Test func diagnosticPopoverCopyIsConfirmedOnlyWhenThePasteboardAccepts() {
        let system = ShellFakeSystemActions()
        let button = DiagnosticDetailButton(
            title: BuildText.fullPath, popoverTitle: BuildText.savedPathTitle, detailText: "/Fonts/Mix.ttf",
            accessibilityHint: BuildText.fullPathAccessibilityHint, system: system)
        button.copyDetail()
        #expect(system.copied == ["/Fonts/Mix.ttf"])
        #expect(ShellText.detailCopied(BuildText.savedPathTitle) == "Saved Path copied.")
        #expect(
            system.announcements == [
                .init(message: ShellText.detailCopied(BuildText.savedPathTitle), priority: .medium)
            ])

        system.pasteboardAccepts = false
        button.copyDetail()
        #expect(system.copied.count == 2)
        #expect(system.announcements.count == 1)
    }
}

/// A preview editor in a window that is never shown, with fonts A and B over "漢a", Colour by Font on, the caret at
/// the end, and Fixture A's run ('a') the last one read out. The note's debounce runs on a manual clock; the readout's
/// short delay runs in real time.
@MainActor private final class CaretAnnouncementRig {
    let fonts: PreviewFixtureFonts
    let clock = ManualClock()
    let model: AppModel
    let system: ShellFakeSystemActions
    let view: PreviewTextView
    /// The text view's delegate, which it doesn't retain.
    let coordinator: PreviewTextEditor.Coordinator
    let window: NSWindow
    let end = NSRange(location: NSNotFound, length: 0)

    init() async throws {
        fonts = try PreviewFixtureFonts()
        model = fonts.model([fonts.a, fonts.b], text: "漢a", clock: clock)
        model.colourByFont = true
        system = try #require(model.services.system as? ShellFakeSystemActions)
        let editor = PreviewTextEditor.makeEditor(model: model)
        view = editor.textView
        coordinator = editor.coordinator
        window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 700, height: 500), styleMask: [.titled], backing: .buffered,
            defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = editor.scrollView
        #expect(window.makeFirstResponder(view))
        view.announcementDelay = .milliseconds(5)
        // To the start (漢, Fixture B) and back to the end ('a', Fixture A): the readout of 'a' is the last spoken,
        // wherever the caret began.
        try await step { view.moveToBeginningOfDocument(nil) }
        try await step { view.moveToEndOfDocument(nil) }
        try await pickerEventually { system.announcements.last?.message.hasPrefix("Font #1,") == true }
        system.announcements.removeAll()
    }

    /// Each step is its own event, as at the keyboard: an edit only silences the turn it happens in.
    func step(_ action: () -> Void) async throws {
        action()
        try await Task.sleep(for: .milliseconds(40))
    }

    func close() {
        model.prepareForTermination()
        window.close()
    }
}
