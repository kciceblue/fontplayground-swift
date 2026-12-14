import CoreText
import FPCore
import Foundation
import Testing

@testable import FPAppUI

@MainActor struct PickerModelTests {
    typealias F = PickerTestFaces
    @Test func languagePickerListsEveryLanguage() {
        #expect(
            Languages.all.map(\.id.rawValue) == [
                "latin", "chinese_s", "chinese_t", "japanese", "korean", "greek", "cyrillic", "armenian_georgian",
                "hebrew", "arabic", "indic", "southeast_asian", "symbols", "any",
            ])
        #expect(Languages.all.map { EnglishText.languageLabel($0.id) }.count == 14)
    }
    @Test func titlesAndOpenState() {
        let model = F.model("latin"); #expect(model.title == "Choose your main font")
        model.open(F.context("chinese_s", main: F.l), catalog: F.catalog, status: .init())
        #expect(model.title == "Choose a font for Chinese")
        model.languageID = "any"; #expect(model.title == "Choose a font")
        model.query = "latin"
        model.open(F.context("latin", main: F.l, replace: F.z.key), catalog: F.catalog, status: .init())
        #expect(model.title == "Replace Picker Zeta" && model.currentFace == F.z)
        #expect(model.query.isEmpty && model.languageID == "latin")
    }
    @Test func useButtonNamesTheFamily() {
        let model = F.model("latin")
        #expect(model.useTitle == "Use Picker Latin" && model.isUseEnabled)
        model.query = "zeta"; #expect(model.useTitle == "Use Picker Zeta")
        model.query = "absent"; #expect(model.useTitle == "Use" && !model.isUseEnabled)
        #expect(PickerText.use(String(repeating: "a", count: 30)) == "Use " + String(repeating: "a", count: 23) + "…")
    }
    @Test func candidateIsDebounced() async throws {
        let clock = ManualClock(), model = PickerModel(candidateDelay: .milliseconds(50), clock: clock)
        var values: [FaceRecord?] = []
        model.onCandidate = { values.append($0) }
        model.open(F.context(), catalog: F.catalog, status: .init())
        try await pickerEventually { clock.waiting == [.milliseconds(50)] }
        clock.advance(by: .milliseconds(49)); #expect(clock.waiting == [.milliseconds(1)] && values.isEmpty)
        clock.advance(by: .milliseconds(1)); try await pickerEventually { !values.isEmpty }; #expect(values == [F.l])
        values = []
        // Each move restarts the wait, so 90 ms of browsing in 30 ms steps emits nothing.
        for _ in 0..<3 {
            model.move(by: 1); try await pickerEventually { clock.waiting == [.milliseconds(50)] }
            clock.advance(by: .milliseconds(30))
        }
        #expect(values.isEmpty && clock.waiting == [.milliseconds(20)] && clock.cancelled == 2)
        clock.advance(by: .milliseconds(20)); try await pickerEventually { values.count == 1 }; #expect(values == [F.z])
        model.query = "no match"; try await pickerEventually { clock.waiting == [.milliseconds(50)] }
        clock.advance(by: .milliseconds(50)); try await pickerEventually { values.count == 2 }
        #expect(values.last! == nil)
    }
    @Test func noCandidateAfterClose() async throws {
        let clock = ManualClock(), model = F.model(clock: clock); var count = 0
        model.onCandidate = { _ in count += 1 }
        // Closed before the candidate task starts: its sleep throws at once.
        model.cancel(); try await pickerEventually { clock.cancelled == 1 }
        clock.advance(by: .seconds(1)); #expect(count == 0)
        // Closed while the candidate waits: the wait is cancelled, not left to run out.
        model.open(F.context(), catalog: F.catalog, status: .init())
        try await pickerEventually { clock.waiting == [.milliseconds(50)] }
        clock.advance(by: .milliseconds(10)); model.cancel()
        #expect(clock.waiting.isEmpty && clock.cancelled == 2)
        clock.advance(by: .seconds(1)); #expect(count == 0)
    }
    @Test(arguments: [true, false])
    func finishingScanAnnouncesTheLatestSearch(catalogChanged: Bool) {
        let model = F.model("latin")
        defer { model.cancel() }
        var scanning = model.status
        scanning.isScanning = true
        model.statusChanged(scanning)
        model.query = "absent"
        model.setTypedQuery("")
        var announcements: [String] = []
        model.onScanStatusChanged = { message, _ in announcements.append(message) }
        if catalogChanged {
            model.catalogChanged([F.l], status: .init())
        } else {
            model.statusChanged(.init())
        }
        #expect(model.currentFace == F.l && model.isUseEnabled)
        #expect(!model.statusText.contains("absent") && announcements == [model.statusText])
    }
    @Test func scanLifecycleTexts() {
        let model = PickerModel(locale: Locale(identifier: "en_US"))
        var status = CatalogStatus(); status.isScanning = true
        model.open(F.context(), catalog: [], status: status); #expect(model.statusText == "Looking for fonts…")
        status.done = 340; status.total = 1101; model.catalogChanged([], status: status)
        #expect(model.statusText == "Looking for fonts… 340 / 1,101")
        #expect(PickerText.scanProgressAccessibilityLabel == "Scanning fonts")
        #expect(
            PickerText.scanProgressAccessibilityValue(done: 0, total: 0, locale: Locale(identifier: "en_US"))
                == "Starting scan")
        #expect(
            PickerText.scanProgressAccessibilityValue(done: 340, total: 1101, locale: Locale(identifier: "en_US"))
                == "340 of 1,101")
        status.isScanning = false; status.unreadable = [.init(path: "/x/bad.ttf", message: "TTLibError: bad")]
        model.catalogChanged(F.catalog, status: status)
        #expect(model.statusText == "6 fonts · 1 file couldn't be read")
        #expect(model.statusHelp == "/x/bad.ttf: TTLibError: bad")
        status.unreadable = (0..<3).map { .init(path: "/x/\($0).ttf", message: "bad") }
        model.catalogChanged([F.l], status: status); #expect(model.statusText == "1 font · 3 files couldn't be read")
        #expect(model.statusHelp.split(separator: "\n").count == 3)
        status.hiddenCount = 3; status.duplicateCount = 1; model.catalogChanged([F.l], status: status)
        #expect(model.statusHelp.hasSuffix("3 hidden system fonts and 1 duplicate aren't listed."))
        model.catalogChanged([], status: .init()); #expect(model.statusText == "0 fonts" && model.statusHelp.isEmpty)
    }
    @Test func rowsFollowARunningScanThrottled() async throws {
        let clock = ManualClock()
        let model = PickerModel(
            locale: Locale(identifier: "en_US"), candidateDelay: .milliseconds(50),
            refreshInterval: .milliseconds(300), clock: clock)
        var status = CatalogStatus(); status.isScanning = true
        model.open(F.context("latin"), catalog: [], status: status)
        model.catalogChanged([F.z], status: status)
        try await pickerEventually { clock.waiting == [.milliseconds(50), .milliseconds(300)] }
        clock.advance(by: .milliseconds(299)); #expect(clock.waiting == [.milliseconds(1)] && model.rows.isEmpty)
        clock.advance(by: .milliseconds(1)); try await pickerEventually { model.rows.count == 2 }
        #expect(F.rows(model) == ["All Latin fonts · 1", "Picker Zeta"])
        status.isScanning = false; model.catalogChanged([F.z, F.l], status: status)
        #expect(F.rows(model) == ["All Latin fonts · 2", "Picker Latin", "Picker Zeta"])
        #expect(model.currentFace == F.z && model.statusText == "2 fonts")
    }
    @Test func statusOnlyUpdatesDoNotRebuildPickerIndex() {
        let model = PickerModel(locale: Locale(identifier: "en_US"))
        var startedCount = 0
        model.scanStarted = { startedCount += 1 }
        model.open(F.context("latin"), catalog: F.catalog, status: .init())
        #expect(model.indexBuildCount == 1)

        var status = CatalogStatus()
        status.isScanning = true; status.done = 0; status.total = 120
        model.statusChanged(status)
        #expect(startedCount == 1)
        #expect(model.statusText == "Looking for fonts… 0 / 120")
        #expect(model.indexBuildCount == 1)

        status.done = 60
        model.statusChanged(status)
        #expect(model.statusText == "Looking for fonts… 60 / 120")
        #expect(model.indexBuildCount == 1)

        model.catalogChanged(F.catalog, status: status)
        #expect(model.indexBuildCount == 1)

        status.isScanning = false; status.done = 120
        model.statusChanged(status)
        #expect(model.statusText == "6 fonts")
        #expect(model.indexBuildCount == 1)

        model.catalogChanged([F.l], status: status)
        #expect(model.indexBuildCount == 2)
    }
    @Test func reopenWithUnchangedCatalogReusesIndexAndRefreshesPreparedOnContextChange() {
        let model = PickerModel(locale: Locale(identifier: "en_US"))
        model.open(F.context("latin", keys: [F.l.key]), catalog: F.catalog, status: .init())
        #expect(model.indexBuildCount == 1 && model.prepareCount == 1 && model.rowsVersion == 1)
        #expect(model.rows.compactMap(\.familyRow).first { $0.family == "Picker Latin" }?.inRecipe == true)
        #expect(model.rows.compactMap(\.familyRow).first { $0.family == "Picker Zeta" }?.inRecipe == false)

        model.query = "zeta"
        #expect(model.indexBuildCount == 1 && model.prepareCount == 1 && model.rowsVersion == 2)
        model.showsUnshapable = true
        #expect(model.indexBuildCount == 1 && model.prepareCount == 1 && model.rowsVersion == 2)

        model.open(F.context("latin", keys: [F.z.key]), catalog: F.catalog, status: .init())
        #expect(model.indexBuildCount == 1 && model.prepareCount == 2)
        #expect(model.rows.compactMap(\.familyRow).first { $0.family == "Picker Latin" }?.inRecipe == false)
        #expect(model.rows.compactMap(\.familyRow).first { $0.family == "Picker Zeta" }?.inRecipe == true)

        model.open(F.context("latin", main: F.lb), catalog: F.catalog, status: .init())
        #expect(model.indexBuildCount == 1 && model.prepareCount == 3)

        model.open(F.context("latin"), catalog: [F.l, F.z], status: .init())
        #expect(model.indexBuildCount == 2 && model.prepareCount == 4)
    }
    @Test func statusTextUsesIndexVisibleFaceCount() {
        let hidden = F.make(".Apple SD Gothic NeoI", points: F.han + F.latin, extra: ["hidden": true])
        let suspicious = F.make(".LastResort", points: F.han + F.latin, extra: ["suspicious_coverage": true])
        let catalog = [F.l, F.z, F.x, hidden, suspicious]
        let model = PickerModel(locale: Locale(identifier: "en_US"))
        model.open(F.context("latin"), catalog: catalog, status: .init())
        #expect(model.statusText == "3 fonts")
        model.open(F.context("any"), catalog: catalog, status: .init())
        #expect(model.indexBuildCount == 1 && model.statusText == "3 fonts")
        model.catalogChanged([F.l, F.x], status: .init())
        #expect(model.statusText == "2 fonts")
    }
    @Test func queryFilteringShowsMatchingSuggestionsBeyondTopThreeCap() {
        let alpha = F.make("Picker Alpha")
        let beta = F.make("Picker Beta")
        let gamma = F.make("Picker Gamma")
        let delta = F.make("Picker Delta")
        let catalog = [alpha, beta, gamma, delta]
        let model = F.model(
            context: F.context("latin", suggestions: [alpha, alpha, beta, gamma, delta]), catalog: catalog)
        func suggestedFamilies() -> [String] {
            model.rows.compactMap(\.familyRow).filter { $0.section == .suggested }.map(\.family)
        }
        #expect(suggestedFamilies() == ["Picker Alpha", "Picker Beta", "Picker Gamma"])
        model.query = "delta"
        #expect(suggestedFamilies() == ["Picker Delta"] && model.prepareCount == 1)
        model.query = ""
        #expect(suggestedFamilies() == ["Picker Alpha", "Picker Beta", "Picker Gamma"] && model.prepareCount == 1)
    }
    @Test func removedStyleCannotBeUsedDuringOrAfterAScan() {
        let model = F.model("latin", catalog: [F.l, F.lb])
        model.chosenStyle = F.lb
        var status = CatalogStatus()
        status.isScanning = true
        model.catalogChanged([F.l], status: status)
        // The list can lag the catalog until the throttle fires. Never accept the vanished style meanwhile.
        #expect(model.currentFace != F.lb && model.use() == nil && model.isOpen)
        model.statusChanged(.init())
        #expect(model.currentRow?.styles == [F.l] && model.chosenStyle == nil)
        #expect(model.use() == F.l)
    }
    @Test func selectedStyleAndSuggestionsResolveAgainstTheLatestCatalog() {
        let model = F.model("latin", catalog: [F.l, F.lb])
        model.chosenStyle = F.lb
        var revised = F.lb
        revised.mtime += 10
        model.catalogChanged([F.l, revised], status: .init())
        #expect(model.chosenStyle == revised && model.use() == revised)

        model.open(F.context("latin", suggestions: [F.lb]), catalog: [F.lb, F.l], status: .init())
        #expect(model.currentRowID?.section == .suggested)
        model.catalogChanged([F.l, revised], status: .init())
        #expect(model.currentFace == revised)
        model.catalogChanged([F.l], status: .init())
        #expect(model.rows.allSatisfy { $0.id.section != .suggested })
        #expect(model.use() == F.l)
    }
    @Test func styleMenuChoosesAnotherStyle() async throws {
        let model = F.model("latin"); var candidates: [FaceRecord?] = []; model.onCandidate = { candidates.append($0) }
        #expect(model.currentRow?.styles == [F.l, F.lb])
        model.chosenStyle = F.lb
        try await pickerEventually { candidates.count == 1 }; #expect(candidates == [F.lb])
        #expect(model.use() == F.lb)
        model.open(F.context("latin"), catalog: F.catalog, status: .init()); model.chosenStyle = F.lb; model.move(by: 1)
        #expect(model.chosenStyle == nil && model.currentRow?.styles.count == 1)
    }
    @Test func trialBannerSaysWhatIsTried() {
        let suffix = " — ↑ ↓ try the next font, Return uses it."
        #expect(
            PickerText.trialBanner(family: "A", languageID: nil, replacedFamily: nil, first: true)
                == "Trying A as your main font" + suffix)
        #expect(
            PickerText.trialBanner(family: "A", languageID: nil, replacedFamily: "B", first: false)
                == "Trying A instead of B" + suffix)
        #expect(
            PickerText.trialBanner(family: "A", languageID: "any", replacedFamily: nil, first: false) == "Trying A"
                + suffix)
        #expect(
            PickerText.trialBanner(family: "A", languageID: "chinese_s", replacedFamily: nil, first: false)
                == "Trying A for Chinese" + suffix)
    }
    @Test func rowFontsRespectTheBudgetAndCache() async throws {
        let renderer = PickerTestRenderer(delay: 0.003), cache = RowFontCache(renderer: renderer)
        defer { cache.removeAll() }
        let faces = (0..<20).map { F.make("Cache \($0)") }; var ready: Set<FaceKey> = []
        cache.onFontsReady = { ready.formUnion($0) }
        #expect(cache.font(for: faces[0], size: 18) == nil)
        for face in faces.dropFirst() { #expect(cache.font(for: face, size: 18) == nil) }
        try await pickerEventually(timeout: .seconds(30)) {
            renderer.count == 20 && cache.font(for: faces[0], size: 18) != nil && !ready.isEmpty
        }
        #expect(!renderer.loadedOnMainThread)
        let first = try #require(cache.font(for: faces[0], size: 18))
        #expect(cache.font(for: faces[0], size: 18) === first)

        let lruRenderer = PickerTestRenderer(),
            lru = RowFontCache(renderer: lruRenderer, capacity: 4, maxConcurrentLoads: 1)
        defer { lru.removeAll() }
        for face in faces.prefix(4) {
            _ = lru.font(for: face, size: 18)
            try await pickerEventually { lru.font(for: face, size: 18) != nil }
        }
        #expect(lru.font(for: faces[0], size: 18) != nil)
        _ = lru.font(for: faces[4], size: 18)
        try await pickerEventually { lru.font(for: faces[4], size: 18) != nil }
        #expect(lru.font(for: faces[0], size: 18) != nil && lruRenderer.count == 5)
        #expect(lru.font(for: faces[1], size: 18) == nil)
        try await pickerEventually { lruRenderer.count == 6 && lru.font(for: faces[1], size: 18) != nil }

        let failingRenderer = PickerTestRenderer(failurePath: F.l.path),
            failing = RowFontCache(renderer: failingRenderer)
        defer { failing.removeAll() }
        #expect(failing.font(for: F.l, size: 18) == nil)
        try await pickerEventually { failing.isIdle }
        #expect(failing.font(for: F.l, size: 18) == nil)
        #expect(failing.isIdle && failingRenderer.count == 1)
    }
    @Test func rowFontCachePrioritizesVisiblePrunesOffscreenAndCapsPending() async throws {
        let renderer = PickerTestRenderer(delay: 0.005)
        let cache = RowFontCache(renderer: renderer, maxConcurrentLoads: 1, maxPending: 4)
        defer { cache.removeAll() }
        let stale = (0..<6).map { F.make("Stale \($0)") }
        let visible = [F.make("Visible A"), F.make("Visible B")]
        let margin = [F.make("Margin A"), F.make("Margin B")]

        cache.updateViewport(visible: stale, margin: margin, sizes: [18])
        #expect(cache.pendingCount == 4 && renderer.count == 0)

        cache.updateViewport(visible: visible, margin: margin, sizes: [18])
        #expect(cache.pendingCount <= 4)
        try await pickerEventually(timeout: .seconds(10)) {
            cache.isCached(visible[0], size: 18)
                && cache.isCached(visible[1], size: 18)
                && cache.isCached(margin[0], size: 18)
                && cache.isCached(margin[1], size: 18)
        }
        let order = renderer.loadedKeys
        let vis0 = try #require(order.firstIndex(of: visible[0].key))
        let vis1 = try #require(order.firstIndex(of: visible[1].key))
        let mar0 = try #require(order.firstIndex(of: margin[0].key))
        #expect(vis0 < mar0 && vis1 < mar0)
        // Synchronous scrolling replaced the entire viewport before the next actor turn.
        #expect(stale.allSatisfy { !order.contains($0.key) })
    }
    @Test func invalidationDiscardsLateResultsAndRecoversTheWorkerSlot() async throws {
        let gate = DispatchSemaphore(value: 0)
        let stale = F.l, current = F.z
        let renderer = PickerTestRenderer { face in
            if face.key == stale.key { _ = gate.wait(timeout: .now() + 10) }
        }
        let cache = RowFontCache(renderer: renderer, maxConcurrentLoads: 1)
        defer { gate.signal(); cache.removeAll() }
        var ready: Set<FaceKey> = []
        cache.onFontsReady = { ready.formUnion($0) }
        _ = cache.font(for: stale, size: 18)
        try await pickerEventually { renderer.count == 1 }
        cache.invalidateCatalog()
        cache.updateViewport(visible: [current], margin: [], sizes: [18])
        await Task.yield()
        #expect(renderer.count == 1 && cache.pendingCount == 1)
        gate.signal()
        try await pickerEventually { cache.isIdle && ready.contains(current.key) }
        #expect(ready == [current.key] && renderer.loadedKeys == [stale.key, current.key])
        #expect(!cache.isCached(stale, size: 18) && cache.isCached(current, size: 18))
    }
    @Test func staleRowCannotSupplyAReplacementAtTheSameKey() async throws {
        let renderer = PickerTestRenderer()
        let cache = RowFontCache(renderer: renderer)
        defer { cache.removeAll() }
        var replacement = F.l
        replacement.mtime += 1
        #expect(cache.font(for: F.l, size: 18) == nil)
        #expect(cache.font(for: replacement, size: 18) == nil)
        try await pickerEventually { cache.isIdle }
        #expect(renderer.count == 2 && cache.cachedCount == 2)
    }
    @Test func failedRowDoesNotHideANormalizedReplacement() async throws {
        let old = F.make("Alias", path: "/picker/Caf\u{e9}.ttf")
        let new = F.make("Alias", path: "/picker/Cafe\u{301}.ttf")
        #expect(old.key == new.key && old != new)
        let renderer = PickerTestRenderer(failurePath: old.path)
        let cache = RowFontCache(renderer: renderer)
        defer { cache.removeAll() }
        #expect(cache.font(for: old, size: 18) == nil)
        try await pickerEventually { cache.isIdle }
        #expect(cache.font(for: new, size: 18) == nil)
        try await pickerEventually { cache.isIdle }
        #expect(cache.font(for: new, size: 18) != nil && renderer.count == 2)
    }
    @Test(arguments: [true, false])
    func pendingQueryPausesUseAndFeedbackUntilRestored(typed: Bool) async throws {
        let clock = ManualClock()
        let model = PickerModel(clock: clock)
        defer { model.cancel() }
        var candidates: [FaceRecord?] = []
        var changes = 0
        model.onCandidate = { candidates.append($0) }
        model.onFilterStatusChanged = { changes += 1 }
        model.open(F.context("latin"), catalog: F.catalog, status: .init())
        try await pickerEventually { clock.waiting == [.milliseconds(120)] }
        clock.advance(by: .milliseconds(110))
        model.setTypedQuery("zeta")
        #expect(!model.isUseEnabled && model.filterAnnouncement == nil)
        try await pickerEventually { clock.waiting == [.milliseconds(60)] }
        clock.advance(by: .milliseconds(20))
        if typed { model.setTypedQuery("") } else { model.query = "" }
        #expect(model.isUseEnabled && model.currentFace == F.l && changes == 1)
        try await pickerEventually { clock.waiting == [.milliseconds(120)] }
        #expect(candidates.isEmpty)
        clock.advance(by: .milliseconds(120))
        try await pickerEventually { candidates == [F.l] }
    }
    @Test func pageUsesTheFilteredViewport() {
        let model = F.model(catalog: (0..<15).map { F.make("Family \($0)") })
        defer { model.cancel() }
        model.query = "absent"
        model.setTypedQuery("")
        let handled = SearchFieldView.Coordinator.handle(
            NSSelectorFromString("pageDown:"), model: model, visibleRows: min(5, model.rows.count))
        #expect(handled && model.currentFace?.family == "Family 5")
    }
    @Test func typedQueryIsDebouncedAndFlushesBeforeCommands() async throws {
        let clock = ManualClock()
        // Keep the candidate timer outside the query timer's entire test interval.
        let model = PickerModel(
            locale: Locale(identifier: "en_US"), candidateDelay: .seconds(1),
            refreshInterval: .milliseconds(300), queryDelay: .milliseconds(60), clock: clock)
        model.open(F.context("latin"), catalog: F.catalog, status: .init())
        let initialBuilds = model.rowBuildCount

        model.setTypedQuery("z")
        #expect(model.query == "z" && model.rowBuildCount == initialBuilds)
        try await pickerEventually { clock.waiting.contains(.milliseconds(60)) }
        clock.advance(by: .milliseconds(30))
        model.setTypedQuery("ze")
        clock.advance(by: .milliseconds(30))
        model.setTypedQuery("zeta")
        #expect(model.rowBuildCount == initialBuilds)

        try await pickerEventually { clock.waiting.contains(.milliseconds(60)) }
        clock.advance(by: .milliseconds(59))
        #expect(model.rowBuildCount == initialBuilds)
        clock.advance(by: .milliseconds(1))
        try await pickerEventually { model.rowBuildCount == initialBuilds + 1 }
        #expect(F.families(model) == ["Picker Zeta"] && model.currentFace == F.z)

        // Pressing Return before the debounce timer fires flushes the pending query and chooses the match.
        var chosen: FaceRecord?
        model.onUse = { chosen = $0 }
        model.setTypedQuery("latin")
        #expect(model.rowBuildCount == initialBuilds + 1)
        #expect(
            SearchFieldView.Coordinator.handle(
                NSSelectorFromString("insertNewline:"), model: model, visibleRows: 10))
        #expect(chosen == F.l && !model.isOpen)

        // Arrow navigation also flushes the pending query before moving selection.
        model.open(F.context("latin"), catalog: F.catalog, status: .init())
        let buildsAfterReopen = model.rowBuildCount
        model.setTypedQuery("zeta")
        #expect(model.rowBuildCount == buildsAfterReopen)
        #expect(
            SearchFieldView.Coordinator.handle(
                NSSelectorFromString("moveDown:"), model: model, visibleRows: 10))
        #expect(model.rowBuildCount == buildsAfterReopen + 1 && model.currentFace == F.z)
    }
}
