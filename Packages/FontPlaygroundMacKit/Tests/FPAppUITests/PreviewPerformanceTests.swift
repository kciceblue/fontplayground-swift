import AppKit
import FPCore
import FPMacServices
import Observation
import SwiftUI
import Testing

@testable import FPAppUI

@MainActor @Suite struct PreviewPerformanceTests {
    private var factor: Double {
        max(0.1, Double(ProcessInfo.processInfo.environment["FP_PERF_FACTOR"] ?? "1") ?? 1)
    }
    private func milliseconds(_ operation: () -> Void) -> Double {
        let start = ContinuousClock.now
        operation()
        let duration = start.duration(to: .now).components
        return Double(duration.seconds) * 1000 + Double(duration.attoseconds) / 1e15
    }
    @Test func restyleWithinBudget() async throws {
        let fixtures = try PreviewFixtureFonts()
        let text = String(repeating: "a漢한", count: 666) + "ab"
        let model = fixtures.model([fixtures.a, fixtures.b], text: text)
        let editor = PreviewTextEditor.makeEditor(model: model, recordHistory: true)
        let storage = try #require(editor.textView.textStorage)
        var samples: [Double] = []
        for index in 0..<21 {
            samples.append(
                milliseconds {
                    storage.replaceCharacters(
                        in: NSRange(location: index * 73, length: 1), with: index.isMultiple(of: 2) ? "a" : "漢")
                })
            await Task.yield()
        }
        let median = samples.sorted()[samples.count / 2]
        let colour = milliseconds {
            model.recipe.setSampleText(String(repeating: "ab漢", count: 1000))
            model.colourByFont = true
            editor.coordinator.refresh()
        }
        var runs = 0
        storage.enumerateAttributes(in: NSRange(location: 0, length: storage.length)) { _, _, _ in runs += 1 }
        print("WP-504 restyle median=\(median)ms; 3,000-unit colour change=\(colour)ms; runs=\(runs); factor=\(factor)")
        #expect(median <= 25 * factor && colour <= 250 * factor)
        #expect(runs == 2000 && editor.textView.textLayoutManager != nil)
        withExtendedLifetime(editor.scrollView) {}
    }
    @Test func typingStaysInteractive() async throws {
        let fixtures = try PreviewFixtureFonts()
        var percentiles: [Double] = []
        for text in [
            String(repeating: String(repeating: "a漢한", count: 13) + "\n", count: 50),
            String(repeating: "a漢한", count: 666) + "ab",
        ] {
            let model = fixtures.model([fixtures.a, fixtures.b], text: text)
            let editor = PreviewTextEditor.makeEditor(model: model, recordHistory: true)
            let view = editor.textView
            let layout = try #require(view.textLayoutManager)
            layout.textViewportLayoutController.layoutViewport()
            var samples: [Double] = []
            for index in 0..<300 {
                let position = (index * 137) % (view.string as NSString).length
                samples.append(
                    milliseconds {
                        view.insertText("a", replacementRange: NSRange(location: position, length: 0))
                        layout.textViewportLayoutController.layoutViewport()
                    })
                // Let other native UI tests service their debounce timers outside the measured keystroke.
                await Task.yield()
            }
            percentiles.append(samples.sorted()[284])
            #expect(view.textLayoutManager != nil && editor.coordinator.recipeUpdates.count == 300)
            withExtendedLifetime(editor.scrollView) {}
        }
        let model = fixtures.model([fixtures.a, fixtures.b], text: String(repeating: "ab漢", count: 733) + "a")
        let editor = PreviewTextEditor.makeEditor(model: model, recordHistory: true)
        let layout = try #require(editor.textView.textLayoutManager)
        layout.textViewportLayoutController.layoutViewport()
        let mode = milliseconds {
            model.colourByFont = true
            editor.coordinator.refresh()
            layout.textViewportLayoutController.layoutViewport()
        }
        print(
            "WP-504 typing p95: 50 lines=\(percentiles[0])ms; one paragraph=\(percentiles[1])ms; 2,200-unit mode change=\(mode)ms; factor=\(factor)"
        )
        #expect(percentiles[0] <= 16 * factor && percentiles[1] <= 60 * factor && mode <= 50 * factor)
        #expect(editor.textView.textLayoutManager != nil)
        withExtendedLifetime(editor.scrollView) {}
    }
    @Test func sliderDragBenchmarkFasterThanFullRebuild() throws {
        let fixtures = try PreviewFixtureFonts()
        let text = String(repeating: "abc1, 漢，한→Ω ", count: 300)
        #expect(text.count >= 3000)
        let steps = (0..<20).map { 12 + ($0 * 60) / 19 }

        let spy = CountingFontRenderer()
        let model = fixtures.model([fixtures.a, fixtures.b, fixtures.c], text: text, renderer: spy)
        let editor = PreviewTextEditor.makeEditor(model: model)
        let styler = editor.coordinator.styler!
        _ = model.missingNote(for: model.previewConfiguration)

        spy.resetCounts()
        let beforeRebuild = styler.fontRebuildCount
        let beforeLookup = styler.sourceLookupCount
        let beforeClear = styler.sourceCacheClearCount
        let beforeRuns = styler.runComputeCount
        let beforeMissing = model.missingNoteEvalCount

        let optimized = milliseconds {
            for size in steps {
                model.previewPointSize = size
                editor.coordinator.refresh()
                _ = model.missingNote(for: model.previewConfiguration)
            }
        }

        // Fonts are re-requested per step (the renderer checks the files); sources, runs and the note are kept.
        #expect(spy.builtFontCalls == 0)
        #expect(styler.fontRebuildCount == beforeRebuild + steps.count)
        #expect(styler.sourceLookupCount == beforeLookup)
        #expect(styler.sourceCacheClearCount == beforeClear)
        #expect(styler.runComputeCount == beforeRuns)
        #expect(model.missingNoteEvalCount == beforeMissing)

        // Baseline: fresh FontRenderer + full PreviewStyler rebuild + uncached missingNote per drag step.
        let baselineModel = fixtures.model(
            [fixtures.a, fixtures.b, fixtures.c], text: text, renderer: FontRenderer())
        let baselineEditor = PreviewTextEditor.makeEditor(model: baselineModel)
        let baseline = milliseconds {
            for size in steps {
                baselineModel.previewPointSize = size
                let configuration = baselineModel.previewConfiguration
                let freshStyler = PreviewStyler(
                    textView: baselineEditor.textView, renderer: baselineModel.renderer, configuration: configuration)
                withExtendedLifetime(freshStyler) {}
                _ = PreviewText.missingNote(configuration, text: baselineModel.recipe.sampleText)
            }
        }

        let speedup = baseline / max(optimized, 0.001)
        print(
            "Differential preview slider drag (\(steps.count) steps, \(text.count) chars): "
                + "baseline=\(baseline)ms; optimized=\(optimized)ms; speedup=\(speedup)x; factor=\(factor)"
        )
        #expect(optimized < baseline)
        withExtendedLifetime(editor.scrollView) {}
        withExtendedLifetime(baselineEditor.scrollView) {}
    }
    @Test func colourToggleBenchmarkFasterThanFullRebuild() throws {
        let fixtures = try PreviewFixtureFonts()
        let text = String(repeating: "abc1, 漢，한→Ω ", count: 300)
        #expect(text.count >= 3000)
        let toggles = 20

        let spy = CountingFontRenderer()
        let model = fixtures.model([fixtures.a, fixtures.b, fixtures.c], text: text, renderer: spy)
        let editor = PreviewTextEditor.makeEditor(model: model)
        let styler = editor.coordinator.styler!
        _ = model.missingNote(for: model.previewConfiguration)

        spy.resetCounts()
        let beforeRebuild = styler.fontRebuildCount
        let beforeLookup = styler.sourceLookupCount
        let beforeClear = styler.sourceCacheClearCount
        let beforeRuns = styler.runComputeCount
        let beforeMissing = model.missingNoteEvalCount

        let optimized = milliseconds {
            for step in 0..<toggles {
                model.colourByFont = step.isMultiple(of: 2)
                editor.coordinator.refresh()
                _ = model.missingNote(for: model.previewConfiguration)
            }
        }

        #expect(spy.fontCalls == 0 && spy.builtFontCalls == 0)
        #expect(styler.fontRebuildCount == beforeRebuild)
        #expect(styler.sourceLookupCount == beforeLookup)
        #expect(styler.sourceCacheClearCount == beforeClear)
        #expect(styler.runComputeCount == beforeRuns)
        #expect(model.missingNoteEvalCount == beforeMissing)

        // Baseline: full PreviewStyler rebuild + uncached missingNote per colour toggle.
        let baselineModel = fixtures.model(
            [fixtures.a, fixtures.b, fixtures.c], text: text, renderer: FontRenderer())
        let baselineEditor = PreviewTextEditor.makeEditor(model: baselineModel)
        let baseline = milliseconds {
            for step in 0..<toggles {
                baselineModel.colourByFont = step.isMultiple(of: 2)
                let configuration = baselineModel.previewConfiguration
                let freshStyler = PreviewStyler(
                    textView: baselineEditor.textView, renderer: baselineModel.renderer, configuration: configuration)
                withExtendedLifetime(freshStyler) {}
                _ = PreviewText.missingNote(configuration, text: baselineModel.recipe.sampleText)
            }
        }

        let speedup = baseline / max(optimized, 0.001)
        print(
            "Differential preview colour toggle (\(toggles) toggles, \(text.count) chars): "
                + "baseline=\(baseline)ms; optimized=\(optimized)ms; speedup=\(speedup)x; factor=\(factor)"
        )
        #expect(optimized < baseline)
        withExtendedLifetime(editor.scrollView) {}
        withExtendedLifetime(baselineEditor.scrollView) {}
    }

