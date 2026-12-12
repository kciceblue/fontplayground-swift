import FPCore
import Foundation
import SwiftUI
import Testing

@testable import FPAppUI

@Suite(.serialized) @MainActor struct CommandStateCachingTests {
    private final class AtomicCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        var count: Int { lock.withLock { value } }
        func increment() { lock.withLock { value += 1 } }
    }

    @Test func appCommandsBodySnapshotsCommandStateOnce() async throws {
        let r = try BuildTestRig(); defer { r.cleanup() }
        try await r.install()
        let commands = AppCommands(model: r.model)
        let beforeCommandState = r.model.commandStateEvaluationCount
        let beforeIsFresh = r.build.isFreshEvaluationCount
        let beforeFileExists = r.build.fileExistsCheckCount
        let forgeSpecCalls = AtomicCounter()

        Recipe.$forgeSpecObserver.withValue({ forgeSpecCalls.increment() }) {
            _ = commands.body
        }

        #expect(r.model.commandStateEvaluationCount - beforeCommandState == 1)
        #expect(r.build.isFreshEvaluationCount - beforeIsFresh == 1)
        #expect(r.build.fileExistsCheckCount - beforeFileExists == 1)
        #expect(forgeSpecCalls.count == 0)

        let renderedItems = AppCommands.menuOrder.filter { $0 != .sidebar }
        #expect(renderedItems.count == 39)
        let state = r.model.commandState
        let afterSnapshot = r.model.commandStateEvaluationCount
        for item in renderedItems {
            _ = commands.command(item, state: state)
        }
        #expect(r.model.commandStateEvaluationCount == afterSnapshot)
    }

    @Test func buildControllerDeduplicatesIsFreshAcrossActionBarAndCommands() async throws {
        let r = try BuildTestRig(); defer { r.cleanup() }
        try await r.install()
        let forgeSpecCalls = AtomicCounter()

        let barBeforeFresh = r.build.isFreshEvaluationCount
        let barBeforeFileExists = r.build.fileExistsCheckCount
        let bar = Recipe.$forgeSpecObserver.withValue({ forgeSpecCalls.increment() }) {
            r.build.actionBarState
        }
        #expect(r.build.isFreshEvaluationCount - barBeforeFresh == 1)
        #expect(r.build.fileExistsCheckCount - barBeforeFileExists == 1)
        #expect(forgeSpecCalls.count == 0)
        #expect(bar.primaryTitle == BuildText.installed && !bar.primaryEnabled && bar.primaryIsDone)

        let cmdBeforeFresh = r.build.isFreshEvaluationCount
        let cmdBeforeFileExists = r.build.fileExistsCheckCount
        let buildCommands = Recipe.$forgeSpecObserver.withValue({ forgeSpecCalls.increment() }) {
            r.build.commands
        }
        #expect(r.build.isFreshEvaluationCount - cmdBeforeFresh == 1)
        #expect(r.build.fileExistsCheckCount - cmdBeforeFileExists == 1)
        #expect(forgeSpecCalls.count == 0)
        #expect(
            buildCommands.canSaveCopy == bar.saveCopyEnabled && buildCommands.canInstall == bar.primaryEnabled
                && buildCommands.installTitle == BuildText.install && buildCommands.canUninstall)

        let saved = r.temp.url.appendingPathComponent("Saved.ttf")
        try await r.save(saved)
        let savedBeforeFresh = r.build.isFreshEvaluationCount
        let savedBeforeFileExists = r.build.fileExistsCheckCount
        let savedCommands = Recipe.$forgeSpecObserver.withValue({ forgeSpecCalls.increment() }) {
            r.build.commands
        }
        #expect(r.build.isFreshEvaluationCount - savedBeforeFresh == 1)
        #expect(r.build.fileExistsCheckCount - savedBeforeFileExists == 1)
        #expect(forgeSpecCalls.count == 0)
        #expect(savedCommands.canOpenInFontBook == r.model.services.system.isFontBookAvailable)
    }

    @Test func previewTypingAndSliderDragsSkipForgeSpecRecomputation() async throws {
        let r = try BuildTestRig(); defer { r.cleanup() }
        try await r.forge()
        let commands = AppCommands(model: r.model)
        let builtSpec = r.model.forgeSpec
        #expect(builtSpec == r.model.recipe.forgeSpec())

        let forgeSpecCalls = AtomicCounter()
        Recipe.$forgeSpecObserver.withValue({ forgeSpecCalls.increment() }) {
            for step in 0..<25 {
                let beforeCommandState = r.model.commandStateEvaluationCount
                let beforeIsFresh = r.build.isFreshEvaluationCount
                let beforeFileExists = r.build.fileExistsCheckCount

                r.model.recipe.setSampleText("Sample typing step \(step)")
                r.model.previewPointSize = 20 + step
                _ = commands.body
                _ = r.build.actionBarState

                #expect(r.model.commandStateEvaluationCount - beforeCommandState == 1)
                #expect(r.build.isFreshEvaluationCount - beforeIsFresh <= 2)
                #expect(r.build.fileExistsCheckCount - beforeFileExists <= 2)
            }
        }
        #expect(forgeSpecCalls.count == 0)
        #expect(r.model.forgeSpec == builtSpec && r.build.isFresh)
    }

    @Test func builtEditorAndDelayedMissingNoteReuseTheAnalyzedSpec() async throws {
        let f = try PreviewFixtureFonts(), clock = ManualClock()
        let model = f.model([f.a, f.b], text: "ab", clock: clock)
        defer { model.prepareForTermination() }
        model.builtFont = .init(url: URL(fileURLWithPath: f.a.path), displayName: "Built", spec: model.forgeSpec)
        let editor = PreviewTextEditor.makeEditor(model: model)
        let calls = AtomicCounter()
        try await Recipe.$forgeSpecObserver.withValue({ calls.increment() }) {
            for step in 0..<25 {
                model.recipe.setSampleText("ab漢 \(step)")
                model.previewPointSize = 20 + step
                editor.coordinator.refresh()
            }
            #expect(editor.coordinator.styler.configuration.isBuilt)
            try await pickerEventually { clock.waiting == [.milliseconds(400)] }
            clock.advance(by: .milliseconds(400))
            try await pickerEventually { model.announcements.pendingTasks[.missingGlyphs] == nil }
            #expect(calls.count == 0)
            model.recipe.setFamily("Changed")
            editor.coordinator.refresh()
            #expect(!editor.coordinator.styler.configuration.isBuilt && calls.count == 1)
        }
    }

    @Test func nameEditsUndoAndExternalDeletionPreserveImmediateFreshness() async throws {
        let r = try BuildTestRig(); defer { r.cleanup() }
        try await r.forge()
        let original = r.model.recipe
        let forgeSpecCalls = AtomicCounter()

        Recipe.$forgeSpecObserver.withValue({ forgeSpecCalls.increment() }) {
            r.model.edit { $0.setFamily("Renamed Mix", byUser: true) }
        }
        #expect(forgeSpecCalls.count == 1)
        #expect(r.model.forgeSpec == r.model.recipe.forgeSpec())
        #expect(r.build.isStale && !r.build.isFresh)

        Recipe.$forgeSpecObserver.withValue({ forgeSpecCalls.increment() }) {
            r.model.edit { $0 = original }
        }
        #expect(forgeSpecCalls.count == 2)
        #expect(r.model.forgeSpec == r.model.recipe.forgeSpec())
        #expect(r.build.isFresh && !r.build.isStale)

        let url = try #require(r.build.result?.url)
        try FileManager.default.removeItem(at: url)
        #expect(r.build.isStale && !r.build.isFresh)
        await r.startInstall()
        try await r.finishInstall()
        #expect(r.engine.forgeRequests.count == 2)
    }

    @Test func uiUpdateLoopBenchmarkStaysBounded() async throws {
        let r = try BuildTestRig(); defer { r.cleanup() }
        try await r.install()
        let commands = AppCommands(model: r.model)
        let ticks = 200
        let beforeCommandState = r.model.commandStateEvaluationCount
        let beforeIsFresh = r.build.isFreshEvaluationCount
        let beforeFileExists = r.build.fileExistsCheckCount
        let forgeSpecCalls = AtomicCounter()

        let start = ContinuousClock.now
        Recipe.$forgeSpecObserver.withValue({ forgeSpecCalls.increment() }) {
            for tick in 0..<ticks {
                r.model.recipe.setSampleText("Benchmark tick \(tick)")
                r.model.previewPointSize = 16 + (tick % 48)
                _ = commands.body
                _ = r.build.actionBarState
            }
        }
        let elapsed = start.duration(to: .now).components
        let ms = Double(elapsed.seconds) * 1000 + Double(elapsed.attoseconds) / 1e15

        let commandStateCalls = r.model.commandStateEvaluationCount - beforeCommandState
        let isFreshCalls = r.build.isFreshEvaluationCount - beforeIsFresh
        let fileExistsCalls = r.build.fileExistsCheckCount - beforeFileExists

        let summary =
            "CommandStateCaching benchmark (\(ticks) ticks): \(ms) ms; "
            + "commandState=\(commandStateCalls); isFresh=\(isFreshCalls); "
            + "fileExists=\(fileExistsCalls); forgeSpec=\(forgeSpecCalls.count)"
        print(summary)
        #expect(commandStateCalls == ticks)
        #expect(isFreshCalls <= ticks * 2)
        #expect(fileExistsCalls <= ticks * 2)
        #expect(forgeSpecCalls.count == 0)
    }
}
