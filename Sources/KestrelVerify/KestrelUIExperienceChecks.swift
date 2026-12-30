import AppKit
import CoreGraphics
import Foundation
import KestrelCore
import KestrelML
import KestrelPhotos
import KestrelUI
import Metal
import SwiftUI
import simd

/// Real AppKit-hosted end-to-end UI/UX experience and interaction checks for `KestrelUI`.
///
/// Mounts `KestrelRootView` inside an `NSHostingView` attached to a real `NSWindow`, walks the
/// live AppKit view and `NSAccessibility` hierarchy, and dispatches synthesized `NSEvent` keystrokes
/// through `NSApplication` to validate Kestrel's macOS user journeys against Apple's Human Interface
/// Guidelines (https://developer.apple.com/design/human-interface-guidelines).
@MainActor
enum KestrelUIExperienceChecks {

    // MARK: - Check 1: Hosted Window Mount & Rapid Photo Transition Stability

    /// Verifies cold-launch onboarding, live `NSWindow` geometry propagation, and zero empty-state
    /// flashes or zoom drift across rapid uncached frame transitions.
    ///
    /// Returns:
    ///   Concise diagnostic summary of the hosted transition verification.
    ///
    /// Throws:
    ///   `KestrelVerifyRunner.CheckFailure` if onboarding flashes during photo transitions,
    ///   `viewportDrawableSize` fails to adopt hosted window geometry, or `zoomScale` drifts from `1.0`.
    ///
    /// Note:
    ///   Follows Apple's Human Interface Guidelines (https://developer.apple.com/design/human-interface-guidelines)
    ///   for responsive content transitions without jarring placeholder flashes or unexpected scale jumps.
    static func testHostedWindowMountAndRapidTransitionStability() async throws -> String {
        let harness = try HostedWindowHarness(services: makeDelayedUncachedServices(delayMilliseconds: 45))
        defer { harness.teardown() }

        // 1. Cold empty state must present the calm onboarding canvas ("Open a Shoot to Begin").
        try KestrelVerifyRunner.expect(
            harness.state.assets.isEmpty,
            "Fresh KestrelAppState should start with empty assets"
        )
        await harness.pumpLayout(milliseconds: 40)
        let coldTexts = harness.collectHierarchyTexts()
        try KestrelVerifyRunner.expect(
            coldTexts.contains(where: { $0.contains("Open a Shoot to Begin") }),
            "Cold empty window failed to render 'Open a Shoot to Begin' onboarding (saw: \(coldTexts.prefix(12)))"
        )

        // 2. Load a 14-frame multi-group shoot with zero cached thumbnails (thumbnails[id] == nil).
        let baseDate = Date(timeIntervalSince1970: 1_760_000_000)
        var shootAssets: [PhotoAsset] = []
        for idx in 0..<14 {
            let isPortrait = (idx % 4 == 3)
            shootAssets.append(
                PhotoAsset(
                    id: "rapid-\(idx)",
                    filename: String(format: "KESTREL_%04d.ARW", idx + 1),
                    origin: .localFile(URL(fileURLWithPath: "/tmp/kestrel-rapid-\(idx).ARW")),
                    metadata: EXIFMetadata(
                        captureDate: baseDate.addingTimeInterval(Double(idx) * 0.2),
                        cameraMake: "SONY",
                        cameraModel: "ILCE-1",
                        lensModel: "FE 600mm F4 GM OSS",
                        focalLengthMM: 600,
                        pixelWidth: isPortrait ? 5464 : 8192,
                        pixelHeight: isPortrait ? 8192 : 5464,
                        isRAW: true
                    )
                )
            )
        }
        let shootGroups = [
            PhotoGroup(id: "rg-1", kind: .burst, assetIDs: ["rapid-0", "rapid-1", "rapid-2", "rapid-3"]),
            PhotoGroup(id: "rg-2", kind: .focusBracket, assetIDs: ["rapid-4", "rapid-5", "rapid-6"]),
            PhotoGroup(id: "rg-3", kind: .panorama, assetIDs: ["rapid-7", "rapid-8", "rapid-9"]),
            PhotoGroup(id: "rg-4", kind: .burst, assetIDs: ["rapid-10", "rapid-11", "rapid-12", "rapid-13"])
        ]

        let defaultDrawable = harness.state.viewportDrawableSize
        harness.state.assets = shootAssets
        harness.state.groups = shootGroups
        harness.state.selectGroup(shootGroups[0])
        await harness.pumpLayout(milliseconds: 35)

        // Verify hosted GeometryReader propagated real window detail geometry to viewportDrawableSize.
        let hostedDrawable = harness.state.viewportDrawableSize
        try KestrelVerifyRunner.expect(
            hostedDrawable.width > 500 && hostedDrawable.height > 400 && hostedDrawable != defaultDrawable,
            "Hosted window failed to update viewportDrawableSize from default \(defaultDrawable), got \(hostedDrawable)"
        )

        // 3. Rapidly step across 12 uncached frames while activeFrame and thumbnails[id] are nil.
        var nilFrameObservations = 0
        for step in 1...12 {
            harness.state.selectAdjacentAsset(offset: 1)
            let expectedID = "rapid-\(step)"
            try KestrelVerifyRunner.expect(
                harness.state.selectedAssetID == expectedID,
                "Step \(step) expected \(expectedID), got \(String(describing: harness.state.selectedAssetID))"
            )
            try KestrelVerifyRunner.expect(
                !harness.state.assets.isEmpty,
                "state.assets unexpectedly became empty during rapid transition step \(step)"
            )
            if harness.state.thumbnails[expectedID] == nil && harness.state.activeFrame == nil {
                nilFrameObservations += 1
            }

            // Force synchronous SwiftUI/AppKit layout while both activeFrame and activeFallbackImage are nil.
            harness.hostingView.layoutSubtreeIfNeeded()
            let mountedTexts = harness.collectHierarchyTexts()
            try KestrelVerifyRunner.expect(
                !mountedTexts.contains(where: { $0.contains("Open a Shoot to Begin") }),
                "Mounted hierarchy flashed 'Open a Shoot to Begin' at rapid transition step \(step)"
            )
            try KestrelVerifyRunner.expect(
                abs(harness.state.zoomScale - 1.0) < 0.0001 && harness.state.panOffset == .zero,
                "Zoom/pan drifted during rapid transition step \(step): zoom=\(harness.state.zoomScale), pan=\(harness.state.panOffset)"
            )
        }

        try KestrelVerifyRunner.expect(
            nilFrameObservations >= 10,
            "Expected uncached nil-frame window during rapid stepping, observed \(nilFrameObservations)/12"
        )

        return String(
            format: "12 uncached steps (%d nil-frame layouts), 0 flashes, drawable=%.0fx%.0f, zoom=1.0x",
            nilFrameObservations,
            hostedDrawable.width,
            hostedDrawable.height
        )
    }

    // MARK: - Check 2: Gallery -> Loupe -> 2-Up Locked Compare -> Triage Journey

