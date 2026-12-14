import FPCore
import Foundation
import Observation
import os

@MainActor @Observable final class PickerModel {
    struct Context: Equatable {
        var request: PickRequest
        var main: FaceRecord?
        var recipeKeys: Set<FaceKey>
        var suggestions: [FaceRecord]
        var preferredFamilies: [String: String]
    }
    let locale: Locale
    private let candidateDelay: Duration
    private let refreshInterval: Duration
    private let queryDelay: Duration
    /// Times the query debounce, candidate debounce, and scan refresh throttle. Tests pass a manual clock so they can
    /// check "not yet" and "never" without racing wall-clock sleeps on a busy runner.
    private let clock: any Clock<Duration>
    private(set) var isOpen = false
    private(set) var context = Context(
        request: .init(languageID: "any"), main: nil, recipeKeys: [], suggestions: [], preferredFamilies: [:])
    var languageID = "any" {
        didSet {
            if languageID != oldValue {
                cancelQueryDebounce()
                appliedQuery = query
                prepared = nil
                rebuild()
                notifyFilterStatus()
            }
        }
    }
    var query = "" {
        didSet {
            guard !deferringQuery else { return }
            cancelQueryDebounce()
            if appliedQuery != query {
                appliedQuery = query
                rebuild()
                notifyFilterStatus()
            } else if oldValue != query {
                scheduleCandidate()
                notifyFilterStatus()
            }
        }
    }
    var showsUnshapable = false {
        didSet {
            if showsUnshapable != oldValue {
                cancelQueryDebounce()
                appliedQuery = query
                rebuild()
                notifyFilterStatus()
            }
        }
    }
    private(set) var rows: [PickerRow] = []
    private(set) var rowsVersion: UInt64 = 0
    private(set) var currentRowID: PickerRow.ID?
    var chosenStyle: FaceRecord? { didSet { if chosenStyle != oldValue { scheduleCandidate() } } }
    private(set) var status = CatalogStatus()
    private(set) var unshapableCount = 0
    private var listedFamilyCount = 0
    private var catalog: [FaceRecord] = []
    private var index = PickerRows.Index([])
    @ObservationIgnored private var prepared: PickerRows.Prepared?
    private var wish: PickerRow.ID?
    private var opening = false
    private var appliedQuery = ""
    @ObservationIgnored private var deferringQuery = false
    @ObservationIgnored private var queryTask: Task<Void, Never>?
    @ObservationIgnored private var candidateTask: Task<Void, Never>?
    @ObservationIgnored private var refreshTask: Task<Void, Never>?
    @ObservationIgnored var indexBuildCount = 0
    @ObservationIgnored var prepareCount = 0
    @ObservationIgnored var rowBuildCount = 0
    @ObservationIgnored var restoreFocus: () -> Void = {}
    @ObservationIgnored private var openInterval: OSSignpostIntervalState?
    private let signposter = OSSignposter(subsystem: "io.github.kciceblue.fontplayground", category: "Picker")
    @ObservationIgnored var onCandidate: (FaceRecord?) -> Void = { _ in }
    @ObservationIgnored var onUse: (FaceRecord) -> Void = { _ in }
    @ObservationIgnored var onCancel: () -> Void = {}
    @ObservationIgnored var focusSearch: (_ selectAll: Bool) -> Void = { _ in }
    @ObservationIgnored var visibleRowCount: () -> Int = { 10 }
    @ObservationIgnored var insertSearchText: (String) -> Void = { _ in }
    @ObservationIgnored var scanStarted: () -> Void = {}
    @ObservationIgnored var onQueryPending: () -> Void = {}
    @ObservationIgnored var onFilterStatusChanged: () -> Void = {}
    @ObservationIgnored var onScanStatusChanged: (String, AnnouncementPriority) -> Void = { _, _ in }
    @ObservationIgnored var onClosed: () -> Void = {}

