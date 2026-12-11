import CoreText
import FPCore
import FPMacServices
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
    @Test func scanLifecycleTexts() {
        let model = PickerModel(locale: Locale(identifier: "en_US"))
        var status = CatalogStatus(); status.isScanning = true
        model.open(F.context(), catalog: [], status: status); #expect(model.statusText == "Looking for fonts…")
        status.done = 340; status.total = 1101; model.catalogChanged([], status: status)
        #expect(model.statusText == "Looking for fonts… 340 / 1,101")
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
        let faces = (0..<20).map { F.make("Cache \($0)") }
        var ready: Set<FaceKey> = []
        cache.onFontsReady = { ready.formUnion($0) }
        for face in faces {
            #expect(cache.font(for: face, size: 18) == nil)
        }
        try await pickerEventually(timeout: .seconds(30)) { ready.count == 20 }
        let first = try #require(cache.font(for: faces[0], size: 18))
        #expect(cache.font(for: faces[0], size: 18) === first && renderer.count == 20)

        let lruRenderer = PickerTestRenderer(), lru = RowFontCache(renderer: lruRenderer, capacity: 4)
        defer { lru.removeAll() }
        var lruReady: Set<FaceKey> = []
        lru.onFontsReady = { lruReady.formUnion($0) }
        for face in faces.prefix(4) { #expect(lru.font(for: face, size: 18) == nil) }
        try await pickerEventually { lruReady.count == 4 }
        #expect(lru.font(for: faces[0], size: 18) != nil)
        #expect(lru.font(for: faces[4], size: 18) == nil)
        try await pickerEventually { lruReady.contains(faces[4].key) }
        #expect(lru.font(for: faces[0], size: 18) != nil && lruRenderer.count == 5)
        #expect(lru.font(for: faces[1], size: 18) == nil)
        try await pickerEventually { lruRenderer.count == 6 && lru.font(for: faces[1], size: 18) != nil }

        let failingRenderer = PickerTestRenderer(failurePath: F.l.path)
        let failing = RowFontCache(renderer: failingRenderer)
        defer { failing.removeAll() }
        var failingReady: Set<FaceKey> = []
        failing.onFontsReady = { failingReady.formUnion($0) }
        #expect(failing.font(for: F.l, size: 18) == nil)
        #expect(failing.font(for: F.z, size: 18) == nil)
        try await pickerEventually { failingReady.contains(F.z.key) }
        #expect(!failingReady.contains(F.l.key))
        #expect(failing.font(for: F.l, size: 18) == nil)
        try await Task.sleep(for: .milliseconds(20))
        #expect(failing.font(for: F.l, size: 18) == nil && failingRenderer.count == 2)
    }

    @Test func rowFontsLoadOffMainThread() async throws {
        let renderer = OffMainThreadTestRenderer()
        let cache = RowFontCache(renderer: renderer)
        defer { cache.removeAll() }
        var ready: Set<FaceKey> = []
        cache.onFontsReady = { ready.formUnion($0) }
        #expect(cache.font(for: F.l, size: 18) == nil)
        cache.prefetch([F.z], sizes: [14])
        try await pickerEventually { ready.contains(F.l.key) && ready.contains(F.z.key) }
        #expect(renderer.count == 2 && !renderer.calledOnMainThread)
        #expect(cache.font(for: F.l, size: 18) != nil && cache.font(for: F.z, size: 14) != nil)
    }

    @Test func rowFontsRemoveAllDiscardsInFlightResults() async throws {
        let stale = F.make("Stale")
        let fresh = F.make("Fresh")
        let renderer = BlockingTestRenderer(blockedPath: stale.path)
        let cache = RowFontCache(renderer: renderer)
        defer {
            renderer.unblock()
            cache.removeAll()
        }
        var ready: Set<FaceKey> = []
        cache.onFontsReady = { ready.formUnion($0) }
        #expect(cache.font(for: stale, size: 18) == nil)
        try await pickerEventually { renderer.enteredBlocked }
        cache.removeAll()
        #expect(cache.font(for: fresh, size: 18) == nil)
        renderer.unblock()
        try await pickerEventually { ready.contains(fresh.key) }
        #expect(ready == [fresh.key])
        #expect(cache.font(for: fresh, size: 18) != nil)
        #expect(cache.font(for: stale, size: 18) == nil)
    }

    @Test func rowFontsPrioritizeVisibleMissesOverPrefetch() async throws {
        let offscreen = (0..<4).map { F.make("Offscreen \($0)") }
        let visible = F.make("Visible")
        let renderer = RecordingOrderTestRenderer()
        let cache = RowFontCache(renderer: renderer, batchSize: 1)
        defer { cache.removeAll() }
        var ready: Set<FaceKey> = []
        cache.onFontsReady = { ready.formUnion($0) }
        cache.prefetch(offscreen, sizes: [18])
        #expect(cache.font(for: visible, size: 18) == nil)
        #expect(cache.font(for: offscreen[3], size: 18) == nil)
        try await pickerEventually { ready.count == 5 }
        let order = renderer.order
        #expect(Array(order.prefix(2)) == [visible.key, offscreen[3].key])
    }
}