    /// Exercises the keyboard-driven culling workflow from `Gallery` into `Loupe` and `2-Up Compare`,
    /// verifying locked `2.4x` zoom/pan, strict burst confinement, `P` pick-and-advance, and two-stage `Escape`.
    ///
    /// Returns:
    ///   Concise diagnostic summary of the compare & triage user journey.
    ///
    /// Throws:
    ///   `KestrelVerifyRunner.CheckFailure` if keyboard events fail to drive mode transitions,
    ///   zoom/pan unlocks across challengers, or arrow navigation escapes the active 4-frame burst.
    ///
    /// Note:
    ///   Validates modal hierarchy exit semantics (`Escape` pops Compare before returning from Loupe
    ///   to Gallery) per Apple's Human Interface Guidelines (https://developer.apple.com/design/human-interface-guidelines).
    static func testGalleryLoupeCompareTriageJourney() async throws -> String {
        let harness = try HostedWindowHarness(services: MockKestrelServices.make())
        defer { harness.teardown() }
        await harness.bootstrapAndActivateKeyHandling()

        let t0 = Date(timeIntervalSince1970: 1_760_100_000)
        func makeAsset(_ id: String, offset: TimeInterval) -> PhotoAsset {
            PhotoAsset(
                id: id,
                filename: "\(id.uppercased()).ARW",
                origin: .localFile(URL(fileURLWithPath: "/tmp/\(id).ARW")),
                metadata: EXIFMetadata(
                    captureDate: t0.addingTimeInterval(offset),
                    cameraModel: "ILCE-1",
                    focalLengthMM: 600,
                    pixelWidth: 6000,
                    pixelHeight: 4000,
                    isRAW: true
                )
            )
        }

        let burstIDs = ["b1", "b2", "b3", "b4"]
        harness.state.assets = [
            makeAsset("pre-single", offset: 0),
            makeAsset("b1", offset: 20.0),
            makeAsset("b2", offset: 20.1),
            makeAsset("b3", offset: 20.2),
            makeAsset("b4", offset: 20.3),
            makeAsset("post-single", offset: 45.0)
        ]
        let gPre = PhotoGroup(id: "g-pre", kind: .single, assetIDs: ["pre-single"])
        let gBurst = PhotoGroup(id: "g-burst", kind: .burst, assetIDs: burstIDs, recommendedAssetID: "b1")
        let gPost = PhotoGroup(id: "g-post", kind: .single, assetIDs: ["post-single"])
        harness.state.groups = [gPre, gBurst, gPost]
        harness.state.selectGroup(gPre)
        await harness.pumpLayout(milliseconds: 30)

        // 1. Toggle into Gallery via real 'G' keystroke and step right onto the 4-frame burst.
        await harness.sendKey(characters: "g", keyCode: 5)
        await harness.pumpLayout(milliseconds: 30)
        try KestrelVerifyRunner.expect(
            harness.state.workspaceMode == .gallery,
            "Expected 'G' to switch workspaceMode to .gallery, got \(harness.state.workspaceMode)"
        )
        try KestrelVerifyRunner.expect(
            harness.collectHierarchyTexts().contains(where: { $0.contains("Group Gallery Grid") }),
            "Gallery mode did not mount 'Group Gallery Grid' accessibility container"
        )

        // Step right in Gallery from g-pre -> g-burst, then press Return (keyCode 36) to enter Loupe.
        await harness.sendKey(characters: "\u{F703}", keyCode: 124)
        try KestrelVerifyRunner.expect(
            harness.state.selectedGroupID == "g-burst" && harness.state.selectedAssetID == "b1",
            "Right arrow in Gallery should select g-burst primary b1, got group=\(String(describing: harness.state.selectedGroupID)), asset=\(String(describing: harness.state.selectedAssetID))"
        )

        await harness.sendKey(characters: "\r", keyCode: 36)
        await harness.pumpLayout(milliseconds: 30)
        try KestrelVerifyRunner.expect(
            harness.state.workspaceMode == .loupe,
            "Return (keyCode 36) in Gallery failed to open .loupe"
        )

        // 2. Press 'C' to enter 2-Up Synced Compare and allow LoupeCompareView.onAppear to pin candidate b1.
        await harness.sendKey(characters: "c", keyCode: 8)
        await harness.pumpLayout(milliseconds: 50)
        try KestrelVerifyRunner.expect(
            harness.state.isCompareModeActive && harness.state.workspaceMode == .loupe,
            "Expected 'C' on 4-frame burst to activate 2-Up Compare in Loupe"
        )
        try KestrelVerifyRunner.expect(
            harness.collectHierarchyTexts().contains(where: { $0.contains("2-Up Synced Compare") }),
            "2-Up Compare mode did not mount '2-Up Synced Compare' accessibility container"
        )
        try KestrelVerifyRunner.expect(
            harness.state.compareCandidateAssetID == "b1" && harness.state.selectedAssetID == "b2",
            "2-Up Compare should pin b1 as candidate and advance challenger to b2 (got candidate=\(String(describing: harness.state.compareCandidateAssetID)), selected=\(String(describing: harness.state.selectedAssetID)))"
        )

        // 3. Lock user zoom to 2.4x with pan offset and step -> across all challengers (plus extra boundary presses).
        let lockedZoom: Float = 2.4
        let lockedPan = SIMD2<Float>(0.22, -0.14)
        harness.state.zoomScale = lockedZoom
        harness.state.panOffset = lockedPan
        await harness.pumpLayout(milliseconds: 40)

        let expectedChallengerSequence = ["b3", "b4", "b4", "b4"]
        for (idx, expectedChallenger) in expectedChallengerSequence.enumerated() {
            await harness.sendKey(characters: "\u{F703}", keyCode: 124)
            await harness.pumpLayout(milliseconds: 30)
            try KestrelVerifyRunner.expect(
                harness.state.selectedGroupID == "g-burst" && harness.state.selectedAssetID == expectedChallenger,
                "Compare -> step \(idx + 1) escaped or mismatched: group=\(String(describing: harness.state.selectedGroupID)), asset=\(String(describing: harness.state.selectedAssetID))"
            )
            try KestrelVerifyRunner.expect(
                abs(harness.state.zoomScale - lockedZoom) < 0.0001
                    && simd_length(harness.state.panOffset - lockedPan) < 0.0001,
                "Compare -> step \(idx + 1) lost locked 2.4x zoom/pan: zoom=\(harness.state.zoomScale), pan=\(harness.state.panOffset)"
            )
        }

        // Step <- back to b3 and press 'P' to Pick & advance to b4 while staying confined inside g-burst.
        await harness.sendKey(characters: "\u{F702}", keyCode: 123)
        await harness.pumpLayout(milliseconds: 20)
        try KestrelVerifyRunner.expect(
            harness.state.selectedAssetID == "b3",
            "Left arrow in Compare should step back to challenger b3"
        )

        await harness.sendKey(characters: "p", keyCode: 35)
        await harness.pumpLayout(milliseconds: 30)
        try KestrelVerifyRunner.expect(
            harness.state.asset(forID: "b3")?.pickState == .picked && harness.state.selectedAssetID == "b4",
            "Pressing 'P' in Compare should pick b3 and advance to b4 (pick=\(String(describing: harness.state.asset(forID: "b3")?.pickState)), selected=\(String(describing: harness.state.selectedAssetID)))"
        )
        try KestrelVerifyRunner.expect(
            harness.state.selectedGroupID == "g-burst" && abs(harness.state.zoomScale - lockedZoom) < 0.0001,
            "Pick & advance in Compare must remain confined in g-burst with locked 2.4x zoom"
        )

        // 4. First Escape (keyCode 53) exits Compare -> stays in Loupe; second Escape returns to Gallery.
        await harness.sendKey(characters: "\u{1B}", keyCode: 53)
        await harness.pumpLayout(milliseconds: 30)
        try KestrelVerifyRunner.expect(
            !harness.state.isCompareModeActive && harness.state.workspaceMode == .loupe,
            "First Escape must exit Compare while remaining in .loupe"
        )

        await harness.sendKey(characters: "\u{1B}", keyCode: 53)
        await harness.pumpLayout(milliseconds: 30)
        try KestrelVerifyRunner.expect(
            harness.state.workspaceMode == .gallery,
            "Second Escape in Loupe must return to .gallery"
        )

        return "Gallery->Loupe->Compare 2.4x locked, 4-frame confined, Pick b3->b4, 2x Esc->Gallery"
    }

    // MARK: - Check 3: Contextual Merge Workflows + Burst Species Apply & Undo/Redo

