import FPCore
import FPEngineClient
import FPMacServices
import Foundation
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

        // Validation problems announce at high priority and deduplicate while unchanged.
        rig.system.announcements.removeAll()
        rig.model.edit { $0.setStyle(".Hidden", byUser: true) }
        #expect(rig.system.announcements == [.init(message: BuildText.styleLeadingDot, priority: .high)])
        rig.model.edit { $0.setStyle(".StillHidden", byUser: true) }
        #expect(rig.system.announcements.count == 1)

        // Fixing and re-introducing the problem announces again.
        rig.model.edit { $0.setStyle("Regular", byUser: true) }
        rig.model.edit { $0.setStyle(".Again", byUser: true) }
        #expect(rig.system.announcements.count == 2)

        // Missing engine announces at high priority.
        rig.system.announcements.removeAll()
        rig.model.edit { $0.setStyle("Regular", byUser: true) }
        rig.model.setEngineStatus(.unavailable("missing"))
        #expect(rig.system.announcements == [.init(message: BuildText.engineMissing, priority: .high)])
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

        // Typing uncovered text debounces MissingNoteStrip announcements by 400 ms at high priority.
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
        #expect(rig.system.announcements == [.init(message: expectedMissing, priority: .high)])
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
}