    private final class BenchmarkCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        var count: Int { lock.withLock { value } }
        func increment() { lock.withLock { value += 1 } }
    }

    @Test func typingWithSidebarAndBuildBenchmarkFasterThanCoupledState() async throws {
        let fixtures = try PreviewFixtureFonts()
        let largeText = String(repeating: "abc1, 漢，한→Ω ", count: 250)
        #expect(largeText.count >= 3000)
        let fontData = try Data(contentsOf: URL(fileURLWithPath: fixtures.a.path))
        func builtModel(_ temp: ShellTempDirectory, renderer: CountingFontRenderer) async throws -> AppModel {
            let engine = ShellFakeEngine()
            var services = AppServices.testing(root: temp.url, defaults: temp.defaults, renderer: renderer)
            services.engine = engine
            let model = AppModel(services: services)
            model.edit { recipe in
                // Use family labels the real fixtures can draw and non-nil shaping metadata as emitted by scan.
                for (var face, label) in zip([fixtures.a, fixtures.b, fixtures.c], ["abc", "漢", "Ω"]) {
                    face.family = label
                    face.shapesGroups = []
                    recipe.add(face)
                }
                recipe.setFamily("Bench Mix", byUser: true)
                recipe.setStyle("Regular", byUser: true)
                recipe.setSampleText(largeText)
            }
            model.build.build()
            await shellEventually { engine.forgeRequests.count == 1 }
            try engine.finish(
                report: ForgeReport(
                    outputPath: engine.forgeRequests.last?.outputPath ?? "", familyName: "Bench Mix",
                    styleName: "Regular",
                    postscriptName: "BenchMix-Regular", fullName: "Bench Mix Regular", totalCodepoints: 10,
                    totalGlyphs: 11,
                    licenceNotes: [], warnings: []), fontData: fontData)
            await shellEventually { model.build.state == .built }
            try #require(model.build.isFresh)
            guard case .built = model.previewConfiguration.mode else { throw ShellTestError("Expected built preview") }
            return model
        }
        let temp = try ShellTempDirectory(), baselineTemp = try ShellTempDirectory()
        let spy = CountingFontRenderer(), baselineSpy = CountingFontRenderer()
        let model = try await builtModel(temp, renderer: spy)
        let baselineModel = try await builtModel(baselineTemp, renderer: baselineSpy)
        defer {
            model.prepareForTermination()
            baselineModel.prepareForTermination()
            withExtendedLifetime((temp, baselineTemp)) {}
        }

        let editor = PreviewTextEditor.makeEditor(model: model)
        defer { withExtendedLifetime(editor.scrollView) {} }

        let column = RecipeColumn(model: model)
        let actionBar = ActionBarView(model: model)
        let commands = AppCommands(model: model)
        let pane = PreviewPane(model: model)
        let columnInvalidations = BenchmarkCounter()
        let actionBarInvalidations = BenchmarkCounter()
        let commandsInvalidations = BenchmarkCounter()
        let paneInvalidations = BenchmarkCounter()
        withObservationTracking {
            _ = column.body
        } onChange: {
            columnInvalidations.increment()
        }
        withObservationTracking {
            _ = actionBar.body
        } onChange: {
            actionBarInvalidations.increment()
        }
        withObservationTracking {
            _ = commands.body
        } onChange: {
            commandsInvalidations.increment()
        }
        withObservationTracking {
            _ = pane.body
        } onChange: {
            paneInvalidations.increment()
        }

        let keystrokes = 50
        spy.resetCounts()
        let fileExistsBefore = model.build.fileExistsCheckCount
        let commandStateBefore = model.commandStateEvaluationCount
        let end = NSRange(location: NSNotFound, length: 0)

        var optimizedSamples: [Double] = []
        for step in 0..<keystrokes {
            let ch = step.isMultiple(of: 2) ? "a" : "b"
            optimizedSamples.append(
                milliseconds {
                    editor.textView.insertText(ch, replacementRange: end)
                    editor.coordinator.refresh()
                    _ = model.missingNote(for: model.previewConfiguration)
                })
        }

        #expect(columnInvalidations.count == 0)
        #expect(actionBarInvalidations.count == 0)
        #expect(commandsInvalidations.count == 0)
        #expect(paneInvalidations.count == 0)
        #expect(model.build.fileExistsCheckCount == fileExistsBefore)
        #expect(model.commandStateEvaluationCount == commandStateBefore)
        #expect(spy.fontCalls == 0)

        // Baseline: coupled keystroke path rebuilding sidebar cards + renderer stat() + commands + action bar +
        // text comparison and caret attribution. Both paths use the memoized built-font missing note once.
        let baselineEditor = PreviewTextEditor.makeEditor(model: baselineModel)
        defer { withExtendedLifetime(baselineEditor.scrollView) {} }
        let baselineColumnState = RecipeColumnState.make(
            recipe: baselineModel.recipe, analysis: baselineModel.analysis, catalog: baselineModel.faceCatalog,
            isBuilding: false)

        var baselineSamples: [Double] = []
        for step in 0..<keystrokes {
            let ch = step.isMultiple(of: 2) ? "a" : "b"
            baselineSamples.append(
                milliseconds {
                    baselineEditor.textView.insertText(ch, replacementRange: end)
                    baselineEditor.coordinator.refresh()
                    _ = baselineModel.missingNote(for: baselineModel.previewConfiguration)
                    let state = RecipeColumnState.make(
                        recipe: baselineModel.recipe, analysis: baselineModel.analysis,
                        catalog: baselineModel.faceCatalog, isBuilding: false)
                    for card in state.cards {
                        if card.nameInOwnFace {
                            _ = try? baselineModel.renderer.font(for: .init(face: card.face, pointSize: 17))
                        }
                        if card.nativeInOwnFace {
                            _ = try? baselineModel.renderer.font(for: .init(face: card.face, pointSize: 12))
                        }
                    }
                    _ = baselineModel.commandState
                    _ = baselineModel.build.actionBarState
                    _ = baselineEditor.textView.string != baselineModel.recipe.sampleText
                    baselineEditor.coordinator.updateCaretAttribution(announce: false)
                })
        }
        #expect(baselineColumnState.cards.count == 3)
        #expect(baselineColumnState.cards.allSatisfy { $0.nameInOwnFace })
        #expect(baselineSpy.fontCalls >= 3 * keystrokes)
        #expect(model.recipe.sampleText == baselineModel.recipe.sampleText)

        let optMedian = optimizedSamples.sorted()[optimizedSamples.count / 2]
        let baseMedian = baselineSamples.sorted()[baselineSamples.count / 2]
        let speedup = baseMedian / max(optMedian, 0.001)
        print(
            "Typing with sidebar & build (\(keystrokes) keystrokes, \(largeText.count) chars): "
                + "baseline=\(baseMedian)ms; optimized=\(optMedian)ms; speedup=\(speedup)x; factor=\(factor)"
        )
        #expect(optMedian < baseMedian)
    }

    @Test func combinedTextAndModeUpdateRestylesDocumentOnce() throws {
        let fixtures = try PreviewFixtureFonts()
        let initialText = String(repeating: "abc1, 漢，한→Ω\n", count: 40)
        let updatedText = initialText + "abc1, 漢，한→Ω"
        let paragraphCount = 41
        let model = fixtures.model([fixtures.a, fixtures.b], text: initialText)
        let editor = PreviewTextEditor.makeEditor(model: model, recordHistory: true)
        defer { withExtendedLifetime(editor.scrollView) {} }
        let styler = try #require(editor.coordinator.styler)

        styler.resetRestyleLog()
        let runsBeforeModeChange = styler.runComputeCount
        let clearsBeforeModeChange = styler.sourceCacheClearCount
        model.recipe.setSampleText(updatedText)
        model.trial = PreviewTrial(mix: Mix(fonts: [.init(face: fixtures.b), .init(face: fixtures.a)]), banner: "Try")
        editor.coordinator.refresh()

        #expect(editor.textView.string == updatedText)
        #expect(styler.restyledRanges == [NSRange(location: 0, length: (updatedText as NSString).length)])
        #expect(styler.runComputeCount == runsBeforeModeChange + paragraphCount)
        #expect(styler.sourceCacheClearCount == clearsBeforeModeChange + 1)

        // Combined text replacement and display-only configuration change also restyles once and keeps sources.
        let secondText = updatedText + "\nabc"
        styler.resetRestyleLog()
        let runsBeforeColourChange = styler.runComputeCount
        let clearsBeforeColourChange = styler.sourceCacheClearCount
        model.recipe.setSampleText(secondText)
        model.colourByFont = true
        editor.coordinator.refresh()

        #expect(editor.textView.string == secondText)
        #expect(styler.restyledRanges == [NSRange(location: 0, length: (secondText as NSString).length)])
        #expect(styler.runComputeCount == runsBeforeColourChange + paragraphCount + 1)
        #expect(styler.sourceCacheClearCount == clearsBeforeColourChange)
    }
}