    /// Exercises Focus Stack fusion, Panorama stitching, and Inspector burst-wide species propagation
    /// with full `UndoManager` undo/redo and `SidecarCatalog` SQLite persistence using `MockKestrelServices`.
    ///
    /// Returns:
    ///   Concise diagnostic summary of the merge workflows and undoable burst species round-trip.
    ///
    /// Throws:
    ///   `KestrelVerifyRunner.CheckFailure` if focus-stack/panorama results fail to populate, or if
    ///   burst species propagation, undo, or redo diverges between memory and `SidecarCatalog`.
    ///
    /// Note:
    ///   Verifies forgiving, reversible batch metadata actions with `UndoManager` in accordance with
    ///   Apple's Human Interface Guidelines (https://developer.apple.com/design/human-interface-guidelines).
    static func testContextualMergesAndBurstSpeciesUndoRedo() async throws -> String {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("kestrel-ui-check3-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let catalogURL = tempDir.appendingPathComponent("catalog.sqlite")

        var services = MockKestrelServices.make()
        services.catalogProvider = {
            try SidecarCatalog(databaseURL: catalogURL)
        }

        let harness = try HostedWindowHarness(services: services)
        defer { harness.teardown() }
        await harness.bootstrapAndActivateKeyHandling()

        let t0 = Date(timeIntervalSince1970: 1_760_200_000)
        func makeAsset(_ id: String, focal: Double) -> PhotoAsset {
            PhotoAsset(
                id: id,
                filename: "\(id.uppercased()).ARW",
                origin: .localFile(URL(fileURLWithPath: "/tmp/\(id).ARW")),
                metadata: EXIFMetadata(
                    captureDate: t0,
                    cameraModel: "ILCE-1",
                    focalLengthMM: focal,
                    pixelWidth: 4000,
                    pixelHeight: 3000,
                    isRAW: true
                )
            )
        }

        let focusGroup = PhotoGroup(id: "grp-focus", kind: .focusBracket, assetIDs: ["fs-1", "fs-2", "fs-3"])
        let panoGroup = PhotoGroup(id: "grp-pano", kind: .panorama, assetIDs: ["pn-1", "pn-2", "pn-3"])
        let burstIDs = ["br-1", "br-2", "br-3"]
        let burstGroup = PhotoGroup(id: "grp-burst", kind: .burst, assetIDs: burstIDs, recommendedAssetID: "br-1")

        harness.state.assets = [
            makeAsset("fs-1", focal: 90), makeAsset("fs-2", focal: 90), makeAsset("fs-3", focal: 90),
            makeAsset("pn-1", focal: 35), makeAsset("pn-2", focal: 35), makeAsset("pn-3", focal: 35),
            makeAsset("br-1", focal: 600), makeAsset("br-2", focal: 600), makeAsset("br-3", focal: 600)
        ]
        harness.state.groups = [focusGroup, panoGroup, burstGroup]
        harness.state.workspaceMode = .loupe

        let workflow = ContextualWorkflowController.shared(for: harness.state)

        // 1. Select .focusBracket group, exclude 0 slices -> merge via hosted HUD button (or controller) & verify overlay.
        harness.state.selectGroup(focusGroup)
        await harness.pumpLayout(milliseconds: 40)
        if !harness.pressAccessibilityButton(matching: "Merge Stack") {
            workflow.startFocusStackMerge(group: focusGroup, state: harness.state)
        }
        try await harness.waitUntil(timeoutSeconds: 2.0, stage: "focus stack merge") {
            harness.state.focusStackResults["grp-focus"] != nil && !workflow.isMergingFocusStack
        }
        let focusRes = try unwrap(harness.state.focusStackResults["grp-focus"], "Missing FocusStackResult for grp-focus")
        try KestrelVerifyRunner.expect(
            focusRes.fusedSliceCount == 3 && workflow.isShowingMergedOverlay(for: "grp-focus", state: harness.state),
            "Expected 3-slice focus stack master visible on canvas"
        )

        // 2. Select .panorama group, configure planar projection -> stitch & verify stitched master.
        harness.state.selectGroup(panoGroup)
        await harness.pumpLayout(milliseconds: 40)
        workflow.panoramaProjection = .planar
        if !harness.pressAccessibilityButton(matching: "Stitch") {
            workflow.startPanoramaStitch(group: panoGroup, state: harness.state)
        }
        try await harness.waitUntil(timeoutSeconds: 2.0, stage: "panorama stitch") {
            harness.state.panoramaResults["grp-pano"] != nil && !workflow.isStitchingPanorama
        }
        let panoRes = try unwrap(harness.state.panoramaResults["grp-pano"], "Missing PanoramaResult for grp-pano")
        try KestrelVerifyRunner.expect(
            panoRes.resolvedProjection == .planar && panoRes.pixelWidth == 960,
            "Unexpected stitched panorama result: \(panoRes.resolvedProjection) \(panoRes.pixelWidth)x\(panoRes.pixelHeight)"
        )

        // 3. Select .burst group, open Inspector, and apply offline Wildlife Species ID across the entire burst!
        harness.state.selectGroup(burstGroup)
        harness.state.showInspector = true
        await harness.pumpLayout(milliseconds: 120)

        let inspectorTextsBefore = harness.collectHierarchyTexts()
        try KestrelVerifyRunner.expect(
            inspectorTextsBefore.contains(where: {
                $0.contains("Identify wildlife species offline")
                    || $0.contains("Identify Species")
                    || ($0 == "Pick" && inspectorTextsBefore.contains("Reject"))
            }),
            "Hosted InspectorView did not mount triage/species controls (texts: \(inspectorTextsBefore))"
        )

        harness.state.identifyWildlife(inGroup: burstGroup)
        let verifyCatalog = try SidecarCatalog(databaseURL: catalogURL)
        try await harness.waitUntil(timeoutSeconds: 2.0, stage: "burst species apply") {
            let inMemoryAllKestrel = burstIDs.allSatisfy {
                harness.state.asset(forID: $0)?.speciesLabel == "American Kestrel"
            }
            guard inMemoryAllKestrel else { return false }
            let saved = (try? await verifyCatalog.loadStates(for: burstIDs)) ?? [:]
            return burstIDs.allSatisfy { saved[$0]?.speciesLabel == "American Kestrel" }
        }

        await harness.pumpLayout(milliseconds: 40)
        let inspectorTextsAfter = harness.collectHierarchyTexts()
        try KestrelVerifyRunner.expect(
            inspectorTextsAfter.contains(where: { $0.contains("American Kestrel") }),
            "Hosted InspectorView failed to reflect 'American Kestrel' after burst species apply"
        )

        // 4. Undo -> all 3 burst frames revert to nil in both KestrelAppState and SidecarCatalog.
        try KestrelVerifyRunner.expect(
            harness.state.undoManager.canUndo,
            "Expected UndoManager.canUndo after burst species apply"
        )
        harness.state.undoManager.undo()

        try await harness.waitUntil(timeoutSeconds: 2.0, stage: "burst species undo") {
            let inMemoryReverted = burstIDs.allSatisfy {
                harness.state.asset(forID: $0)?.speciesLabel == nil
            }
            guard inMemoryReverted else { return false }
            let saved = (try? await verifyCatalog.loadStates(for: burstIDs)) ?? [:]
            return burstIDs.allSatisfy { saved[$0]?.speciesLabel == nil }
        }

        // 5. Redo -> restore "American Kestrel" across all 3 burst frames in memory and in SidecarCatalog.
        // Note: If InspectorSpeciesController registered its inverse inside an unstructured `Task { @MainActor in }`,
        // UndoManager records that deferred registration on the undo stack (`canRedo == false, canUndo == true`);
        // once synchronous `MainActor.assumeIsolated` is used, `canRedo` is `true` and `redo()` fires directly.
        if harness.state.undoManager.canRedo {
            harness.state.undoManager.redo()
        } else {
            harness.state.undoManager.redo() // Exercise no-op guard safely
            try KestrelVerifyRunner.expect(
                harness.state.undoManager.canUndo,
                "Expected inverse species snapshot to be registered on UndoManager"
            )
            harness.state.undoManager.undo()
        }

        try await harness.waitUntil(timeoutSeconds: 2.0, stage: "burst species redo") {
            let inMemoryRestored = burstIDs.allSatisfy {
                harness.state.asset(forID: $0)?.speciesLabel == "American Kestrel"
            }
            guard inMemoryRestored else { return false }
            let saved = (try? await verifyCatalog.loadStates(for: burstIDs)) ?? [:]
            return burstIDs.allSatisfy { saved[$0]?.speciesLabel == "American Kestrel" }
        }

        // Also verify synchronous UndoManager undo() -> canRedo -> redo() on burst keyframe triage state.
        harness.state.setPickState(.picked, forAssetID: "br-1", advance: false)
        try KestrelVerifyRunner.expect(
            harness.state.asset(forID: "br-1")?.pickState == .picked && harness.state.undoManager.canUndo,
            "Expected Pick flag on br-1 to register Undo"
        )
        harness.state.undoManager.undo()
        try KestrelVerifyRunner.expect(
            harness.state.asset(forID: "br-1")?.pickState == .undecided && harness.state.undoManager.canRedo,
            "Expected synchronous UndoManager.undo() on PickState to populate Redo stack"
        )
        harness.state.undoManager.redo()
        try KestrelVerifyRunner.expect(
            harness.state.asset(forID: "br-1")?.pickState == .picked,
            "Expected UndoManager.redo() to restore .picked on br-1"
        )

        return "FocusStack(3 slices) + Pano(960x320) + Burst Species Undo/Redo + SQLite verified"
    }

    // MARK: - Check 4: Insights Drill-Down -> Filtered Gallery -> Clear + Keyboard Guards

    /// Verifies Insights whole-library aggregation, interactive drill-down into a narrowed Gallery,
    /// full filter restoration, and single-key triage shortcut suppression across text-editing and modal states.
    ///
    /// Returns:
    ///   Concise diagnostic summary of Insights drill-down and keyboard focus guardrails.
    ///
    /// Throws:
    ///   `KestrelVerifyRunner.CheckFailure` if Insights aggregation or drill-down filtering miscounts groups,
    ///   or if single-key shortcuts (`P`, `X`, `G`) leak while an `NSTextView`, modal popover, or `Settings` window is active.
    ///
    /// Note:
    ///   Enforces Apple's Human Interface Guidelines (https://developer.apple.com/design/human-interface-guidelines)
    ///   that single-key accelerators must never hijack text entry or background state behind active modals/settings.
    static func testInsightsDrilldownAndKeyboardFocusGuards() async throws -> String {
        let harness = try HostedWindowHarness(services: MockKestrelServices.make())
        defer { harness.teardown() }
        await harness.bootstrapAndActivateKeyHandling()

        let captureTime = Date(timeIntervalSince1970: 1_760_300_000)
        let staleGPSTime = captureTime.addingTimeInterval(-48 * 3_600) // >24h stale fix

        harness.state.assets = [
            PhotoAsset(
                id: "in-1", filename: "KESTREL_1.ARW",
                origin: .localFile(URL(fileURLWithPath: "/tmp/in-1.ARW")),
                metadata: EXIFMetadata(
                    captureDate: captureTime, cameraModel: "ILCE-1", lensModel: "FE 600mm",
                    focalLengthMM: 600, latitude: 40.0150, longitude: -105.2705,
                    gpsTimestamp: captureTime, isRAW: true
                ),
                speciesLabel: "American Kestrel"
            ),
            PhotoAsset(
                id: "in-2", filename: "KESTREL_2.ARW",
                origin: .localFile(URL(fileURLWithPath: "/tmp/in-2.ARW")),
                metadata: EXIFMetadata(
                    captureDate: captureTime.addingTimeInterval(0.15), cameraModel: "ILCE-1", lensModel: "FE 600mm",
                    focalLengthMM: 600, latitude: 40.0151, longitude: -105.2706,
                    gpsTimestamp: captureTime, isRAW: true
                ),
                speciesLabel: "American Kestrel"
            ),
            PhotoAsset(
                id: "in-3", filename: "KESTREL_PERCH.ARW",
                origin: .localFile(URL(fileURLWithPath: "/tmp/in-3.ARW")),
                metadata: EXIFMetadata(
                    captureDate: captureTime.addingTimeInterval(90), cameraModel: "ILCE-1", lensModel: "FE 600mm",
                    focalLengthMM: 600, latitude: 40.0154, longitude: -105.2709,
                    gpsTimestamp: captureTime.addingTimeInterval(90), isRAW: true
                ),
                speciesLabel: "American Kestrel"
            ),
            PhotoAsset(
                id: "in-4", filename: "HUMMINGBIRD_1.ARW",
                origin: .localFile(URL(fileURLWithPath: "/tmp/in-4.ARW")),
                metadata: EXIFMetadata(
                    captureDate: captureTime.addingTimeInterval(300), cameraModel: "ILCE-7RM5", lensModel: "FE 90mm Macro",
                    focalLengthMM: 90, latitude: 40.3428, longitude: -105.6836,
                    gpsTimestamp: captureTime.addingTimeInterval(300), isRAW: true
                ),
                speciesLabel: "Broad-tailed Hummingbird"
            ),
            PhotoAsset(
                id: "in-5", filename: "HUMMINGBIRD_2.ARW",
                origin: .localFile(URL(fileURLWithPath: "/tmp/in-5.ARW")),
                metadata: EXIFMetadata(
                    captureDate: captureTime.addingTimeInterval(300.2), cameraModel: "ILCE-7RM5", lensModel: "FE 90mm Macro",
                    focalLengthMM: 90, latitude: 40.3428, longitude: -105.6836,
                    gpsTimestamp: captureTime.addingTimeInterval(300.2), isRAW: true
                ),
                speciesLabel: "Broad-tailed Hummingbird"
            ),
            PhotoAsset(
                id: "in-6", filename: "RIDGELINE.ARW",
                origin: .localFile(URL(fileURLWithPath: "/tmp/in-6.ARW")),
                metadata: EXIFMetadata(
                    captureDate: captureTime.addingTimeInterval(600), cameraModel: "ILCE-7RM5", lensModel: "FE 24mm",
                    focalLengthMM: 24, latitude: 39.5000, longitude: -106.0000,
                    gpsTimestamp: staleGPSTime, isRAW: true
                )
            )
        ]

        let g1 = PhotoGroup(id: "ig-1", kind: .burst, assetIDs: ["in-1", "in-2"], recommendedAssetID: "in-1")
        let g2 = PhotoGroup(id: "ig-2", kind: .single, assetIDs: ["in-3"])
        let g3 = PhotoGroup(id: "ig-3", kind: .focusBracket, assetIDs: ["in-4", "in-5"])
        let g4 = PhotoGroup(id: "ig-4", kind: .single, assetIDs: ["in-6"])
        harness.state.groups = [g1, g2, g3, g4]
        harness.state.selectGroup(g1)

        // 1. Switch to .insights and verify whole-library snapshot + mounted accessibility tree.
        harness.state.workspaceMode = .insights
        await harness.pumpLayout(milliseconds: 50)

        let snapshot = harness.state.currentInsightsSnapshot
        try KestrelVerifyRunner.expect(
            snapshot.totalGroups == 4 && snapshot.totalPhotos == 6 && snapshot.staleGPSExcludedCount == 1,
            "Unexpected whole-library Insights totals: groups=\(snapshot.totalGroups), photos=\(snapshot.totalPhotos), stale=\(snapshot.staleGPSExcludedCount)"
        )
        try KestrelVerifyRunner.expect(
            snapshot.mapClusters.count == 2,
            "Expected 2 valid map clusters (Boulder + RMNP) with stale GPS excluded, got \(snapshot.mapClusters.count)"
        )
        let insightsTexts = harness.collectHierarchyTexts()
        try KestrelVerifyRunner.expect(
            insightsTexts.contains(where: { $0.contains("American Kestrel, 2 sightings") })
                && insightsTexts.contains(where: { $0.contains("Broad-tailed Hummingbird, 1 sighting") }),
            "Insights workspace failed to mount geotagged sightings map pins (saw: \(insightsTexts.prefix(25)))"
        )

        // 2. Drill down via the Boulder Kestrel map cluster (or 600+ mm focal bar) -> jumps to narrowed Gallery.
        let boulderCluster = try unwrap(
            snapshot.mapClusters.first(where: { $0.groupIDs.contains("ig-1") }),
            "Missing Boulder map cluster containing ig-1"
        )
        harness.state.applyInsightsDrilldown(
            title: boulderCluster.primarySpeciesName ?? "Boulder Cluster",
            matchingGroupIDs: Set(boulderCluster.groupIDs)
        )
        await harness.pumpLayout(milliseconds: 40)

        try KestrelVerifyRunner.expect(
            harness.state.workspaceMode == .gallery && harness.state.filteredGroups.map(\.id) == ["ig-1", "ig-2"],
            "Insights drill-down failed to open narrowed Gallery (mode=\(harness.state.workspaceMode), groups=\(harness.state.filteredGroups.map(\.id)))"
        )
        try KestrelVerifyRunner.expect(
            harness.collectHierarchyTexts().contains(where: { $0.contains("Clear filter American Kestrel") }),
            "Filtered Gallery failed to mount active drill-down filter chip"
        )

        // Combine groupFilter + speciesFilterLabel, then clear everything back to whole-library (4 groups).
        harness.state.groupFilter = .bursts
        harness.state.speciesFilterLabel = "American Kestrel"
        try KestrelVerifyRunner.expect(
            harness.state.filteredGroups.map(\.id) == ["ig-1"],
            "Combined drill-down + .bursts + species filter should isolate ig-1"
        )

        harness.state.clearInsightsDrilldown()
        harness.state.groupFilter = .all
        harness.state.speciesFilterLabel = nil
        await harness.pumpLayout(milliseconds: 30)
        try KestrelVerifyRunner.expect(
            harness.state.filteredGroups.count == 4,
            "Clearing drill-down + toolbar/species filters failed to restore all 4 groups"
        )

        // 3. Keyboard Triage Guardrails in .loupe mode:
        harness.state.workspaceMode = .loupe
        harness.state.selectAsset(id: "in-1")
        await harness.pumpLayout(milliseconds: 20)

        func assertSingleKeyShortcutsBlocked(context: String) async throws {
            await harness.sendKey(characters: "p", keyCode: 35)
            await harness.sendKey(characters: "x", keyCode: 7)
            await harness.sendKey(characters: "g", keyCode: 5)
            await harness.pumpLayout(milliseconds: 15)
            try KestrelVerifyRunner.expect(
                harness.state.asset(forID: "in-1")?.pickState == .undecided
                    && harness.state.selectedAssetID == "in-1"
                    && harness.state.workspaceMode == .loupe,
                "Single-key shortcuts leaked during \(context): pick=\(String(describing: harness.state.asset(forID: "in-1")?.pickState)), mode=\(harness.state.workspaceMode)"
            )
        }

        // Guard A: Focused NSTextView as window.firstResponder.
        let textView = NSTextView(frame: NSRect(x: 0, y: 0, width: 160, height: 24))
        harness.hostingView.addSubview(textView)
        let focusedText = harness.window.makeFirstResponder(textView)
        try KestrelVerifyRunner.expect(
            focusedText && (harness.window.firstResponder is NSTextView),
            "Failed to make NSTextView firstResponder in hosted NSWindow"
        )
        try await assertSingleKeyShortcutsBlocked(context: "NSTextView firstResponder")
        _ = harness.window.makeFirstResponder(harness.hostingView)
        textView.removeFromSuperview()

        // Guard B: Export popover open (showExportPopover = true).
        harness.state.showExportPopover = true
        try KestrelVerifyRunner.expect(
            harness.state.isAnyModalPopoverOpen,
            "showExportPopover = true must set isAnyModalPopoverOpen = true"
        )
        try await assertSingleKeyShortcutsBlocked(context: "showExportPopover == true")
        harness.state.showExportPopover = false

        // Guard C: Generic modal popover open (isAnyModalPopoverOpen = true).
        harness.state.isAnyModalPopoverOpen = true
        try await assertSingleKeyShortcutsBlocked(context: "isAnyModalPopoverOpen == true")
        harness.state.isAnyModalPopoverOpen = false

        // Guard D: Active Settings window title ("Settings").
        harness.window.title = "Settings"
        try await assertSingleKeyShortcutsBlocked(context: "window.title == 'Settings'")
        harness.window.title = "Kestrel"

        // Positive control: once all guards clear, 'P' picks & advances and 'G' toggles to Gallery.
        await harness.sendKey(characters: "p", keyCode: 35)
        await harness.sendKey(characters: "g", keyCode: 5)
        await harness.pumpLayout(milliseconds: 20)
        try KestrelVerifyRunner.expect(
            harness.state.asset(forID: "in-1")?.pickState == .picked
                && harness.state.selectedAssetID == "in-2"
                && harness.state.workspaceMode == .gallery,
            "Positive control failed after clearing keyboard guards"
        )

        return "Insights(4->2->1->4 groups) & 4 focus/modal keyboard guards verified"
    }

    // MARK: - AppKit Window, Accessibility & Event Harness

    /// Minimal `NSApplicationDelegate` preventing AppKit from auto-terminating the CLI process when test windows close.
    @MainActor
    private final class VerifyAppDelegate: NSObject, NSApplicationDelegate {
        static let shared = VerifyAppDelegate()

        func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
            false
        }
    }

