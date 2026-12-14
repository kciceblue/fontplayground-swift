import FPCore
import FPEngineClient
import FPMacServices
import Foundation
import Observation
import SwiftUI

public enum LaunchPhase: Equatable, Sendable { case starting, loadingFonts, ready }
public enum EngineStatus: Equatable, Sendable { case unknown, available(EngineHello), unavailable(String) }
public struct CatalogStatus: Equatable, Sendable {
    public struct Unreadable: Equatable, Sendable {
        public var path: String
        public var message: String
        public init(path: String, message: String) { self.path = path; self.message = message }
    }
    public var isScanning = false
    public var done = 0
    public var total = 0
    public var faceCount = 0
    public var unreadable: [Unreadable] = []
    public var hiddenCount = 0
    public var duplicateCount = 0
    public init() {}
}
private struct MissingNoteCacheKey: Equatable {
    var mode: PreviewMode
    var sampleText: String
    var interfaceLanguage: InterfaceLanguage
    // String == is canonical equivalence ("é" == "e\u{301}"), but missing characters are found per scalar.
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.sampleText.utf8.elementsEqual(rhs.sampleText.utf8) && lhs.interfaceLanguage == rhs.interfaceLanguage
            && lhs.mode.hasSameRouting(as: rhs.mode)
    }
}

