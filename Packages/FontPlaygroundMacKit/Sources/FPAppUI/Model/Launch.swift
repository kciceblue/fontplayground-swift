import FPCore
import FPEngineClient
import FPMacServices
import Foundation

extension AppModel {
    public func start() async {
        guard launchPhase == .starting, !terminated else { return }
        let paths = services.paths
        for url in [paths.helperTemp, paths.builds] {
            do { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) } catch {
                AppLog.app.error("Couldn't create cache folder: \(error.localizedDescription, privacy: .public)")
            }
        }
        let now = services.now()
        _ = services.sweepHelperLeftovers(paths.helperTemp, [paths.builds], now)
        CacheSweeper.sweepBuilds(paths.builds, olderThan: 600, now: now)
        readRestore()
        setLaunchPhase(.loadingFonts)
        helloTask = Task { [weak self] in
            guard let self, !terminated, !Task.isCancelled else { return }
            do {
                let hello = try await services.engine.hello(); guard !Task.isCancelled, !terminated else { return };
                setEngineStatus(.available(hello))
            } catch {
                guard !Task.isCancelled, !terminated else { return }; let reason = EngineErrorText.reason(error);
                setEngineStatus(.unavailable(reason)); postLaunchEngineUnavailable(reason)
            }
        }
        observationTask = Task { [weak self] in
            guard let self else { return }
            for await snapshot in await services.catalog.snapshots() {
                guard !Task.isCancelled else { break }
                receiveSnapshot(snapshot)
            }
        }
        launchTask = Task { [weak self] in
            guard let self, !terminated, !Task.isCancelled else { return }
            await services.catalog.setExtraFolders(settings.value.extraFolders.map { URL(fileURLWithPath: $0) })
            guard !Task.isCancelled, !terminated else { return }
            let snapshot: CatalogSnapshot
            var failed = false
            do { snapshot = try await services.catalog.refresh(.incremental) } catch {
                guard !Task.isCancelled, !terminated else { return }; failed = true;
                postLaunchEngineUnavailable(EngineErrorText.reason(error));
                snapshot = await services.catalog.currentSnapshot()
            }
            guard !Task.isCancelled, !terminated else { return }
            firstRefreshFinished(snapshot, refreshFailed: failed)
            await services.catalog.startObservingSystemChanges()
        }
        systemTask = Task { [weak self] in
            guard let self else { return }
            for await event in services.system.events {
                guard !Task.isCancelled else { break }
                switch event {
                case .didBecomeActive: appDidBecomeActive();
                case .displayOptionsChanged: displayOptionsChanged()
                }
            }
        }
    }
    /// The engine check and the first catalog refresh can both find the engine unavailable at launch, in either
    /// order and each with its own reason. The first report shows and speaks the banner; the second only replaces
    /// its text (AC-501-32), so VoiceOver hears the news once. Every later report (Rescan, a folder change, an
    /// install's font-list refresh) goes through `postNotice` and speaks a new text, as does a launch report whose
    /// banner was dismissed.
    private func postLaunchEngineUnavailable(_ reason: String) {
        let notice = AppNotice(kind: .engineUnavailable, text: ShellText.engineUnavailable(reason: reason))
        if launchEngineUnavailableReported, let index = notices.firstIndex(where: { $0.kind == .engineUnavailable }) {
            notices[index] = notice
        } else {
            postNotice(notice)
        }
        launchEngineUnavailableReported = true
    }
    private func readRestore() {
        let path = services.paths.lastRecipe
        if FileManager.default.fileExists(atPath: path.path) {
            if settings.legacyRecipePending { settings.legacyRecipePending = false }
            do { pendingDocument = try RecipeDocument.decode(Data(contentsOf: path)) } catch {
                let formatter = DateFormatter(); formatter.locale = Locale(identifier: "en_US_POSIX");
                formatter.dateFormat = "yyyyMMdd-HHmmss"
                let stem = "last-damaged-" + formatter.string(from: services.now())
                var preserved = path.deletingLastPathComponent().appending(path: stem + ".fontrecipe"), suffix = 2
                while FileManager.default.fileExists(atPath: preserved.path) {
                    preserved = path.deletingLastPathComponent().appending(path: "\(stem)-\(suffix).fontrecipe");
                    suffix += 1
                }
                do { try FileManager.default.moveItem(at: path, to: preserved) } catch {
                    AppLog.app.error(
                        "Couldn't preserve damaged recipe: \(error.localizedDescription, privacy: .public)");
                    preserved = path
                }
                postNotice(
                    AppNotice(
                        kind: .damagedRecipe, text: ShellText.damaged(name: preserved.lastPathComponent),
                        revealURL: preserved))
            }
            return
        }
        let recipeURL = services.paths.legacyFolder.appending(path: LegacyImport.recipeFileName)
        if settings.legacyRecipePending {
            // The preceding launch stopped before its first catalog was ready.
            // Retry just the pending recipe, leaving the user's preferences alone.
            readLegacyRecipe(at: recipeURL)
            return
        }
        guard !settings.value.legacyImportDone,
            services.fileProbe.kind(of: services.paths.legacyFolder.path) == .directory
        else { return }
        let settingsURL = services.paths.legacyFolder.appending(path: LegacyImport.settingsFileName)
        if FileManager.default.fileExists(atPath: settingsURL.path) {
            if let data = try? Data(contentsOf: settingsURL) {
                let imported = LegacyImport.settings(from: data, probe: services.fileProbe)
                if imported.report.readable {
                    settings.update { $0 = imported.settings }
                    previewPointSize = settings.value.previewPointSize; colourByFont = settings.value.colourByFont
                    services.system.applyAppearance(settings.value.appearance)
                    legacySettingsImported = true
                    if !imported.report.ignoredKeys.isEmpty {
                        recordRestorationWarnings([ShellText.ignoredSettings(imported.report.ignoredKeys.count)])
                    }
                    if !imported.report.droppedFolders.isEmpty {
                        postBadFolders(imported.report.droppedFolders.map(\.path))
                    }
                } else {
                    postNotice(AppNotice(kind: .importFailed, text: ShellText.importFailed))
                }
            } else {
                postNotice(AppNotice(kind: .importFailed, text: ShellText.importFailed))
            }
        }
        if FileManager.default.fileExists(atPath: recipeURL.path) {
            readLegacyRecipe(at: recipeURL)
        }
        settings.update { $0.legacyImportDone = true }
    }
    private func readLegacyRecipe(at url: URL) {
        do {
            pendingLegacy = (try Data(contentsOf: url), settings.legacyRecipePending)
            settings.legacyRecipePending = true
        } catch {
            settings.legacyRecipePending = false
            postNotice(AppNotice(kind: .importFailed, text: ShellText.importFailed))
        }
    }
    func firstRefreshFinished(_ snapshot: CatalogSnapshot, refreshFailed: Bool) {
        receiveSnapshot(snapshot)
        handledGeneration = snapshot.generation
        let catalog = faceCatalog
        var report: LoadReport?
        if let document = pendingDocument {
            let restored = document.makeRecipe(catalog: catalog); recipe = restored.recipe; report = restored.report
        } else if let pending = pendingLegacy {
            let imported = LegacyImport.recipe(fromForgeLast: pending.data, catalog: catalog, probe: services.fileProbe)
            if imported.report.readable {
                recipe = imported.recipe; report = imported.report.load
                if let path = imported.report.ignoredOutputPath {
                    recordRestorationWarnings([ShellText.ignoredOutputPath(path)])
                }
                if let directory = imported.report.lastSaveDirectory,
                    !pending.resuming || settings.value.lastSaveDirectory == nil
                {
                    settings.update { $0.lastSaveDirectory = directory }
                }
                postNotice(AppNotice(kind: .imported, text: ShellText.imported))
            } else {
                settings.legacyRecipePending = false
                postNotice(AppNotice(kind: .importFailed, text: ShellText.importFailed))
            }
        } else if legacySettingsImported {
            postNotice(AppNotice(kind: .imported, text: ShellText.imported))
        }
        if let report {
            var warnings: [String] = []
            let duplicates = report.outcomes.filter { if case .duplicate = $0 { true } else { false } }.count
            let malformed = report.outcomes.filter { $0 == .malformed }.count
            if duplicates > 0 { warnings.append(ShellText.duplicateEntries(duplicates)) }
            if malformed > 0 { warnings.append(ShellText.invalidEntries(malformed)) }
            if !report.ignoredRules.isEmpty { warnings.append(ShellText.ignoredRules(report.ignoredRules.count)) }
            if report.mainOutOfRange { warnings.append(ShellText.ignoredLineSpacingFont) }
            recordRestorationWarnings(warnings)
        }
        if let report, !report.unresolved.isEmpty, !refreshFailed { postUnresolved(report, catalog: catalog) }
        pendingDocument = nil; pendingLegacy = nil
        setLaunchPhase(.ready)
        scheduleAutosave()
        offerDonationOnce()
    }
    private func recordRestorationWarnings(_ warnings: [String]) {
        guard !warnings.isEmpty else { return }
        restorationWarnings += warnings
        postNotice(
            AppNotice(
                kind: .restorationIssues,
                text: ShellText.restorationIssues(restorationWarnings.joined(separator: ModelText.listSeparator))))
    }
    func receiveSnapshot(_ snapshot: CatalogSnapshot) {
        let facesApplied = snapshot.facesRevision == 0 || snapshot.facesRevision != appliedFacesRevision
        if facesApplied {
            applyingSnapshotFaces = true
            catalogFaces = snapshot.faces
            applyingSnapshotFaces = false
            appliedFacesRevision = snapshot.facesRevision
            renderer.invalidateAll()
        }
        var status = CatalogStatus()
        if case .refreshing(let progress) = snapshot.activity {
            status.isScanning = true; status.done = progress.filesDone; status.total = progress.filesTotal
        }
        status.faceCount = snapshot.counts.faces; status.hiddenCount = snapshot.counts.hiddenFaces;
        status.duplicateCount = snapshot.counts.duplicateFaces
        var folders: [String: String] = [:]
        for issue in snapshot.issues {
            switch issue {
            case .unreadable(let path, _, let message): status.unreadable.append(.init(path: path, message: message))
            case .noAccess(let folder), .folderMissing(let folder), .folderUnreadable(let folder, _):
                folders[folder] = ModelText.catalogIssue(issue)
            default: break
            }
        }
        catalogStatus = status; setFolderIssues(folders)
        // Forwarded here as well as from FontPickerView's onChange, so the picker's scan announcements don't depend
        // on the view and see a scan's last faces before its end. The same split as the view: a snapshot whose faces
        // were not reassigned takes the status-only path, so a progress tick never rebuilds the picker's index.
        if picker.isOpen {
            if facesApplied {
                picker.catalogChanged(catalogFaces, status: catalogStatus)
            } else {
                picker.statusChanged(catalogStatus)
            }
        }
        guard launchPhase == .ready, snapshot.isComplete, snapshot.activity == .idle,
            snapshot.generation > handledGeneration
        else { return }
        if isBuilding { deferredSnapshot = snapshot; return }
        reconcile(snapshot)
    }
    func runDeferredReconcile() { if let snapshot = deferredSnapshot { deferredSnapshot = nil; reconcile(snapshot) } }
    private func reconcile(_ snapshot: CatalogSnapshot) {
        guard snapshot.generation > handledGeneration else { return }
        handledGeneration = snapshot.generation
        let sameFaces =
            (snapshot.facesRevision > 0 && snapshot.facesRevision == appliedFacesRevision)
            || snapshot.faces == catalogFaces
        let catalog = sameFaces ? faceCatalog : FaceCatalog(snapshot.faces)
        let report = recipe.reconcile(with: catalog)
        guard !report.nowMissing.isEmpty || !report.recovered.isEmpty else { return }
        // The notice names every font the recipe misses now, not only this refresh's change: one missing since an
        // earlier refresh stays listed, and one that came back drops out.
        let missing = recipe.materials.filter { !$0.isAvailable }.map(\.face.displayName)
        if missing.isEmpty {
            notices.removeAll { $0.kind == .fontsUnavailable }
        } else if !report.nowMissing.isEmpty || notices.contains(where: { $0.kind == .fontsUnavailable }) {
            postUnavailable(missing)
        }
    }
    func scheduleAutosave() {
        // AppKit can deliver edits after the quit decision while helpers drain.
        // Keep them pending until prepareForTermination performs the final flush.
        guard !finalFlushStarted, launchPhase == .ready else { return }
        autosavePending = true; autosaveTask?.cancel()
        autosaveTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(500)); self?.flushAutosave() } catch {}
        }
    }
    public func flushAutosave() {
        autosaveTask?.cancel(); autosaveTask = nil
        guard autosavePending, launchPhase == .ready else { return }
        autosavePending = false
        do {
            try services.writeFile(RecipeDocument(recipe: recipe).encoded(), services.paths.lastRecipe)
            if settings.legacyRecipePending { settings.legacyRecipePending = false }
        } catch {
            AppLog.app.error("Couldn't save recipe: \(error.localizedDescription, privacy: .public)")
            if !autosaveFailureReported {
                autosaveFailureReported = true;
                postNotice(
                    AppNotice(kind: .autosaveFailed, text: ShellText.autosaveFailed(reason: error.localizedDescription))
                )
            }
        }
    }
    func schedulePreferenceSave() {
        guard !finalFlushStarted else { return }
        preferencesPending = true; preferenceTask?.cancel()
        preferenceTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(300)); self?.flushPreferences() } catch {}
        }
    }
    public func flushPreferences() {
        preferenceTask?.cancel(); preferenceTask = nil
        guard preferencesPending else { return }; preferencesPending = false
        settings.update {
            $0.previewPointSize = previewPointSize; $0.colourByFont = colourByFont
        }
    }
    func beginTermination() {
        guard !terminated else { return }
        terminated = true
        build.beginTermination()
    }
    /// Stops a running scan and its helper, and system-change observation. Quitting awaits this before AppKit's
    /// reply (QuitCoordinator); the unstructured call in `prepareForTermination` is only a fallback.
    public func stopCatalog() async {
        // Quit has been confirmed. Fence folder-panel completions and rescan
        // commands before the first suspension, including while hello drains.
        beginTermination()
        if build.isBusy { await build.cancelAndWait() }
        // The launch probe owns a separate hello process. AppKit must not exit during its grace period.
        let probe = helloTask, launch = launchTask
        // Task.cancel invokes handlers synchronously. A launch handler can still be inside Process.run.
        await Task.detached(priority: .userInitiated) {
            launch?.cancel()
            probe?.cancel()
        }.value
        await services.catalog.cancelRefresh()
        await launch?.value
        await services.catalog.stopObservingSystemChanges()
        await probe?.value
        // The launch task may have reached startObservingSystemChanges just
        // before cancellation. Join any refresh admitted before observation stopped.
        let catalog = services.catalog
        await catalog.shutdown()
    }
    public func prepareForTermination() {
        beginTermination()
        finalFlushStarted = true
        observationTask?.cancel(); systemTask?.cancel()
        picker.cancel()
        flushAutosave(); flushPreferences(); build.discardResultFiles()
        // After result cleanup: clearing `builtFont` must not leave speech scheduled past teardown.
        previewController.textView?.cancelAttributionAnnouncement()
        announcements.cancelAll()
        Task { await stopCatalog() }
        if relaunchRequested { relaunchRequested = false; services.system.relaunchAfterExit() }
    }
}