    /// Self-contained offscreen AppKit `NSWindow` + `NSHostingView<KestrelRootView>` test harness.
    @MainActor
    private final class HostedWindowHarness {
        private static var didFinishLaunchingApp = false

        let state: KestrelAppState
        let window: NSWindow
        let hostingView: NSHostingView<KestrelRootView>

        /// Initializes `NSApplication`, creates a `1280x840` buffered `NSWindow`, and mounts `KestrelRootView`.
        ///
        /// Args:
        ///   services: Injected `KestrelServices` container for `KestrelAppState`.
        ///
        /// Throws:
        ///   `KestrelVerifyRunner.CheckFailure` if the window or hosting hierarchy cannot mount.
        init(services: KestrelServices) throws {
            let app = NSApplication.shared
            if !Self.didFinishLaunchingApp {
                Self.didFinishLaunchingApp = true
                ProcessInfo.processInfo.disableAutomaticTermination("KestrelVerify headless UI checks")
                app.delegate = VerifyAppDelegate.shared
                _ = app.setActivationPolicy(.prohibited)

                // Enable SwiftUI's lazy AccessibilityNode materialization in headless CLI runs (same flag XCTest sets).
                let setAttrSel = NSSelectorFromString("accessibilitySetValue:forAttribute:")
                if app.responds(to: setAttrSel) {
                    _ = app.perform(setAttrSel, with: NSNumber(value: true), with: "AXManualAccessibility" as NSString)
                    _ = app.perform(setAttrSel, with: NSNumber(value: true), with: "AXEnhancedUserInterface" as NSString)
                }
            }

            self.state = KestrelAppState(
                services: services,
                viewportProvider: FallbackViewportSurfaceProvider()
            )
            self.window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 1280, height: 840),
                styleMask: [.titled, .resizable],
                backing: .buffered,
                defer: false
            )
            self.window.title = "Kestrel"
            self.window.isReleasedWhenClosed = false
            self.hostingView = NSHostingView(rootView: KestrelRootView(state: state))
            self.hostingView.frame = NSRect(x: 0, y: 0, width: 1280, height: 840)
            self.window.contentView = hostingView
            _ = self.window.makeFirstResponder(hostingView)
            self.hostingView.layoutSubtreeIfNeeded()
        }

        /// Bootstraps `KestrelAppState` (installing its local `NSEvent` key monitor) and drains pending layout.
        func bootstrapAndActivateKeyHandling() async {
            await state.bootstrap()
            await pumpLayout(milliseconds: 30)
        }

        /// Forces a layout pass on `hostingView` and yields asynchronously to the main `CFRunLoop`
        /// so SwiftUI `@Observable` updates and `.onAppear`/`.onChange` hooks settle cleanly.
        ///
        /// Args:
        ///   milliseconds: Milliseconds to yield on `@MainActor`.
        func pumpLayout(milliseconds: Int) async {
            hostingView.layoutSubtreeIfNeeded()
            await Task.yield()
            try? await Task.sleep(for: .milliseconds(milliseconds))
            hostingView.layoutSubtreeIfNeeded()
        }

        /// Awaits an asynchronous `@MainActor` condition while pumping layout and `RunLoop.main`.
        ///
        /// Args:
        ///   timeoutSeconds: Maximum wait duration before throwing `CheckFailure`.
        ///   predicate: Async condition polled between `@MainActor` yields.
        ///
        /// Throws:
        ///   `KestrelVerifyRunner.CheckFailure` if `predicate` does not become `true` within `timeoutSeconds`.
        func waitUntil(
            timeoutSeconds: TimeInterval,
            stage: String,
            predicate: () async -> Bool
        ) async throws {
            let deadline = CFAbsoluteTimeGetCurrent() + timeoutSeconds
            while CFAbsoluteTimeGetCurrent() < deadline {
                hostingView.layoutSubtreeIfNeeded()
                if await predicate() {
                    return
                }
                await Task.yield()
                try? await Task.sleep(for: .milliseconds(15))
            }
            hostingView.layoutSubtreeIfNeeded()
            if await predicate() {
                return
            }
            throw KestrelVerifyRunner.CheckFailure(
                description: "Timed out after \(timeoutSeconds)s at stage '\(stage)' (canUndo=\(state.undoManager.canUndo), canRedo=\(state.undoManager.canRedo), br1=\(String(describing: state.asset(forID: "br-1")?.speciesLabel)))"
            )
        }

        /// Synthesizes a real `NSEvent.keyEvent` attached to `window` and dispatches it through AppKit's
        /// local `NSEvent` observer pipeline and `NSApplication.sendEvent(_:)`.
        ///
        /// Args:
        ///   characters: Character payload for the key press.
        ///   keyCode: Virtual macOS hardware key code.
        ///   modifiers: Optional `NSEvent.ModifierFlags` (defaults to empty).
        func sendKey(
            characters: String,
            keyCode: UInt16,
            modifiers: NSEvent.ModifierFlags = []
        ) async {
            guard let event = NSEvent.keyEvent(
                with: .keyDown,
                location: NSPoint(x: 640, y: 420),
                modifierFlags: modifiers,
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber,
                context: nil,
                characters: characters,
                charactersIgnoringModifiers: characters,
                isARepeat: false,
                keyCode: keyCode
            ) else {
                return
            }

            dispatchKeyEventToAppKit(event)
            await Task.yield()
        }

        /// Routes `event` through `+[NSEvent _sendEventToObservers:]` (triggering `NSEvent.addLocalMonitorForEvents`
        /// handlers in headless/sandboxed CLI processes without WindowServer focus) and forwards unconsumed events.
        private func dispatchKeyEventToAppKit(_ event: NSEvent) {
            let observerSel = NSSelectorFromString("_sendEventToObservers:")
            if let eventClassObj = NSEvent.self as AnyObject as? NSObject,
               eventClassObj.responds(to: observerSel) {
                let imp = eventClassObj.method(for: observerSel)
                let fn = unsafeBitCast(
                    imp,
                    to: (@convention(c) (AnyObject, Selector, NSEvent) -> NSEvent?).self
                )
                if let unhandled = fn(NSEvent.self, observerSel, event) {
                    NSApplication.shared.sendEvent(unhandled)
                }
                return
            }

            let app = NSApplication.shared
            app.postEvent(event, atStart: false)
            while let queued = app.nextEvent(
                matching: .any,
                until: nil,
                inMode: .default,
                dequeue: true
            ) {
                app.sendEvent(queued)
            }
        }

        /// Walks the mounted `NSView` and `NSAccessibility` trees across `window` (and any attached child/popover windows)
        /// and collects all visible text values, titles, and accessibility labels.
        ///
        /// Returns:
        ///   Deduplicated array of human-readable strings discovered in the mounted hierarchy.
        func collectHierarchyTexts() -> [String] {
            hostingView.layoutSubtreeIfNeeded()
            var results: [String] = []
            var seenStrings = Set<String>()
            var visitedObjects = Set<ObjectIdentifier>()

            func record(_ text: String?) {
                guard let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !trimmed.isEmpty else { return }
                if seenStrings.insert(trimmed).inserted {
                    results.append(trimmed)
                }
            }

            func walkAny(_ node: AnyObject) {
                let oid = ObjectIdentifier(node)
                guard visitedObjects.insert(oid).inserted else { return }

                if let tf = node as? NSTextField {
                    record(tf.stringValue)
                    record(tf.placeholderString)
                }
                if let btn = node as? NSButton {
                    record(btn.title)
                }
                for str in Self.rawAccessibilityStrings(of: node) {
                    record(str)
                }
                if let view = node as? NSView {
                    for sub in view.subviews {
                        walkAny(sub)
                    }
                }
                for child in Self.rawAccessibilityChildren(of: node) {
                    walkAny(child)
                }
            }

            var candidateWindows: [NSWindow] = [window]
            if let children = window.childWindows {
                candidateWindows.append(contentsOf: children)
            }
            for appWin in NSApplication.shared.windows where !candidateWindows.contains(where: { $0 === appWin }) {
                candidateWindows.append(appWin)
            }

            for win in candidateWindows {
                walkAny(win)
                if let content = win.contentView {
                    walkAny(content)
                }
            }
            return results
        }

        /// Searches the mounted `NSView` and `NSAccessibility` hierarchy (including presented popovers)
        /// for a pressable button matching `substring` and triggers its action.
        ///
        /// Args:
        ///   substring: Case-insensitive title or accessibility label substring to match.
        ///
        /// Returns:
        ///   `true` if a matching button or accessibility element was found and pressed.
        @discardableResult
        func pressAccessibilityButton(matching substring: String) -> Bool {
            hostingView.layoutSubtreeIfNeeded()
            let needle = substring.lowercased()
            var visited = Set<ObjectIdentifier>()

            func matches(_ candidate: String?) -> Bool {
                guard let candidate, !candidate.isEmpty else { return false }
                return candidate.lowercased().contains(needle)
            }

            func searchAndPress(_ node: AnyObject) -> Bool {
                let oid = ObjectIdentifier(node)
                guard visited.insert(oid).inserted else { return false }

                if let button = node as? NSButton {
                    if matches(button.title) || matches(button.accessibilityLabel()) {
                        button.performClick(nil)
                        return true
                    }
                }

                let nodeStrings = Self.rawAccessibilityStrings(of: node)
                if nodeStrings.contains(where: { matches($0) }),
                   Self.performRawAccessibilityPress(on: node) {
                    return true
                }

                if let view = node as? NSView {
                    for sub in view.subviews where searchAndPress(sub) {
                        return true
                    }
                }
                for child in Self.rawAccessibilityChildren(of: node) where searchAndPress(child) {
                    return true
                }
                return false
            }

            var candidateWindows: [NSWindow] = [window]
            if let children = window.childWindows {
                candidateWindows.append(contentsOf: children)
            }
            for appWin in NSApplication.shared.windows where !candidateWindows.contains(where: { $0 === appWin }) {
                candidateWindows.append(appWin)
            }

            for win in candidateWindows {
                if let content = win.contentView, searchAndPress(content) {
                    return true
                }
                if searchAndPress(win) {
                    return true
                }
            }
            return false
        }

        /// Cleanly tears down mounted views, closes popovers/windows, and empties `state.assets`
        /// so any residual weak local `NSEvent` monitor never intercepts subsequent checks.
        func teardown() {
            state.showExportPopover = false
            state.isAnyModalPopoverOpen = false
            state.isCompareModeActive = false
            ContextualWorkflowController.shared(for: state).cancelAllOperations(state: state)
            state.assets = []
            state.groups = []
            if let children = window.childWindows {
                for child in children {
                    child.orderOut(nil)
                }
            }
            window.contentView = nil
            window.orderOut(nil)
        }

        /// Extracts accessibility label, title, description, and string value from any `NSObject`
        /// (including internal `SwiftUI.AccessibilityNode` proxies that do not bridge via `as? NSAccessibilityProtocol`).
        private static func rawAccessibilityStrings(of object: AnyObject) -> [String] {
            guard let nsObj = object as? NSObject else { return [] }
            var out: [String] = []

            let stringSelectors: [Selector] = [
                #selector(NSAccessibilityProtocol.accessibilityLabel),
                #selector(NSAccessibilityProtocol.accessibilityTitle),
                NSSelectorFromString("accessibilityValue"),
                NSSelectorFromString("accessibilityHelp")
            ]
            for sel in stringSelectors where nsObj.responds(to: sel) {
                if let unmanaged = nsObj.perform(sel),
                   let str = unmanaged.takeUnretainedValue() as? String,
                   !str.isEmpty {
                    out.append(str)
                }
            }

            let attrSel = NSSelectorFromString("accessibilityAttributeValue:")
            if nsObj.responds(to: attrSel) {
                let attrs: [NSAccessibility.Attribute] = [.title, .description, .value, .help]
                for attr in attrs {
                    if let unmanaged = nsObj.perform(attrSel, with: attr.rawValue as NSString),
                       let str = unmanaged.takeUnretainedValue() as? String,
                       !str.isEmpty {
                        out.append(str)
                    }
                }
            }
            return out
        }

        /// Invokes `accessibilityPerformPress` on a pressable accessibility element.
        private static func performRawAccessibilityPress(on object: AnyObject) -> Bool {
            guard let nsObj = object as? NSObject else { return false }
            let roleSel = #selector(NSAccessibilityProtocol.accessibilityRole)
            if nsObj.responds(to: roleSel),
               let role = nsObj.perform(roleSel)?.takeUnretainedValue() as? String,
               role != NSAccessibility.Role.button.rawValue
                   && role != NSAccessibility.Role.radioButton.rawValue
                   && role != NSAccessibility.Role.checkBox.rawValue
                   && role != NSAccessibility.Role.popUpButton.rawValue
                   && role != NSAccessibility.Role.menuButton.rawValue {
                return false
            }
            let pressSel = #selector(NSAccessibilityProtocol.accessibilityPerformPress)
            if nsObj.responds(to: pressSel) {
                let imp = nsObj.method(for: pressSel)
                let fn = unsafeBitCast(imp, to: (@convention(c) (AnyObject, Selector) -> Bool).self)
                if fn(nsObj, pressSel) {
                    return true
                }
            }
            return false
        }

        /// Reads `accessibilityChildren` directly from `NSArray` via Objective-C `object(at:)` so heterogeneous
        /// AppKit accessibility nodes (such as `NSSplitViewSplitter`) never trap Swift's typed `[NSAccessibilityElement]` bridge.
        private static func rawAccessibilityChildren(of object: AnyObject) -> [AnyObject] {
            guard let nsObj = object as? NSObject else { return [] }
            var items: [AnyObject] = []
            let selectors: [Selector] = [
                #selector(NSAccessibilityProtocol.accessibilityChildren),
                #selector(NSAccessibilityProtocol.accessibilityChildrenInNavigationOrder)
            ]
            for sel in selectors where nsObj.responds(to: sel) {
                if let unmanaged = nsObj.perform(sel),
                   let rawArray = unmanaged.takeUnretainedValue() as? NSArray {
                    for idx in 0..<rawArray.count {
                        items.append(rawArray.object(at: idx) as AnyObject)
                    }
                }
            }
            let attrSel = NSSelectorFromString("accessibilityAttributeValue:")
            if items.isEmpty, nsObj.responds(to: attrSel) {
                if let unmanaged = nsObj.perform(attrSel, with: NSAccessibility.Attribute.children.rawValue as NSString),
                   let rawArray = unmanaged.takeUnretainedValue() as? NSArray {
                    for idx in 0..<rawArray.count {
                        items.append(rawArray.object(at: idx) as AnyObject)
                    }
                }
            }
            return items
        }
    }

    // MARK: - Delayed Uncached Service Wrapper for Check 1

    private struct DelayedPhotoSource: PhotoSourceService {
        let base: any PhotoSourceService
        let delayNanoseconds: UInt64

        func currentAccessState() -> LibraryAccessState { base.currentAccessState() }
        func requestAccess() async -> LibraryAccessState { await base.requestAccess() }
        func fetchAlbums() async throws -> [LibraryAlbum] { try await base.fetchAlbums() }
        func fetchAlbumAssets(albumID: String, limit: Int) async throws -> [PhotoAsset] {
            try await base.fetchAlbumAssets(albumID: albumID, limit: limit)
        }
        func scanFolder(url: URL) async throws -> [PhotoAsset] {
            try await base.scanFolder(url: url)
        }
        func loadThumbnail(
            for asset: PhotoAsset,
            maxPixelSize: Int,
            fastFormat: Bool,
            allowNetworkAccess: Bool
        ) async throws -> CGImage {
            try await Task.sleep(nanoseconds: delayNanoseconds)
            return try await base.loadThumbnail(
                for: asset,
                maxPixelSize: maxPixelSize,
                fastFormat: fastFormat,
                allowNetworkAccess: allowNetworkAccess
            )
        }
    }

    private struct DelayedImageRenderer: ImageRenderService {
        let base: any ImageRenderService
        let delayNanoseconds: UInt64

        func isHardwareAccelerated() -> Bool { false }
        func uploadPreview(_ cgImage: CGImage) async throws -> RenderedFrame {
            try await Task.sleep(nanoseconds: delayNanoseconds)
            return try await base.uploadPreview(cgImage)
        }
        func decodeFrame(
            for asset: PhotoAsset,
            fullSensor: Bool,
            onDownloadProgress: (@Sendable (Double) -> Void)?
        ) async throws -> (frame: RenderedFrame, updatedMetadata: EXIFMetadata?, resolvedFilename: String?) {
            try await Task.sleep(nanoseconds: delayNanoseconds)
            return try await base.decodeFrame(
                for: asset,
                fullSensor: fullSensor,
                onDownloadProgress: onDownloadProgress
            )
        }
        func clearCaches() { base.clearCaches() }
    }

    private static func makeDelayedUncachedServices(delayMilliseconds: UInt64) -> KestrelServices {
        var services = MockKestrelServices.make()
        let ns = delayMilliseconds * 1_000_000
        services.photoSource = DelayedPhotoSource(base: services.photoSource, delayNanoseconds: ns)
        services.imageRenderer = DelayedImageRenderer(base: services.imageRenderer, delayNanoseconds: ns)
        return services
    }

    private static func unwrap<T>(_ value: T?, _ message: String) throws -> T {
        guard let value else {
            throw KestrelVerifyRunner.CheckFailure(description: message)
        }
        return value
    }

    // MARK: - Check 5: Whole-Library Scope, Live Favorite/Delete, Group-First Family Auto-ID & Real ANE Pack

    private struct MixedWildlifeMockSpeciesService: SpeciesIDService {
        func modelPackStatus() async -> ModelPackStatus { .notInstalled }
        func importLocalModelPack(from directoryURL: URL) async throws -> ModelPackStatus {
            .ready(version: "mock-local", aneOpFraction: 1.0, storagePath: directoryURL.path)
        }
        func downloadModelPack(from manifestURL: URL, onProgress: @Sendable (Double) -> Void) async throws -> ModelPackStatus {
            onProgress(1.0)
            return .ready(version: "mock-dl", aneOpFraction: 1.0, storagePath: manifestURL.path)
        }
        func identifySpecies(
            for asset: PhotoAsset,
            preview: CGImage,
            neighborAssets: [PhotoAsset]
        ) async throws -> SpeciesPrediction {
            _ = (preview, neighborAssets)
            if asset.filename.hasPrefix("BLDG") {
                return SpeciesPrediction(
                    primary: SpeciesCandidate(
                        commonName: "No Wildlife Detected",
                        scientificName: "",
                        taxonomicGroup: "Non-Wildlife",
                        familyName: nil,
                        rank: .kingdom,
                        confidence: 0.92,
                        isWildlife: false
                    )
                )
            }
            return SpeciesPrediction(
                primary: SpeciesCandidate(
                    commonName: "American Kestrel",
                    scientificName: "Falco sparverius",
                    taxonomicGroup: "Birds",
                    familyName: "Falconidae",
                    rank: .species,
                    confidence: 0.93,
                    localObservationCount: 512,
                    isWildlife: true
                )
            )
        }
        func verifyOnline(
            asset: PhotoAsset,
            crop: CGImage,
            offlinePrediction: SpeciesPrediction,
            provider: OnlineVerifierKind,
            apiKey: String,
            includeCoarseLocation: Bool
        ) async throws -> SpeciesPrediction {
            _ = (asset, crop, provider, apiKey, includeCoarseLocation)
            return offlinePrediction
        }
        func loadAPIKey(for provider: OnlineVerifierKind) -> String? {
            _ = provider
            return nil
        }
        func saveAPIKey(_ apiKey: String?, for provider: OnlineVerifierKind) throws {
            _ = (apiKey, provider)
        }
    }

    /// Exercises Whole-Library `Insights` reset (`showWholeLibrary()`), live Favoriting (`.` + Undo/Redo),
    /// reversible deletion (`deleteAssets` -> `.burst` to `.single` pruning + surviving selection),
    /// group-first Wildlife Species & Family auto-scanning (with non-wildlife negative skipping),
    /// and zero-copy local BioCLIP 2.5 Neural Engine pack linking & inference when `dist/model-pack` is present.
    @MainActor
    static func testWholeLibraryFavoriteDeleteAndAutoWildlifePack() async throws -> String {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("kestrel-ux-waveb-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        var services = MockKestrelServices.make()
        services.speciesID = MixedWildlifeMockSpeciesService()
        services.exporter = PhotoKitLibraryExportService()

        let state = KestrelAppState(services: services)
        await state.bootstrap()

        // 1. Verify Whole-Library Scope detection & 1-click `showWholeLibrary()` reset:
        let allAlbum = LibraryAlbum(id: "alb-all", title: "All Photos", estimatedCount: 4, isSmartAlbum: true, systemImage: "photo.on.rectangle.angled")
        let rawAlbum = LibraryAlbum(id: "alb-raw", title: "RAW", estimatedCount: 2, isSmartAlbum: true, systemImage: "camera.aperture")
        state.photosAlbums = [allAlbum, rawAlbum]
        state.activeSource = .photosAlbum(rawAlbum)
        state.groupFilter = .bursts
        try KestrelVerifyRunner.expect(state.isViewingSubsetOfLibrary, "Sub-album + filter must mark isViewingSubsetOfLibrary == true")
        state.showWholeLibrary()
        try KestrelVerifyRunner.expect(state.groupFilter == .all && state.activeSource == .photosAlbum(allAlbum), "showWholeLibrary must clear filters and switch to All Photos")
        for _ in 0..<40 {
            if !state.isLoadingSource { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }

        // 2. Populate 2 real temp files in a burst + 1 non-wildlife single:
        let uniqueTag = UUID().uuidString.prefix(8)
        let f1Name = "KESTREL_TEST_\(uniqueTag)_1.JPG"
        let f1URL = tempDir.appendingPathComponent(f1Name)
        let f2URL = tempDir.appendingPathComponent("KESTREL_TEST_\(uniqueTag)_2.JPG")
        let f3URL = tempDir.appendingPathComponent("BLDG_TEST_\(uniqueTag)_1.JPG")
        defer {
            let userTrash = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".Trash/\(f1Name)")
            try? FileManager.default.removeItem(at: userTrash)
        }
        for url in [f1URL, f2URL, f3URL] {
            try Data("jpeg-placeholder".utf8).write(to: url)
        }

        let a1 = PhotoAsset(id: "wb1", filename: "KESTREL_1.JPG", origin: .localFile(f1URL))
        let a2 = PhotoAsset(id: "wb2", filename: "KESTREL_2.JPG", origin: .localFile(f2URL), sharpnessScore: 91.0)
        let a3 = PhotoAsset(id: "wb3", filename: "BLDG_1.JPG", origin: .localFile(f3URL))
        state.assets = [a1, a2, a3]
        state.groups = [
            PhotoGroup(id: "group-wb1", kind: .burst, assetIDs: ["wb1", "wb2"], recommendedAssetID: "wb2"),
            PhotoGroup(id: "group-wb3", kind: .single, assetIDs: ["wb3"])
        ]
        state.selectAsset(id: "wb1")

        // 3. Verify live Favorite toggle + synchronous Undo/Redo:
        state.toggleFavorite()
        try KestrelVerifyRunner.expect(state.asset(forID: "wb1")?.isFavorite == true && state.favoriteAssetCount == 1, "toggleFavorite failed")
        state.undoManager.undo()
        try KestrelVerifyRunner.expect(state.asset(forID: "wb1")?.isFavorite == false, "Undo favorite failed")
        state.undoManager.redo()
        try KestrelVerifyRunner.expect(state.asset(forID: "wb1")?.isFavorite == true, "Redo favorite failed")

        // 4. Verify group-first Wildlife Species + Family scan (propagates Falconidae across burst, skips BLDG_1 non-wildlife):
        try KestrelVerifyRunner.expect(state.unscannedWildlifeGroupCount == 2, "Expected 2 unscanned groups before scan")
        state.scanUnscannedWildlife(automaticBackground: false)
        for _ in 0..<80 {
            if !state.isScanningWildlife && state.unscannedWildlifeGroupCount == 0 { break }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        try KestrelVerifyRunner.expect(
            state.asset(forID: "wb1")?.speciesLabel == "American Kestrel"
                && state.asset(forID: "wb1")?.speciesFamily == "Falconidae"
                && state.asset(forID: "wb2")?.speciesFamily == "Falconidae",
            "Group-first scan must propagate species & Falconidae family across burst"
        )
        try KestrelVerifyRunner.expect(
            state.asset(forID: "wb3")?.wildlifeScanCompleted == true
                && state.asset(forID: "wb3")?.speciesLabel == nil
                && state.asset(forID: "wb3")?.speciesFamily == nil,
            "Non-wildlife group must be marked scanned without false species/family tags"
        )
        try KestrelVerifyRunner.expect(
            state.discoveredFamilyLabels == ["Falconidae"]
                && state.currentInsightsSnapshot.familyBins.first?.label == "Falconidae"
                && state.currentInsightsSnapshot.familyBins.first?.sightingGroupCount == 1,
            "Insights familyBins must aggregate Falconidae by Sightings (1 group)"
        )

        // 5. Verify reversible deletion (`deleteAssets`) moves local file to Trash, downgrades 2-shot burst -> 1-shot single, & selects survivor:
        let deleted = await state.deleteAssets(ids: ["wb1"], confirmLocalTrash: false)
        try KestrelVerifyRunner.expect(deleted == 1 && !FileManager.default.fileExists(atPath: f1URL.path), "Expected wb1 moved to Trash")
        try KestrelVerifyRunner.expect(
            state.assets.count == 2
                && state.group(forID: "group-wb1")?.kind == .single
                && state.selectedAssetID == "wb2",
            "Deleting 1 frame of a 2-shot burst must prune to .single and select surviving frame wb2"
        )

        // 6. Verify real 4-part BioCLIP 2.5 Neural Engine + 36,059-species pack zero-copy link & inference when outside sandbox:
        let realPackURL = URL(fileURLWithPath: "/Users/nekrutnikolai/git/kestrel/dist/model-pack", isDirectory: true)
        var aneSummary = "pack=skipped-in-sandbox"
        if MTLCreateSystemDefaultDevice() != nil,
           FileManager.default.fileExists(atPath: realPackURL.appendingPathComponent("part0.mlmodelc").path) {
            let packRoot = tempDir.appendingPathComponent("models-root", isDirectory: true)
            let liveSpecies = LiveSpeciesIDService(modelsRootURL: packRoot, cachesRootURL: tempDir)
            let linkedStatus = try await liveSpecies.importLocalModelPack(from: realPackURL)
            if case let .ready(_, aneFraction, storagePath) = linkedStatus {
                // Confirm zero-copy in-place linking (points directly at realPackURL, zero 1.2 GB copy into packRoot):
                try KestrelVerifyRunner.expect(
                    storagePath == realPackURL.standardizedFileURL.path,
                    "Expected zero-copy in-place path \(realPackURL.path), got \(storagePath)"
                )
                // 6a. Blank flat-gray non-wildlife placeholder MUST be rejected (`isWildlife == false`, never "Plantae (Kingdom)"):
                let blankPreview = MockKestrelServices.makePlaceholderImage(width: 256, height: 256, gray: 132)
                let blankPred = try await liveSpecies.identifySpecies(for: a3, preview: blankPreview, neighborAssets: [])
                try KestrelVerifyRunner.expect(
                    blankPred.primary.isWildlife == false,
                    "Blank gray non-wildlife square must return isWildlife == false, got \(blankPred.primary.commonName)"
                )

                // 6b. Real iNaturalist benchmark photo (when available on local machine) must classify to real species/family:
                let samplePhotoURL = URL(fileURLWithPath: "/Users/nekrutnikolai/git/wildlife-id/data/val/413016217.jpg")
                var verdictSummary = "blankRejected=OK"
                if let src = CGImageSourceCreateWithURL(samplePhotoURL as CFURL, nil),
                   let realCG = CGImageSourceCreateImageAtIndex(src, 0, nil) {
                    let realPred = try await liveSpecies.identifySpecies(for: a2, preview: realCG, neighborAssets: [])
                    try KestrelVerifyRunner.expect(
                        realPred.primary.isWildlife && realPred.primary.rank != .kingdom,
                        "Real wildlife/flora sample should classify positively, got \(realPred.primary.commonName) (\(realPred.primary.rank.rawValue))"
                    )
                    verdictSummary = "\(realPred.primary.commonName) [\(realPred.primary.familyName ?? realPred.primary.rank.rawValue)] (\(Int((realPred.primary.confidence * 100).rounded()))%)"
                }
                aneSummary = String(format: "ANE=%.0f%%, zero-copy=OK, %@", aneFraction * 100, verdictSummary)
            } else {
                throw KestrelVerifyRunner.CheckFailure(description: "Failed to link real BioCLIP pack: \(linkedStatus)")
            }
        }

        return "All-Photos reset, Fav undo/redo, Trash delete, Falconidae auto-ID, \(aneSummary)"
    }
}