@MainActor @Observable public final class AppModel {
    public let services: AppServices
    public let settings: SettingsStore
    public let build: BuildController
    public let renderer: any FontRendering
    public let announcements: AccessibilityAnnouncementCoordinator
    @ObservationIgnored let previewController: PreviewController
    @ObservationIgnored private var recipeStorage: Recipe
    @ObservationIgnored private var analysisStorage: RecipeAnalysis
    private(set) var structuralRecipe: Recipe
    private(set) var structuralAnalysis: RecipeAnalysis
    // The synthesized String setter suppresses canonically equivalent edits. Coverage and
    // missing-glyph warnings depend on exact scalars, so publish our own mutation below.
    @ObservationIgnored private var sampleStorage: String
    public var previewSampleText: String {
        access(keyPath: \.previewSampleText)
        return sampleStorage
    }
    public private(set) var missingSampleCharacters: [Unicode.Scalar]
    private(set) var singleMaterialPrompt: PromptState?
    private(set) var shapingProblemsByFaceKey: [FaceKey: [ShapingProblem]]
    private(set) var externalSampleTextRevision = 0
    @ObservationIgnored private(set) var sampleTextRevision = 0
    public var recipe: Recipe {
        get {
            access(keyPath: \.structuralRecipe)
            access(keyPath: \.previewSampleText)
            return recipeStorage
        }
        set {
            let old = recipeStorage
            guard newValue != old else { return }
            recipeStorage = newValue
            recipeDidChange(from: old)
        }
    }
    public var analysis: RecipeAnalysis {
        access(keyPath: \.structuralAnalysis)
        access(keyPath: \.missingSampleCharacters)
        return analysisStorage
    }
    public var forgeSpec: ForgeSpec { structuralAnalysis.forgeSpec }
    @ObservationIgnored var commandStateEvaluationCount = 0
    public internal(set) var catalogFaces: [FaceRecord] = [] {
        didSet {
            if !applyingSnapshotFaces { appliedFacesRevision = 0 }
            if oldValue != catalogFaces {
                // Installs and removals can replace a face at the same key without starting a scan.
                rowFontCache.invalidateCatalog()
                faceCatalog = FaceCatalog(catalogFaces)
                faceCatalogBuildCount += 1
            }
        }
    }
    public private(set) var faceCatalog = FaceCatalog([])
    public internal(set) var catalogStatus = CatalogStatus() {
        didSet {
            if !oldValue.isScanning && catalogStatus.isScanning {
                rowFontCache.invalidateCatalog()
            }
        }
    }
    public var isBuilding = false {
        didSet {
            if isBuilding {
                // Every build progress tick sets this again; close the picker and its speech only on entry.
                if !oldValue {
                    picker.cancel()
                    announcements.clear(.pickerFilter); announcements.clear(.trialBanner)
                    announcements.clear(.pickerScan)
                }
                pickRequest = nil; trial = nil
            } else {
                runDeferredReconcile()
            }
        }
    }
    public var pickRequest: PickRequest?
    let picker: PickerModel
    @ObservationIgnored let rowFontCache: RowFontCache
    var platformPreferredNames: [String: String] = [:]
    @ObservationIgnored var platformFontLookup: (@Sendable ([String: String]) async -> [String: String])? = nil
    public var trial: PreviewTrial? {
        didSet {
            guard trial != oldValue else { return }
            if let banner = trial?.banner {
                announcements.announce(banner, priority: .low, channel: .trialBanner)
            } else {
                announcements.clear(.trialBanner)
            }
            updateBuiltPreviewAnnouncement()
            scheduleMissingGlyphAnnouncement()
        }
    }
    public var builtFont: BuiltFontPreview? {
        didSet {
            guard builtFont != oldValue else { return }
            updateBuiltPreviewAnnouncement()
            scheduleMissingGlyphAnnouncement()
        }
    }
    public var previewPointSize: Int { didSet { if oldValue != previewPointSize { schedulePreferenceSave() } } }
    public var colourByFont: Bool { didSet { if oldValue != colourByFont { schedulePreferenceSave() } } }
    public internal(set) var previewCaretAttribution: PreviewCaretAttribution?
    public private(set) var launchPhase: LaunchPhase = .starting
    public private(set) var engineStatus: EngineStatus = .unknown
    public private(set) var increaseContrast: Bool
    public internal(set) var interfaceLanguage: InterfaceLanguage
    /// Set by Quit and Reopen; cleared when the quit is cancelled (localisation.md D5).
    public internal(set) var relaunchRequested = false
    public private(set) var folderIssues: [String: String] = [:]
    public var notices: [AppNotice] = []
    public var alert: AlertContent?
    /// Quit and Reopen after a language change; Settings presents it (localisation.md D5).
    public var languagePrompt: AlertContent?
    public var sheet: SheetContent?
    public var inspectorPresented: Bool {
        didSet { settings.inspectorPresented = inspectorPresented }
    }
    public var sidebarVisibility: NavigationSplitViewVisibility = .automatic
    @ObservationIgnored private var mainWindowContentWidth: Double?
    /// Set by the main window: runs the presentation after the sidebar collapse is laid out, keeping the window's frame.
    @ObservationIgnored var presentInspector: ((@escaping @MainActor () -> Void) -> Void)?
    @ObservationIgnored var inspectorPending = false
    @ObservationIgnored var launchTask: Task<Void, Never>?
    @ObservationIgnored var helloTask: Task<Void, Never>?
    @ObservationIgnored var observationTask: Task<Void, Never>?
    @ObservationIgnored var systemTask: Task<Void, Never>?
    @ObservationIgnored var autosaveTask: Task<Void, Never>?
    @ObservationIgnored var preferenceTask: Task<Void, Never>?
    @ObservationIgnored var autosavePending = false
    @ObservationIgnored var preferencesPending = false
    @ObservationIgnored var autosaveFailureReported = false
    /// Set once the engine check or the first catalog refresh has reported the engine unavailable at launch
    /// (`postLaunchEngineUnavailable`).
    @ObservationIgnored var launchEngineUnavailableReported = false
    @ObservationIgnored var restorationWarnings: [String] = []
    @ObservationIgnored var pendingDocument: RecipeDocument?
    @ObservationIgnored var pendingLegacy: (data: Data, resuming: Bool)?
    @ObservationIgnored var legacySettingsImported = false
    @ObservationIgnored var handledGeneration = -1
    @ObservationIgnored var appliedFacesRevision = 0
    @ObservationIgnored var applyingSnapshotFaces = false
    @ObservationIgnored var deferredSnapshot: CatalogSnapshot?
    @ObservationIgnored var terminated = false
    @ObservationIgnored var finalFlushStarted = false
    @ObservationIgnored var faceCatalogBuildCount = 0
    @ObservationIgnored var analysisRunCount = 0
    @ObservationIgnored var fullPlanCount = 0
    @ObservationIgnored var lastAnalysisStage: RecipeAnalysisStage?
    @ObservationIgnored var advancedModelBuildCount = 0
    @ObservationIgnored private var cachedAdvancedModel: (key: AdvancedModelCacheKey, value: AdvancedModel)?
    @ObservationIgnored var missingNoteEvalCount = 0
    @ObservationIgnored private var cachedMissingNote: (key: MissingNoteCacheKey, value: MissingNote?)?
    func updateMainWindowContentWidth(_ width: Double) {
        guard width.isFinite && width > 0 else { return }
        mainWindowContentWidth = width
        if inspectorPresented { makeRoomForInspector() }
    }
    func presentAdvanced() {
        guard !inspectorPresented, !inspectorPending else { return }
        makeRoomForInspector()
        guard let presentInspector else { inspectorPresented = true; return }
        // WP-701 finding H: collapsing the sidebar and presenting the inspector in one update left the
        // inspector collapsed at half-screen width until an unrelated update.
        inspectorPending = true
        presentInspector { [weak self] in
            guard let self, self.inspectorPending else { return }
            self.inspectorPending = false; self.inspectorPresented = true
        }
    }
    func hideAdvanced() { inspectorPending = false; inspectorPresented = false }
    private func makeRoomForInspector() {
        guard let mainWindowContentWidth,
            mainWindowContentWidth < MainWindowGeometry.minWidthWithSidebarAndInspector,
            sidebarVisibility != .detailOnly
        else { return }
        // UI-15: collapse before presentation; native minimum-size propagation otherwise widens the window first.
        sidebarVisibility = .detailOnly
    }
    public init(services: AppServices, clock: any Clock<Duration> = ContinuousClock()) {
        self.services = services
        settings = SettingsStore(defaults: services.defaults, probe: services.fileProbe)
        renderer = services.renderer; build = BuildController()
        announcements = AccessibilityAnnouncementCoordinator(system: services.system, clock: clock)
        previewController = PreviewController(clock: clock)
        let picker = PickerModel(clock: clock)
        self.picker = picker
        let rowFontCache = RowFontCache(
            renderer: services.renderer,
            canLoad: { [weak picker] in
                picker?.isOpen == true
            })
        self.rowFontCache = rowFontCache
        rowFontCache.onFailedFace = { [weak picker] in picker?.recordPreviewFailure($0) }
        rowFontCache.onFailuresCleared = { [weak picker] in picker?.clearPreviewFailures() }
        picker.scanStarted = { [weak rowFontCache] in rowFontCache?.invalidateCatalog() }
        let empty = Recipe()
        let initialAnalysis = empty.analyze()
        recipeStorage = empty
        analysisStorage = initialAnalysis
        structuralRecipe = empty
        structuralAnalysis = initialAnalysis
        sampleStorage = empty.sampleText
        missingSampleCharacters = initialAnalysis.missingSampleCharacters
        singleMaterialPrompt = RecipeColumnState.prompt(
            for: empty, missingSampleCharacters: initialAnalysis.missingSampleCharacters)
        shapingProblemsByFaceKey = ShapingRule.problemsByFaceKey(recipe: empty, analysis: initialAnalysis)
        previewPointSize = settings.value.previewPointSize; colourByFont = settings.value.colourByFont
        inspectorPresented = settings.inspectorPresented; increaseContrast = services.system.increaseContrast
        interfaceLanguage = InterfaceLanguage(override: services.system.languageOverride)
        services.system.applyAppearance(settings.value.appearance)
        build.app = self
        previewController.onBuiltCoverageChanged = { [weak self] url, available in
            guard let self, !self.terminated, self.builtFont?.url == url else { return }
            self.updateBuiltPreviewAnnouncement(available: available)
            self.scheduleMissingGlyphAnnouncement()
        }
        let dropped = settings.loadIssues.compactMap { issue -> String? in
            if case .droppedFolder(let path, _) = issue { return path }
            AppLog.app.notice("A saved setting was reset: \(String(describing: issue), privacy: .public)")
            return nil
        }
        if !dropped.isEmpty { postBadFolders(dropped) }
    }
    @discardableResult public func edit(_ change: (inout Recipe) -> Void) -> Bool {
        guard !isBuilding else { return false }
        var changed = recipeStorage; change(&changed)
        guard changed != recipeStorage else { return false }
        recipe = changed; return true
    }
    @discardableResult func setSampleText(_ text: String, fromEditor: Bool = false) -> Bool {
        let old = recipeStorage
        guard recipeStorage.setSampleText(text) else { return false }
        recipeDidChange(from: old, knownStage: .sampleTextOnly, fromEditor: fromEditor)
        return true
    }
    func recipeDidChange(from old: Recipe, knownStage: RecipeAnalysisStage? = nil, fromEditor: Bool = false) {
        let stage = knownStage ?? recipeStorage.analysisStage(from: old)
        guard stage != .unchanged else { return }
        lastAnalysisStage = stage
        analysisRunCount += 1
        if stage == .full { fullPlanCount += 1 }
        let nextAnalysis = recipeStorage.analyze(reusing: analysisStorage, from: old)
        analysisStorage = nextAnalysis
        if stage != .sampleTextOnly {
            structuralRecipe = recipeStorage
            structuralAnalysis = nextAnalysis
        }
        if !sampleStorage.utf8.elementsEqual(recipeStorage.sampleText.utf8) {
            withMutation(keyPath: \.previewSampleText) {
                sampleStorage = recipeStorage.sampleText
                sampleTextRevision &+= 1
            }
            if !fromEditor {
                externalSampleTextRevision &+= 1
            }
        }
        if missingSampleCharacters != nextAnalysis.missingSampleCharacters {
            missingSampleCharacters = nextAnalysis.missingSampleCharacters
        }
        let nextPrompt = RecipeColumnState.prompt(
            for: recipeStorage, missingSampleCharacters: nextAnalysis.missingSampleCharacters)
        if singleMaterialPrompt != nextPrompt {
            singleMaterialPrompt = nextPrompt
        }
        let nextShaping = ShapingRule.problemsByFaceKey(recipe: recipeStorage, analysis: nextAnalysis)
        if shapingProblemsByFaceKey != nextShaping {
            shapingProblemsByFaceKey = nextShaping
        }
        if stage != .sampleTextOnly {
            updateBuiltPreviewAnnouncement()
            announceRecipeWarnings()
        }
        scheduleMissingGlyphAnnouncement()
        if launchPhase == .ready { scheduleAutosave() }
    }
    /// Speaks the recipe problem the action bar shows. Medium, not high: it runs on every edit of the names and the
    /// sample, and high-priority speech interrupts whatever VoiceOver is saying, such as its echo of the typing.
    private func announceRecipeWarnings() {
        let currentRecipe = structuralRecipe
        let currentAnalysis = structuralAnalysis
        if case .unavailable = engineStatus {
            // The action bar shows only the engine problem then (ActionBarState.make), and the engine-unavailable
            // notice has already said so: announce it once, not again on each edit.
            announcements.clear(.buildWarning)
        } else if let nameProblem = NameValidation.problem(
            family: currentRecipe.names.family, style: currentRecipe.names.style)
        {
            announcements.announce(nameProblem, priority: .medium, channel: .buildWarning)
        } else if let validity = currentAnalysis.validity, validity != .empty {
            announcements.announce(
                ModelText.problem(validity, in: currentRecipe), priority: .medium, channel: .buildWarning)
        } else if let warning = currentAnalysis.glyphWarning {
            announcements.announce(ModelText.glyphWarning(warning), priority: .medium, channel: .buildWarning)
        } else {
            announcements.clear(.buildWarning)
        }
    }
    /// Speaks the built-font badge when the preview enters built mode; leaving it re-arms the announcement.
    /// Mirrors `PreviewConfiguration.make`, but compares the analysis's cached spec so typing never recomputes it.
    private func updateBuiltPreviewAnnouncement(available: Bool? = nil) {
        guard let builtFont, trial == nil, builtFont.spec == structuralAnalysis.forgeSpec,
            available ?? (previewController.builtCoverage(for: builtFont.url, renderer: renderer) != nil)
        else {
            announcements.clear(.previewBuilt)
            return
        }
        announcements.announce(PreviewText.builtBadgeAccessibilityLabel, priority: .medium, channel: .previewBuilt)
    }
    /// `delay` overrides the note's usual 400 ms wait (`caretReadoutScheduled(after:)`).
    func scheduleMissingGlyphAnnouncement(delay: Duration? = nil) {
        guard !terminated else { return }
        guard !structuralRecipe.materials.isEmpty || trial != nil else {
            announcements.clear(.missingGlyphs)
            return
        }
        // Medium, like the recipe problems: typing schedules it. `missingNote()` is the memo MissingNoteStrip reads,
        // so the note is worked out once for the strip and the speech.
        announcements.announceDebounced(priority: .medium, channel: .missingGlyphs, delay: delay) { [weak self] in
            self?.missingNote()?.text
        }
    }
    /// How long after a caret readout's delay ends a held-back missing-characters note still waits, so the readout,
    /// which also waits for the main actor, is spoken first and drops the note.
    static let caretReadoutMargin: Duration = .milliseconds(200)
    /// A caret readout is on its way, `delay` from now (PreviewTextView: navigation only, never while typing). It
    /// answers the user's latest action, so a pending missing-characters note must not speak before it: the note's
    /// wait starts again, and lasts until `caretReadoutMargin` after the readout's delay if that is longer. The
    /// readout drops the note when it is spoken (`announceCaretAttribution`); a readout that a newer caret move
    /// supersedes, or that never speaks, leaves the note to speak when its wait ends.
    func caretReadoutScheduled(after delay: Duration) {
        guard announcements.pendingTasks[.missingGlyphs] != nil else { return }
        scheduleMissingGlyphAnnouncement(delay: max(announcements.debounceDelay, delay + Self.caretReadoutMargin))
    }
    /// Speaks a caret readout. A pending missing-characters note, held back while the readout waited
    /// (`caretReadoutScheduled(after:)`), would only talk over it, so the readout drops that note.
    func announceCaretAttribution(_ message: String) {
        dropPendingMissingNote()
        // PreviewTextView already skips the run it has just announced; moving away and back is new feedback.
        announcements.announce(message, priority: .medium, channel: .caretAttribution, deduplicate: false)
    }
    /// The next edit speaks a dropped note unless it was already heard. The channel's memory of the note it last
    /// spoke is kept only while that is still the note: one that went away (its pending speech would have said
    /// nothing and forgotten it) or changed is forgotten here, so it speaks when it comes back.
    private func dropPendingMissingNote() {
        guard announcements.pendingTasks[.missingGlyphs] != nil else { return }
        announcements.cancel(.missingGlyphs, keepingMemoryOf: missingNote()?.text)
    }
    /// A size field refused what was typed. PercentStepperField speaks each new error once, on commit.
    func announceSizeFieldError(_ message: String) {
        announcements.announce(message, priority: .high, channel: .sizeField, deduplicate: false)
    }
    func announceWeightSwaps(_ swaps: [WeightSwap]) {
        guard !swaps.isEmpty else { return }
        let notes = swaps.map(ModelText.weightSwap).joined(separator: " ")
        announcements.announce(
            ShellText.weightSwapAnnouncement(notes), priority: .medium, channel: .weightSwap, deduplicate: false)
    }
    func advancedModel(locale: Locale = .current) -> AdvancedModel {
        let currentRecipe = structuralRecipe
        let key = AdvancedModelCacheKey(
            materials: currentRecipe.materials, baseKey: currentRecipe.baseKey, pins: currentRecipe.pins,
            defaultWeight: currentRecipe.defaultWeight, defaultScale: currentRecipe.defaultScale,
            showAllScriptGroups: settings.showAllScriptGroups, isBuilding: isBuilding,
            lastReport: build.lastReport, lastErrorDetail: build.lastErrorDetail, locale: locale)
        if let cached = cachedAdvancedModel, cached.key == key {
            return cached.value
        }
        let value = AdvancedModel(
            recipe: currentRecipe, rules: structuralAnalysis.mix.rules, showAll: settings.showAllScriptGroups,
            isLocked: isBuilding, lastReport: build.lastReport, lastErrorDetail: build.lastErrorDetail, locale: locale)
        cachedAdvancedModel = (key, value)
        advancedModelBuildCount += 1
        return value
    }
    func missingNote(for configuration: PreviewConfiguration? = nil) -> MissingNote? {
        let configuration = configuration ?? previewConfiguration
        let sampleText = previewSampleText
        let key = MissingNoteCacheKey(
            mode: configuration.mode, sampleText: sampleText, interfaceLanguage: interfaceLanguage)
        if let cached = cachedMissingNote, cached.key == key {
            return cached.value
        }
        let value: MissingNote?
        switch configuration.mode {
        case .empty:
            value = nil
        case .mix(let mix) where mix == structuralAnalysis.mix:
            value = PreviewText.missingNote(for: missingSampleCharacters)
        case .mix, .trial, .built:
            value = PreviewText.missingNote(configuration, text: sampleText)
        }
        cachedMissingNote = (key, value)
        missingNoteEvalCount += 1
        return value
    }
    // State transitions live beside private setters; workflow code stays in focused extensions.
    func setLaunchPhase(_ phase: LaunchPhase) { launchPhase = phase }
    func setEngineStatus(_ status: EngineStatus) {
        // Going unavailable is spoken by the engine-unavailable notice that follows (Launch); this only quiets or
        // re-arms the recipe problems.
        engineStatus = status
        announceRecipeWarnings()
    }
    func setFolderIssues(_ issues: [String: String]) { folderIssues = issues }
    public func displayOptionsChanged() { increaseContrast = services.system.increaseContrast }
    public var commandState: CommandState {
        commandStateEvaluationCount += 1
        return CommandState(
            recipe: structuralRecipe, isBuilding: isBuilding, catalogIsEmpty: catalogFaces.isEmpty,
            isScanning: catalogStatus.isScanning, engineStatus: engineStatus, previewPointSize: previewPointSize,
            colourByFont: colourByFont, inspectorPresented: inspectorPresented, helpAvailable: services.helpURL != nil,
            donateAvailable: services.donateURL != nil, build: build.commands)
    }
}
