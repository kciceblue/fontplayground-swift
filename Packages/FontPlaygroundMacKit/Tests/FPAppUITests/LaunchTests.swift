import AppKit
import FPCore
import FPEngineClient
import FPMacServices
import Testing

@testable import FPAppUI

@MainActor struct LaunchTests {
    @Test func native7ShutdownWaitsForLaunchHello() async throws {
        let rig = try ShellRig()
        let model = AppModel(services: rig.services)
        defer { model.prepareForTermination() }
        var ready = false, drained = false
        model.helloTask = Task {
            await withTaskCancellationHandler {
                ready = true
                while !Task.isCancelled { await Task.yield() }
            } onCancel: {
                #expect(!Thread.isMainThread)
            }
            await Task.yield()
            drained = true
        }
        while !ready { await Task.yield() }
        await model.stopCatalog()
        #expect(drained)
    }
    @Test func native7ShutdownRejectsRescanAndLateFolderSelectionDuringHelloDrain() async throws {
        let rig = try ShellRig(), model = AppModel(services: rig.services)
        defer { model.prepareForTermination() }
        let folder = rig.temp.url.appending(path: "late")
        rig.probe.set(folder, .directory)
        var started = false
        var release: CheckedContinuation<Void, Never>?
        model.helloTask = Task {
            started = true
            while !Task.isCancelled { await Task.yield() }
            await withCheckedContinuation { release = $0 }
        }
        while !started { await Task.yield() }
        let stopping = Task { await model.stopCatalog() }
        while release == nil { await Task.yield() }
        model.rescanFonts()
        model.addFontFolders([folder])
        release?.resume()
        await stopping.value
        #expect(model.settings.value.extraFolders.isEmpty)
        #expect(await rig.catalog.folderCalls.isEmpty)
        #expect(await rig.catalog.refreshModes.isEmpty)
    }