    init(
        locale: Locale = .current, candidateDelay: Duration = .milliseconds(120),
        refreshInterval: Duration = .milliseconds(300), queryDelay: Duration = .milliseconds(60),
        clock: any Clock<Duration> = ContinuousClock()
    ) {
        self.locale = locale
        self.candidateDelay = candidateDelay
        self.refreshInterval = refreshInterval
        self.queryDelay = queryDelay
        self.clock = clock
    }
    var language: Language { Languages.language(rawID: languageID) ?? Languages.language(.any) }
    var currentRow: FamilyRow? { rows.first { $0.id == currentRowID }?.familyRow }
    var currentFace: FaceRecord? {
        guard let row = currentRow, row.unavailableReason == nil else { return nil }
        let face = chosenStyle ?? row.face
        // The catalog updates immediately, but the rows can lag by one throttle interval.
        // Don't preview or commit a record the scan has already replaced or removed.
        guard index.families[row.family]?.contains(face) == true else { return nil }
        return face
    }
    var title: String {
        let replaced = context.request.replaceKey.flatMap { key in catalog.first { $0.key == key }?.family }
        return PickerText.title(language: language, main: context.main, replaced: replaced)
    }
    var searchPlaceholder: String { PickerText.placeholder(listedFamilyCount, locale: locale) }
    var statusText: String {
        PickerText.status(
            scanning: status.isScanning, done: status.done, total: status.total, empty: rows.isEmpty,
            query: appliedQuery.trimmingCharacters(in: .whitespacesAndNewlines), language: language,
            count: index.visibleFaceCount,
            unreadable: status.unreadable.count, locale: locale)
    }
    /// What VoiceOver hears once a filter change settles: the no-match wording, or how many families the list
    /// now shows (not the catalog size that `statusText` reports). Nil while closed or scanning.
    var filterAnnouncement: String? {
        guard isOpen, !status.isScanning, query == appliedQuery else { return nil }
        let listed = rows.filter { $0.familyRow != nil && $0.id.section != .suggested }.count
        return PickerText.status(
            scanning: false, done: 0, total: 0, empty: rows.isEmpty,
            query: appliedQuery.trimmingCharacters(in: .whitespacesAndNewlines), language: language, count: listed,
            unreadable: 0, locale: locale)
    }
    private var failedPreviews: [FaceKey: String] = [:]
    func recordPreviewFailure(_ face: FaceRecord) {
        guard failedPreviews[face.key] == nil,
            let current = catalog.first(where: { $0.key == face.key && RowFontCache.sameRenderingIdentity($0, face) })
        else { return }
        failedPreviews[face.key] = PickerText.previewFailure(family: current.family, path: current.key.description)
    }
    func clearPreviewFailures() {
        if !failedPreviews.isEmpty { failedPreviews.removeAll() }
    }
    var statusHelp: String {
        let catalogHelp = PickerText.statusHelp(
            unreadable: status.unreadable, hidden: status.hiddenCount, duplicates: status.duplicateCount, locale: locale
        )
        guard !failedPreviews.isEmpty else { return catalogHelp }
        let previewHelp = failedPreviews.keys.sorted().compactMap { failedPreviews[$0] }
        return ([catalogHelp] + previewHelp).filter { !$0.isEmpty }.joined(separator: "\n")
    }
    var useTitle: String { PickerText.use(currentFace?.family) }
    var isUseEnabled: Bool { isOpen && query == appliedQuery && currentFace != nil }
    var unshapableTitle: String {
        PickerText.unshapable(language: language, count: unshapableCount, locale: locale, checkbox: true)
    }