private final class OffMainThreadTestRenderer: FontRendering, @unchecked Sendable {
    private let lock = NSLock()
    private var calls = 0
    private var sawMainThread = false
    var count: Int { lock.withLock { calls } }
    var calledOnMainThread: Bool { lock.withLock { sawMainThread } }

    func font(for request: FaceRenderRequest) throws -> RenderedFont {
        let isMain = Thread.isMainThread
        #expect(!isMain)
        lock.withLock {
            calls += 1
            if isMain { sawMainThread = true }
        }
        return RenderedFont(
            ctFont: CTFontCreateUIFontForLanguage(.system, request.pointSize, nil)!,
            fileURL: URL(fileURLWithPath: request.face.path), postscriptName: "PickerSystem",
            pointSize: request.pointSize)
    }
    func builtFont(at url: URL, pointSize: CGFloat) throws -> RenderedFont {
        throw RenderError.fileMissing(path: url.path)
    }
    func hasGlyph(for scalar: Unicode.Scalar, in font: RenderedFont) -> Bool { true }
    func missingScalars(in text: String, for font: RenderedFont) -> [Unicode.Scalar] { [] }
    func coverage(of font: RenderedFont) -> CodepointSet { .empty }
    func invalidate(path: String) {}
    func invalidateAll() {}
}

private final class BlockingTestRenderer: FontRendering, @unchecked Sendable {
    private let blockedPath: String
    private let lock = NSLock()
    private let gate = DispatchSemaphore(value: 0)
    private var didEnter = false
    private var released = false
    var enteredBlocked: Bool { lock.withLock { didEnter } }

    init(blockedPath: String) { self.blockedPath = blockedPath }

    func unblock() {
        let shouldSignal = lock.withLock {
            guard !released else { return false }
            released = true
            return true
        }
        if shouldSignal { gate.signal() }
    }

    func font(for request: FaceRenderRequest) throws -> RenderedFont {
        if request.face.path == blockedPath {
            let shouldWait = lock.withLock {
                didEnter = true
                return !released
            }
            if shouldWait { gate.wait() }
        }
        return RenderedFont(
            ctFont: CTFontCreateUIFontForLanguage(.system, request.pointSize, nil)!,
            fileURL: URL(fileURLWithPath: request.face.path), postscriptName: "PickerSystem",
            pointSize: request.pointSize)
    }
    func builtFont(at url: URL, pointSize: CGFloat) throws -> RenderedFont {
        throw RenderError.fileMissing(path: url.path)
    }
    func hasGlyph(for scalar: Unicode.Scalar, in font: RenderedFont) -> Bool { true }
    func missingScalars(in text: String, for font: RenderedFont) -> [Unicode.Scalar] { [] }
    func coverage(of font: RenderedFont) -> CodepointSet { .empty }
    func invalidate(path: String) {}
    func invalidateAll() {}
}

private final class RecordingOrderTestRenderer: FontRendering, @unchecked Sendable {
    private let lock = NSLock()
    private var loaded: [FaceKey] = []
    var order: [FaceKey] { lock.withLock { loaded } }

    func font(for request: FaceRenderRequest) throws -> RenderedFont {
        lock.withLock { loaded.append(request.face.key) }
        return RenderedFont(
            ctFont: CTFontCreateUIFontForLanguage(.system, request.pointSize, nil)!,
            fileURL: URL(fileURLWithPath: request.face.path), postscriptName: "PickerSystem",
            pointSize: request.pointSize)
    }
    func builtFont(at url: URL, pointSize: CGFloat) throws -> RenderedFont {
        throw RenderError.fileMissing(path: url.path)
    }
    func hasGlyph(for scalar: Unicode.Scalar, in font: RenderedFont) -> Bool { true }
    func missingScalars(in text: String, for font: RenderedFont) -> [Unicode.Scalar] { [] }
    func coverage(of font: RenderedFont) -> CodepointSet { .empty }
    func invalidate(path: String) {}
    func invalidateAll() {}
}
