import AppKit
import FPCore
import Foundation
import SwiftUI
import Testing

@testable import FPAppUI

@MainActor struct RecipeColumnViewTests {
    @Test func rendersOffScreen() throws {
        _ = NSApplication.shared.setActivationPolicy(.prohibited)
        let rig = try RecipeTestRig(); defer { rig.cleanup() }; let faces = try RecipeTestFaces.coveredNames();
        rig.load(faces)
        let host = NSHostingView(rootView: RecipeColumn(model: rig.model))
        host.frame = NSRect(x: 0, y: 0, width: 320, height: 700)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: true)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        if let directory = ProcessInfo.processInfo.environment["FP_RECIPE_SNAPSHOT_DIR"] {
            for (name, appearance, scheme) in [
                ("light", NSAppearance.Name.aqua, ColorScheme.light), ("dark", .darkAqua, .dark),
            ] {
                let snapshot = NSHostingView(
                    rootView: RecipeColumn(model: rig.model)
                        .background(Color(nsColor: .windowBackgroundColor))
                        .environment(\.colorScheme, scheme))
                snapshot.appearance = NSAppearance(named: appearance)
                snapshot.frame = host.frame
                window.contentView = snapshot
                snapshot.layoutSubtreeIfNeeded()
                let export = try #require(snapshot.bitmapImageRepForCachingDisplay(in: snapshot.bounds))
                snapshot.cacheDisplay(in: snapshot.bounds, to: export)
                if let data = export.representation(using: .png, properties: [:]) {
                    try AtomicFile.write(
                        data, to: URL(fileURLWithPath: directory).appendingPathComponent("recipe-\(name).png").path)
                }
            }
        }
        #expect(Set(rig.renderer.calls).isSuperset(of: faces.map(\.key)))
        var pixels: Set<String> = []
        for y in stride(from: 0, to: bitmap.pixelsHigh, by: 7) {
            for x in stride(from: 0, to: bitmap.pixelsWide, by: 7) {
                if let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) {
                    pixels.insert(
                        "\(Int(color.redComponent * 255)),\(Int(color.greenComponent * 255)),\(Int(color.blueComponent * 255))"
                    )
                }
            }
        }
        #expect(pixels.count > 1); #expect(!window.isVisible)
    }
    @Test func rendersOffScreenAtAccessibilityDynamicTypeSize() throws {
        _ = NSApplication.shared.setActivationPolicy(.prohibited)
        let faces = try RecipeTestFaces.coveredNames()
        let defaultRig = try RecipeTestRig(); defer { defaultRig.cleanup() }
        defaultRig.load(faces)
        _ = defaultRig.model.perform(.setSizePercent(faces[1].key, 1000))

        let largeRig = try RecipeTestRig(); defer { largeRig.cleanup() }
        largeRig.load(faces)
        _ = largeRig.model.perform(.setSizePercent(faces[1].key, 1000))

        func render(_ view: some View) throws -> (NSBitmapImageRep, Bool) {
            let host = NSHostingView(rootView: view)
            host.frame = NSRect(x: 0, y: 0, width: 320, height: 700)
            let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: true)
            window.isReleasedWhenClosed = false
            window.contentView = host
            defer { window.close() }
            host.layoutSubtreeIfNeeded()
            let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            return (bitmap, window.isVisible)
        }

        _ = try render(RecipeColumn(model: defaultRig.model).environment(\.dynamicTypeSize, .large))
        let (largeBitmap, largeVisible) = try render(
            RecipeColumn(model: largeRig.model).environment(\.dynamicTypeSize, .accessibility3))
        #expect(!largeVisible && largeBitmap.pixelsWide > 0)
        #expect(Set(largeRig.renderer.calls).isSuperset(of: faces.map(\.key)))
        let defaultMax = try #require(defaultRig.renderer.requestedSizes.max())
        let largeMax = try #require(largeRig.renderer.requestedSizes.max())
        let defaultMin = try #require(defaultRig.renderer.requestedSizes.min())
        let largeMin = try #require(largeRig.renderer.requestedSizes.min())
        #expect(largeMax > defaultMax, "Family name point size should scale at .accessibility3")
        #expect(largeMin > defaultMin, "Native name point size should scale at .accessibility3")

        // Empty-state onboarding badges scale cleanly at .accessibility3 without clipping in a fixed circle.
        let emptyRig = try RecipeTestRig(); defer { emptyRig.cleanup() }
        let (emptyBitmap, emptyVisible) = try render(
            RecipeColumn(model: emptyRig.model).environment(\.dynamicTypeSize, .accessibility3))
        #expect(!emptyVisible && emptyBitmap.pixelsWide > 0)

        let unconstrained = CGSize(width: CGFloat.infinity, height: .infinity)
        let defaultBadge = NSHostingController(
            rootView: ScalableStepBadge(1, filled: true).environment(\.dynamicTypeSize, .large)
        ).sizeThatFits(in: unconstrained)
        let largeBadge = NSHostingController(
            rootView: ScalableStepBadge(1, filled: true).environment(\.dynamicTypeSize, .accessibility3)
        ).sizeThatFits(in: unconstrained)
        #expect(largeBadge.width > defaultBadge.width)
        #expect(largeBadge.height > defaultBadge.height)
    }
    @Test("UI-5: recipe controls use stock native styles") func ui5RecipeControlsUseStockNativeStyles() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Sources/FPAppUI/Editing/Recipe")
        let pattern = try NSRegularExpression(pattern: #"NSComboBox|:\s*(ButtonStyle|MenuStyle|PickerStyle)\s*\{"#)
        for url in try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
        where url.pathExtension == "swift" {
            let text = try String(contentsOf: url, encoding: .utf8)
            #expect(pattern.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) == nil)
        }
    }
}