    func open(_ context: Context, catalog: [FaceRecord], status: CatalogStatus) {
        cancel()
        openInterval = signposter.beginInterval("PickerOpen")
        let facesChanged = self.catalog != catalog
        if facesChanged {
            self.catalog = catalog; index = .init(catalog); indexBuildCount += 1
        }
        if facesChanged || self.context != context { prepared = nil }
        self.context = context; self.status = status
        languageID = context.request.languageID
        query = ""
        appliedQuery = ""
        showsUnshapable = false
        chosenStyle = nil
        wish = context.request.replaceKey.flatMap { key in catalog.first { $0.key == key } }.map {
            .init(section: .all, text: $0.family, faceKey: nil)
        }
        isOpen = true; opening = true; rebuild(); opening = false
        if status.isScanning { onScanStatusChanged(PickerText.scanStart, .low) }
    }
    /// A status-only update (FontPickerView's `.onChange(of: catalogStatus)`, or `AppModel.receiveSnapshot` when
    /// the faces are unchanged): the index is kept. A scan's start and end are announced here as well as in
    /// `catalogChanged`, so a scan that ends without changing the faces is still heard.
    func statusChanged(_ status: CatalogStatus) {
        guard self.status != status else { return }
        let finished = applyStatus(status)
        guard isOpen, finished else { return }
        finishScan()
    }
    private func finishScan() {
        refreshTask?.cancel()
        refreshTask = nil
        cancelQueryDebounce()
        appliedQuery = query
        rebuild()
        onScanStatusChanged(statusText, .medium)
    }
    func catalogChanged(_ catalog: [FaceRecord], status: CatalogStatus) {
        let facesChanged = self.catalog != catalog
        guard facesChanged || self.status != status else { return }
        if facesChanged {
            self.catalog = catalog; index = .init(catalog); indexBuildCount += 1; prepared = nil
        }
        let finished = applyStatus(status)
        guard isOpen else { return }
        if finished {
            finishScan()
            return
        }
        if !status.isScanning {
            refreshTask?.cancel(); refreshTask = nil; rebuild()
            return
        }
        guard facesChanged, refreshTask == nil else { return }
        refreshTask = Task { [weak self, refreshInterval, clock] in
            do { try await clock.sleep(for: refreshInterval) } catch { return }
            guard !Task.isCancelled, let self, self.isOpen else { return }
            self.refreshTask = nil; self.rebuild()
        }
    }
    /// Stores `status`; on a scan start, fires `scanStarted` and, while open, announces it. Returns whether a scan
    /// just finished, so the caller can announce the result after rebuilding the rows.
    private func applyStatus(_ status: CatalogStatus) -> Bool {
        let started = !self.status.isScanning && status.isScanning
        let finished = self.status.isScanning && !status.isScanning
        self.status = status
        if started {
            scanStarted()
            if isOpen { onScanStatusChanged(PickerText.scanStart, .low) }
        }
        return finished
    }
    private func notifyFilterStatus() {
        guard isOpen, !status.isScanning else { return }
        onFilterStatusChanged()
    }
    func setTypedQuery(_ text: String) {
        guard isOpen else {
            query = text
            return
        }
        guard query != text else { return }
        deferringQuery = true
        query = text
        deferringQuery = false
        cancelQueryDebounce()
        candidateTask?.cancel()
        candidateTask = nil
        onQueryPending()
        guard appliedQuery != text else {
            scheduleCandidate()
            notifyFilterStatus()
            return
        }
        queryTask = Task { [weak self, queryDelay, clock] in
            do { try await clock.sleep(for: queryDelay) } catch { return }
            guard !Task.isCancelled, let self, self.isOpen else { return }
            self.flushPendingQuery()
        }
    }
    func flushPendingQuery() {
        cancelQueryDebounce()
        guard isOpen, appliedQuery != query else { return }
        appliedQuery = query
        rebuild()
        notifyFilterStatus()
    }
    private func cancelQueryDebounce() {
        queryTask?.cancel()
        queryTask = nil
    }
    private func rebuild() {
        guard isOpen else { return }
        rowBuildCount += 1
        let interval = signposter.beginInterval("PickerRows")
        defer { signposter.endInterval("PickerRows", interval) }
        let prepared: PickerRows.Prepared
        if let cached = self.prepared {
            prepared = cached
        } else {
            prepareCount += 1
            prepared = PickerRows.prepare(index: index, language: language, context: context)
            self.prepared = prepared
        }
        let result = prepared.filter(query: appliedQuery, showsUnshapable: showsUnshapable, locale: locale)
        // Compare once per rebuild. A scan finishing with identical rows must not scroll back to selection.
        if rows != result.rows {
            rows = result.rows; rowsVersion &+= 1
        }
        listedFamilyCount = result.listedFamilyCount; unshapableCount = result.unshapableCount
        let selectable = rows.filter(\.isSelectable)
        var selected = selectable.first { $0.id == wish }
        if selected == nil, let wish {
            selected =
                selectable.first { $0.id.text == wish.text && $0.id.section == .all }
                ?? selectable.first { $0.id.text == wish.text }
        }
        if selected == nil, opening, wish == nil, !selectable.contains(where: { $0.id.section == .suggested }),
            let preferred = context.preferredFamilies[languageID]
        {
            selected = selectable.first { $0.id.text == preferred }
        }
        selected = selected ?? selectable.first
        if let chosenStyle {
            // Family rows keep their ID across rescans, even when their available styles change.
            self.chosenStyle =
                currentRowID == selected?.id
                ? selected?.familyRow?.styles.first { $0.key == chosenStyle.key }
                : nil
        }
        currentRowID = selected?.id
        // Keep a specific absent wish during a scan, but keep the first live selection when there was no wish.
        if !status.isScanning || wish == nil { wish = currentRowID }
        scheduleCandidate()
    }
    func select(_ id: PickerRow.ID) {
        guard isOpen, rows.contains(where: { $0.id == id && $0.isSelectable }) else { return }
        if currentRowID != id { chosenStyle = nil }
        currentRowID = id; wish = id; scheduleCandidate()
    }
    func move(by delta: Int) {
        flushPendingQuery()
        let selectable = rows.filter(\.isSelectable)
        guard !selectable.isEmpty else { return }
        let current = selectable.firstIndex { $0.id == currentRowID } ?? 0
        select(selectable[min(max(0, current + delta), selectable.count - 1)].id)
    }
    func moveToStart() {
        flushPendingQuery()
        if let row = rows.first(where: \.isSelectable) { select(row.id) }
    }
    func moveToEnd() {
        flushPendingQuery()
        if let row = rows.last(where: \.isSelectable) { select(row.id) }
    }
    func page(by direction: Int, visibleRows: Int) { move(by: direction * max(1, visibleRows)) }
    func use() -> FaceRecord? {
        flushPendingQuery()
        guard isOpen, let face = currentFace else { return nil }
        cancel(); return face
    }
    func firstTableDraw() {
        if let openInterval { signposter.endInterval("PickerOpen", openInterval); self.openInterval = nil }
    }
    func cancel() {
        firstTableDraw()
        isOpen = false
        cancelQueryDebounce()
        candidateTask?.cancel(); candidateTask = nil
        refreshTask?.cancel(); refreshTask = nil
        onClosed()
    }
    func choose() { if let face = use() { onUse(face) } }
    func requestCancel() { cancel(); onCancel() }
    private func scheduleCandidate() {
        candidateTask?.cancel(); candidateTask = nil
        guard isOpen, query == appliedQuery else { return }
        candidateTask = Task { [weak self, candidateDelay, clock] in
            do { try await clock.sleep(for: candidateDelay) } catch { return }
            guard !Task.isCancelled, let self, self.isOpen else { return }
            self.onCandidate(self.currentFace)
        }
    }
}