    @Test func startReturnsBeforeScanFinishes() async throws {
        let rig = try ShellRig(), m = AppModel(services: rig.services); defer { m.prepareForTermination() }
        await m.start();
        await shellEventually { await rig.catalog.refreshModes.count == 1 && rig.engine.helloCalls == 1 }
        #expect(m.launchPhase == .loadingFonts)
        #expect(await rig.catalog.folderCalls == [[]])
        #expect(await rig.catalog.refreshModes == [.incremental])
        #expect(await rig.catalog.callOrder == ["folders", "refresh"])
        #expect(await rig.catalog.startObservingCalls == 0)
        #expect(rig.writer.count(m.services.paths.lastRecipe) == 0)
        await m.start(); #expect(rig.engine.helloCalls == 1)
    }
    @Test func sweepsOnlyOldBuildsAndHelperLeftovers() async throws {
        let rig = try ShellRig(); var s = rig.services; let now = Date(timeIntervalSince1970: 1_700_000_000);
        s.now = { now }
        let paths = s.paths, old = paths.builds.appending(path: "forged-old.ttf"),
            young = paths.builds.appending(path: "forged-young.ttf"), other = paths.builds.appending(path: "keep.ttf"),
            outside = rig.temp.url.appending(path: "forged-outside.ttf")
        for (url, age) in [(old, 660.0), (young, 300.0), (other, 660.0), (outside, 660.0)] {
            try rig.temp.write("font", to: url);
            try FileManager.default.setAttributes(
                [.modificationDate: now.addingTimeInterval(-age)], ofItemAtPath: url.path)
        }
        let m = AppModel(services: s); await m.start(); defer { m.prepareForTermination() }
        #expect(!FileManager.default.fileExists(atPath: old.path))
        #expect(
            [young, other, outside, paths.helperTemp, paths.builds].allSatisfy {
                FileManager.default.fileExists(atPath: $0.path)
            })
        #expect(
            rig.sweep.calls.count == 1 && rig.sweep.calls[0].0 == paths.helperTemp
                && rig.sweep.calls[0].1 == [paths.builds] && rig.sweep.calls[0].2 == now)
    }
    @Test func engineUnavailableIsNonfatal() async throws {
        let rig = try ShellRig(); rig.engine.helloResult = .failure(.helperNotFound(searched: []));
        let m = AppModel(services: rig.services); defer { m.prepareForTermination() }
        await m.start();
        await shellEventually { await rig.catalog.refreshModes.count == 1 && rig.engine.helloCalls == 1 }
        await rig.catalog.failRefresh(CatalogError.engineUnavailable("x"));
        await shellEventually { m.launchPhase == .ready }
        #expect(m.notices.contains { $0.kind == .engineUnavailable })
        #expect(m.engineStatus == .unavailable("its files are missing from the app"))
        #expect(!m.commandState.canRescan)
    }
    @Test func systemEventsUpdateContrastAndClearBadge() async throws {
        let rig = try ShellRig(), m = AppModel(services: rig.services); await m.start();
        defer { m.prepareForTermination() }
        rig.system.increaseContrast = true; rig.system.send(.displayOptionsChanged); rig.system.send(.didBecomeActive)
        await shellEventually { m.increaseContrast && !rig.system.badges.isEmpty }
        #expect(rig.system.badges.last! == nil)
    }
    @Test func catalogSnapshotMapsEveryPublicStatusField() throws {
        let rig = try ShellRig(), model = AppModel(services: rig.services), face = ShellFaces.make()
        var snapshot = ShellSnapshot.make(
            faces: [face], isComplete: false, scanning: true,
            issues: [
                .unreadable(path: "/bad.ttf", code: "unreadable", message: "broken"),
                .folderMissing(folder: "/missing"), .folderUnreadable(folder: "/folder", message: "denied"),
            ])
        snapshot.counts.hiddenFaces = 4; snapshot.counts.duplicateFaces = 3
        model.receiveSnapshot(snapshot)
        #expect(model.catalogFaces == [face])
        #expect(model.catalogStatus.isScanning && model.catalogStatus.done == 1 && model.catalogStatus.total == 2)
        #expect(
            model.catalogStatus.faceCount == 1 && model.catalogStatus.hiddenCount == 4
                && model.catalogStatus.duplicateCount == 3)
        #expect(model.catalogStatus.unreadable == [.init(path: "/bad.ttf", message: "broken")])
        #expect(model.folderIssues.count == 2)
        model.receiveSnapshot(ShellSnapshot.make(generation: 2))
        #expect(model.catalogStatus == CatalogStatus() && model.folderIssues.isEmpty)
    }
    @Test func byteDistinctSpellingRebuildsFaceCatalogAndRecipe() async throws {
        let rig = try ShellRig(), model = AppModel(services: rig.services)
        defer { model.prepareForTermination() }
        let first = ShellFaces.make("Example", path: "/tmp/Caf\u{e9}.ttf")
        var moved = first
        moved.path = first.path.decomposedStringWithCanonicalMapping
        #expect(first.path == moved.path && first != moved)
        await rig.ready(model, faces: [first])
        model.edit { $0.add(first) }
        model.receiveSnapshot(ShellSnapshot.make(faces: [moved], generation: 20, facesRevision: 20))
        let stored = try #require(model.faceCatalog.face(for: first.key))
        #expect(stored.path.utf8.elementsEqual(moved.path.utf8))
        let material = try #require(model.recipe.materials.first)
        #expect(material.face.path.utf8.elementsEqual(moved.path.utf8))
    }

    @Test func progressTicksWithUnchangedFacesRevisionSkipFaceCatalogRebuild() throws {
        let rig = try ShellRig(), model = AppModel(services: rig.services)
        let firstFace = ShellFaces.make("Alpha", path: "/fonts/alpha.ttf", postscriptName: "Alpha-Regular")
        let secondFace = ShellFaces.make("Beta", path: "/fonts/beta.ttf", postscriptName: "Beta-Regular")

        model.receiveSnapshot(ShellSnapshot.make(faces: [firstFace], generation: 1, facesRevision: 1))
        #expect(model.catalogFaces == [firstFace])
        #expect(model.faceCatalogBuildCount == 1)

        for (step, done) in [(2, 0), (3, 48), (4, 100)] {
            model.receiveSnapshot(
                ShellSnapshot.make(
                    faces: [firstFace], isComplete: false, scanning: true, generation: step, facesRevision: 1,
                    done: done, total: 100, issues: [.folderMissing(folder: "/missing-\(step)")]))
            #expect(model.catalogStatus.isScanning)
            #expect(model.catalogStatus.done == done && model.catalogStatus.total == 100)
            #expect(model.folderIssues.keys.contains("/missing-\(step)"))
            #expect(model.faceCatalogBuildCount == 1)
        }
        // An applied revision is never reassigned: the store gives one revision one face list, so this skips even
        // the array comparison in catalogFaces.didSet (which alone would keep faceCatalogBuildCount at 1 above).
        model.receiveSnapshot(
            ShellSnapshot.make(
                faces: [secondFace], isComplete: false, scanning: true, generation: 5, facesRevision: 1, done: 100,
                total: 100))
        #expect(model.catalogFaces == [firstFace])

        model.receiveSnapshot(
            ShellSnapshot.make(
                faces: [firstFace, secondFace], isComplete: true, scanning: false, generation: 6, facesRevision: 2))
        #expect(model.catalogFaces == [firstFace, secondFace])
        #expect(!model.catalogStatus.isScanning)
        #expect(model.faceCatalogBuildCount == 2)
    }

}
