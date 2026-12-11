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
@MainActor @Observable public final class AppModel {
    public let services: AppServices
    public let settings: SettingsStore
    public let build: BuildController
    public let renderer: any FontRendering
    public let announcements: AccessibilityAnnouncementCoordinator
    @ObservationIgnored let previewController = PreviewController()
    public var recipe: Recipe { didSet { recipeDidChange(from: oldValue) } }
    public private(set) var analysis: RecipeAnalysis
    public var forgeSpec: ForgeSpec { analysis.forgeSpec }
    @ObservationIgnored var commandStateEvaluationCount = 0
    public internal(set) var catalogFaces: [FaceRecord] = [] {
        didSet {
            if oldValue != catalogFaces {
                faceCatalog = FaceCatalog(catalogFaces)
                faceCatalogBuildCount += 1
            }
        }
    }
    public private(set) var faceCatalog = FaceCatalog([])
    public internal(set) var catalogStatus = CatalogStatus()
    public var isBuilding = false {
        didSet {
            if isBuilding {
                // Every build progress tick sets this again; close the picker and its speech only on entry.
                if !oldValue {
                    picker.cancel()
                    announcements.cancel(.pickerFilter); announcements.cancel(.trialBanner)
                    announcements.cancel(.pickerScan)
                }
                pickRequest = nil; trial = nil
            } else {
                runDeferredReconcile()
            }
        }
    }
    public var pickRequest: PickRequest?
    let picker: PickerModel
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
    @ObservationIgnored var restorationWarnings: [String] = []
    @ObservationIgnored var pendingDocument: RecipeDocument?
    @ObservationIgnored var pendingLegacy: Data?
    @ObservationIgnored var legacySettingsImported = false
    @ObservationIgnored var handledGeneration = -1
    @ObservationIgnored var deferredSnapshot: CatalogSnapshot?
    @ObservationIgnored var terminated = false
    @ObservationIgnored var faceCatalogBuildCount = 0
    @ObservationIgnored var analysisRunCount = 0
    @ObservationIgnored var fullPlanCount = 0
    @ObservationIgnored var lastAnalysisStage: RecipeAnalysisStage?
    @ObservationIgnored var advancedModelBuildCount = 0
    @ObservationIgnored private var cachedAdvancedModel: (key: AdvancedModelCacheKey, value: AdvancedModel)?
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
        picker = PickerModel(clock: clock)
        let empty = Recipe(); recipe = empty; analysis = empty.analyze()
        previewPointSize = settings.value.previewPointSize; colourByFont = settings.value.colourByFont
        inspectorPresented = settings.inspectorPresented; increaseContrast = services.system.increaseContrast
        interfaceLanguage = InterfaceLanguage(override: services.system.languageOverride)
        services.system.applyAppearance(settings.value.appearance)
        build.app = self
        let dropped = settings.loadIssues.compactMap { issue -> String? in
            if case .droppedFolder(let path, _) = issue { return path }
            AppLog.app.notice("A saved setting was reset: \(String(describing: issue), privacy: .public)")
            return nil
        }
        if !dropped.isEmpty { postBadFolders(dropped) }
    }
    @discardableResult public func edit(_ change: (inout Recipe) -> Void) -> Bool {
        guard !isBuilding else { return false }
        var changed = recipe; change(&changed)
        guard changed != recipe else { return false }
        recipe = changed; return true
    }
    func recipeDidChange(from old: Recipe) {
        guard old != recipe else { return }
        let stage = recipe.analysisStage(from: old)
        lastAnalysisStage = stage
        analysisRunCount += 1
        if stage == .full { fullPlanCount += 1 }
        analysis = recipe.analyze(reusing: analysis, from: old)
        updateBuiltPreviewAnnouncement()
        announceRecipeWarnings()
        scheduleMissingGlyphAnnouncement()
        if launchPhase == .ready { scheduleAutosave() }
    }
    private func announceRecipeWarnings() {
        if let nameProblem = NameValidation.problem(family: recipe.names.family, style: recipe.names.style) {
            announcements.announce(nameProblem, priority: .high, channel: .buildWarning)
        } else if let validity = analysis.validity, validity != .empty {
            announcements.announce(ModelText.problem(validity, in: recipe), priority: .high, channel: .buildWarning)
        } else if let warning = analysis.glyphWarning {
            announcements.announce(ModelText.glyphWarning(warning), priority: .high, channel: .buildWarning)
        } else if case .unavailable = engineStatus {
            announcements.announce(BuildText.engineMissing, priority: .high, channel: .buildWarning)
        } else {
            announcements.clear(.buildWarning)
        }
    }
    /// Speaks the built-font badge when the preview enters built mode; leaving it re-arms the announcement.
    /// Mirrors `PreviewConfiguration.make`, but compares the analysis's cached spec so typing never recomputes it.
    private func updateBuiltPreviewAnnouncement() {
        guard let builtFont, trial == nil, builtFont.spec == analysis.forgeSpec,
            previewController.builtCoverage(for: builtFont.url, renderer: renderer) != nil
        else {
            announcements.clear(.previewBuilt)
            return
        }
        announcements.announce(PreviewText.builtBadgeAccessibilityLabel, priority: .medium, channel: .previewBuilt)
    }
    func scheduleMissingGlyphAnnouncement() {
        guard !terminated else { return }
        guard !recipe.materials.isEmpty || trial != nil else {
            announcements.clear(.missingGlyphs)
            return
        }
        announcements.announceDebounced(priority: .high, channel: .missingGlyphs) { [weak self] in
            guard let self else { return nil }
            return PreviewText.missingNote(self.previewConfiguration, text: self.recipe.sampleText)?.text
        }
    }
    func announceWeightSwaps(_ swaps: [WeightSwap]) {
        guard !swaps.isEmpty else { return }
        let notes = swaps.map(ModelText.weightSwap).joined(separator: " ")
        announcements.announce(
            ShellText.weightSwapAnnouncement(notes), priority: .medium, channel: .weightSwap, deduplicate: false)
    }
    func advancedModel(locale: Locale = .current) -> AdvancedModel {
        let key = AdvancedModelCacheKey(
            materials: recipe.materials, baseKey: recipe.baseKey, pins: recipe.pins,
            defaultWeight: recipe.defaultWeight, defaultScale: recipe.defaultScale,
            showAllScriptGroups: settings.showAllScriptGroups, isBuilding: isBuilding,
            lastReport: build.lastReport, lastErrorDetail: build.lastErrorDetail, locale: locale)
        if let cached = cachedAdvancedModel, cached.key == key {
            return cached.value
        }
        let value = AdvancedModel(
            recipe: recipe, rules: analysis.mix.rules, showAll: settings.showAllScriptGroups, isLocked: isBuilding,
            lastReport: build.lastReport, lastErrorDetail: build.lastErrorDetail, locale: locale)
        cachedAdvancedModel = (key, value)
        advancedModelBuildCount += 1
        return value
    }
    // State transitions live beside private setters; workflow code stays in focused extensions.
    func setLaunchPhase(_ phase: LaunchPhase) { launchPhase = phase }
    func setEngineStatus(_ status: EngineStatus) {
        engineStatus = status
        if case .unavailable = status {
            announcements.announce(BuildText.engineMissing, priority: .high, channel: .buildWarning)
        } else {
            announceRecipeWarnings()
        }
    }
    func setFolderIssues(_ issues: [String: String]) { folderIssues = issues }
    public func displayOptionsChanged() { increaseContrast = services.system.increaseContrast }
    public var commandState: CommandState {
        commandStateEvaluationCount += 1
        return CommandState(
            recipe: recipe, isBuilding: isBuilding, catalogIsEmpty: catalogFaces.isEmpty,
            isScanning: catalogStatus.isScanning, engineStatus: engineStatus, previewPointSize: previewPointSize,
            colourByFont: colourByFont, inspectorPresented: inspectorPresented, helpAvailable: services.helpURL != nil,
            donateAvailable: services.donateURL != nil, build: build.commands)
    }
}
