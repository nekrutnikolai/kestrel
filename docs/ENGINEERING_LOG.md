# Kestrel Engineering Log — Observations, Audits & Fixes

> **Living Repository Log:** This document tracks every real-world user observation (`[User Observed]`), forensic agent audit (`[Agent Audit]`), root-cause diagnosis, and verified architectural fix across Kestrel's development—aligned with [Apple's Human Interface Guidelines](https://developer.apple.com/design/human-interface-guidelines).
>
> **Maintenance Rule:** Every bug fix, UX refinement, performance optimization, or audit remediation landed in Kestrel must add or update an entry here stating **What Was Noticed**, **Root Cause**, **How It Was Fixed (Files & Algorithms)**, and **Verification**.

---

## Sprint 12 (2026-12-31) — 18.18 GB Unified Memory Audit, Burst Refinement Integrity, Top-Bar Decluttering & Pro Metal Merges

### 12.1 `18.18 GB` (`19.6 GB` Peak) Unified Memory Growth & `Kestrel (Not Responding)` After ~13 Minutes Sorting 3,850 RAWs
- **Source:** `[User Observed]` (macOS Force Quit dialog showing `Kestrel (Not Responding) · 18.18 GB` while sorting a 3,850-photo / 1,770-group Fujifilm X-T5 40 MP `.RAF` + Canon EOS 7D Mark II 20.2 MP `.CR2` Apple Photos library) + `[Agent Audit]` (`/usr/bin/sample` stack inspection + full 6-target byte-level forensic audit).
- **Root Cause:** `/usr/bin/sample` proved the main thread was not deadlocked (`mach_msg2_trap` idle in `CFRunLoop`); instead, six compounding retention mechanisms accumulated `18.18 GB` of dirty Unified Memory while `DispatchSource.makeMemoryPressureSource` never fired until system-wide macOS swap saturated:
  1. **Undrained Swift Concurrency Cooperative-Thread Autorelease Pools (`5.8–8.4 GB`):** Swift's cooperative worker pthreads do not drain Objective-C `NSAutoreleasePool`s between iterations across `11,000+` `CIRAWFilter`/`CIContext`, Vision (`VNInstanceMaskObservation.generateMaskedImage` `IOSurface`/`CVPixelBuffer`s, `VNFeaturePrint`, `VNTranslationalImageRegistration`), and 4-part Core ML `BioCLIP` `MLModel.prediction` calls—compounded by `groupRefinementTask` decoding all `2,600` multi-frame `384 px` burst thumbnails twice (`classifyGroups` + `rankBursts`).
  2. **`PHCachingImageManager` Used for All One-Shot Requests + `PHImageRequestOptions` Pointer-Identity `isEqual:` Mismatch (`2.6–3.8 GB`):** `PHImageRequestOptions` does not override `-[NSObject isEqual:]`, so passing a newly allocated `PHImageRequestOptions` to `stopCachingImages` failed to evict `PHImageCache` entries; `allowsCachingHighQualityImages = true` cached one-shot loads indefinitely; `loadOpticalMetadata` fell back to `requestImageDataAndOrientation` (loading entire 50–80 MB RAW `Data` blobs 8-way concurrently); all 3,850 `PHAsset`s stayed retained in `assetCache`; and native 32-bit `NSImage` thumbnails pinned PhotoKit `IOSurface` backing pages.
  3. **`ImageIO` (`CGImageSource`) Default Bitmap Caching (`1.8–3.1 GB`):** Omitting `kCGImageSourceShouldCache: false` caused `IIOImageCache` to retain decoded 40 MP (`159.3 MB`) and 20 MP (`79.9 MB`) embedded RAW JPEGs inside `CGImageSource`.
  4. **Metal GPU & Concurrent 40 MP X-Trans `CIRAWFilter` Working Sets (`2.3–3.4 GB`):** `1.02 GB` `TextureCache` + out-of-cache `425 MB` `#full` `activeFrame` retained across `Loupe → Gallery` transitions + 2 concurrent 40 MP X-Trans `CIRAWFilter` demosaic graphs (`2 × ~550 MB`) + `CIImage` retaining `CIRAWFilter` during mipmap generation.
  5. **`UndoManager` Unlimited Full-Library Snapshots (`1.35–1.85 GB` + Direct `@MainActor` Hang Trigger):** `undoManager.levelsOfUndo == 0` copied all `3,850` `PhotoAsset`s + `1,770` `PhotoGroup`s (`~1.85 MB` + `~80,000` ARC operations) on every `⌫` / `⌥⌫` (`Keep Only This`). Once swap pressure hit, touching snapshot pages on `@MainActor` stalled the main `CFRunLoop` past WindowServer's 5-second hang threshold.
  6. **Computational Merge Multi-Buffer Lifetimes (`+1.2–3.5 GB` Merge Peak):** `MetalPanoramaService` retained `decodedImages` (`895 MB`) and raw `rendered.rgba16` (`768 MB`) through Stage 7, while `MetalFocusStackService` held pyramid textures (`1.22 GB`) during Stage 5 16-bit readback.
- **How We Fixed It:**
  - Wrapped `CIRAWFilter`/`CIContext`, `PhotosLibraryService` bitmap/header loops, `VisionAnalyzer`, `FrameSignalExtractor`, `SpeciesCropExtractor` (`parseForegroundBoxes` per-instance `CVPixelBuffer` loop), and `BioCLIPNeuralEngineEncoder` 4-part Core ML steps in explicit `autoreleasepool { ... }` blocks + unconditional `ciContext.clearCaches()`, and deduplicated `groupRefinementTask` burst thumbnails via a chunk-scoped `384 px` `fastFormat` cache.
  - Routed all one-shot PhotoKit requests through `PHImageManager.default()`, isolated `PHCachingImageManager` (`allowsCachingHighQualityImages = false`, 12-item window) with retained `(PHAsset, PHImageRequestOptions)` references and `stopCachingImagesForAllAssets()`, removed the 60 MB full-RAW `Data` EXIF fallback, capped `assetCache` to 256 `PHAsset`s, forced standalone heap bitmaps for `<= 640 px` thumbnails, capped `/tmp` APFS RAW clones at 4, and added startup stale `/tmp/kestrel-*` cleanup (`PhotosLibraryService.swift`).
  - Added `kCGImageSourceShouldCache: false` across `EXIFExtractor.swift`, `RAWDecoder.swift`, and `MetalPanoramaService.swift`.
  - Lowered `TextureCache` default cap to `512 MB` with `trim(toBytes:)`, serialized `DemosaicConcurrencyGate(maxConcurrent: 1)`, released `CIImage`/`CIRAWFilter` before mipmaps, and freed `activeFrame` + trimmed GPU cache to `128 MB` when leaving `.loupe`.
  - Set `undoManager.levelsOfUndo = 32`, cleared `removeAllActions()` on source switch, and replaced `StagedDeletionSnapshot` (`1.85 MB` `O(N)`) with `StagedDeletionDeltaUndo` (`~1.5 KB` `O(k)` delta storing only deleted `(index, PhotoAsset)` items and mutated `PhotoGroup`s).
  - Released Panorama `decodedImages` / `rendered.rgba16` and Focus Stack pyramid buffers immediately before final 16-bit `CGImage` packaging, unified merged-master caching to 2 total masters, added `LiveSpeciesIDService.purgeIdleRuntime()`, and built **`UnifiedMemoryWatchdog`** (`Sources/KestrelCore/System/UnifiedMemoryWatchdog.swift`) polling Mach `TASK_VM_INFO` `phys_footprint` (`1.6 GiB` soft trim / `2.2 GiB` hard purge + background-loop backpressure + `malloc_zone_pressure_relief`).
- **Verification:** Check #20K in `KestrelVerify` verifies `TASK_VM_INFO` `phys_footprint`, `levelsOfUndo == 32`, `StagedDeletionDeltaUndo` `Ctrl+Z` / `Ctrl+Y` fidelity, `Loupe → Gallery` `activeFrame` release, and `handleMemoryWatchdogPressure(.elevated)`.

### 12.2 `Burst · 13 frames` Reappearing After `Keep Only This` (`⌥⌫`)
- **Source:** `[User Observed]` (After clicking `Keep Only This` in Loupe on a 13-frame burst, the HUD still/again showed `Burst · 13 frames`) + `[Agent Audit]` (`AppState.swift` concurrency trace).
- **Root Cause:** `groupRefinementTask` sliced `initialAssets` by static `Range<Int>` indices captured at album open, maintained a private `groupsByChunk` shadow copy, and executed a wholesale `self.groups = groupsByChunk.flatMap { $0 }` overwrite every few chunks—wiping out in-flight user mutations (`Keep Only This`, `Delete`, `Split`, `Merge`, `Not a Pano`) and resurrecting staged-deleted ghost `assetIDs`.
- **How We Fixed It:** Refactored `groupRefinementTask` (`Sources/KestrelUI/AppState.swift`) to capture immutable `[String]` `RefinementEpisode` IDs, track `userLockedGroupAssetIDs` across all user group/cull mutations, resolve only currently live unmutated assets on `@MainActor`, splice refined groups back surgically without touching other episodes, and enforce `sanitizeGroupsAgainstLiveAssets(&groups)` (stripping missing/staged IDs and normalizing 1-frame groups to `.single`). Post-cull navigation stays on the kept winner in `All` and auto-advances when filtered out (e.g., `Bursts`).
- **Verification:** Check #20J in `KestrelUIExperienceChecks.swift` simulates an in-flight background `groupRefinementTask` racing directly against `keepOnlyAssetInActiveGroup` (`Keep Only This`), proving zero ghost resurrection and `.single` normalization.

### 12.3 Crowded macOS Top Toolbar & Clipped Search Placeholder
- **Source:** `[User Observed]` (Screenshot showing 14 competing toolbar controls, `5 Picked · 3850 Photos · 1770 Groups` subtitle bloat, separate Trash & Scan pills, off-center `Gallery | Loupe | Insights`, and clipped `"Search birds, plants, species..."` placeholder).
- **How We Fixed It:** Redesigned `KestrelRootView.swift` & `AppState.swift` per macOS Tahoe HIG:
  - Moved `Staged Trash` (with badge, `Empty…`, and `Restore` popover) into Sidebar `Media Groups` below `Rejected`, and moved `Open Folder…` to a `+` button in the Sidebar `Folders` section header.
  - Simplified `windowSubtitle` to `"3850 Photos · 1770 Groups"` and removed toolbar `[•]` Focus Peaking (`F`) and `[🔍+]` Zoom (`Space`/`Z`) buttons so **`Gallery | Loupe | Insights`** sits dead-center.
  - Unified Wildlife Scan and Background Focus Stack / Panorama Merges into a single compact **`UnifiedActivityToolbarView`** (`✨` idle; circular progress ring + status + unified `Background Activity` popover when active) beside an isolated, unclipped `175 pt` `"Search…"` field.

### 12.4 Industry Computational Photography Study, Metal Focus Stack Pro (`Natural | Detailed`) & Panorama `Result | Alignment` Viewer
- **Source:** `[User Observed]` + `[Agent Audit]` (`docs/COMPUTATIONAL_PHOTOGRAPHY_RESEARCH.md` comparing Hugin/`enblend`/`enfuse`, Lightroom, Helicon Focus, Zerene Stacker, and `PetteriAimonen/focus-stack`).
- **Decision & Fix:**
  - Rejected bundling `GPL-2.0` Hugin/`enfuse` (App Store/redistribution incompatibility + 15–30 GB temp TIFF I/O) and `focus-stack` CLI (`+100 MB` OpenCV bloat, no native RAW decode), and skipped `"Open Group in…"` per user decision.
  - Upgraded **`MetalFocusStackService`** (`Sources/KestrelCompute/FocusStack/*`) with extended-linear Display P3 fusion, per-channel RGB photometrics, order-symmetric running-max accumulation, automatic MAD bokeh noise-floor gating, bilateral edge-stopping energy blur, `1280 px` 2-stage 6-DOF affine alignment, and a 2-mode **`Natural` (Guided-Filter Depth Map) | `Detailed` (Linear Pyramid)** HUD picker.
  - Upgraded **`MetalPanoramaService`** (`Sources/KestrelCompute/Panorama/*`) with end-to-end 16-bit Display P3 (`.rgba16Unorm`) rendering, `CIRAWFilter.isLensCorrectionEnabled`, APS-C/MFT/portrait 35 mm–equivalent focal-length resolution (`EXIFMetadata.resolved35mmFocalLengthMM`), 3D $SO(3)$ spherical rotation bundle adjustment + Brown & Lowe horizon wave straightening, joint radial vignetting compensation $V(r) = 1 + c_1 r^2 + c_2 r^4$, Dinic 2D Graph-Cut seams, Catmull-Rom bicubic GPU warp, a **`Warp` (`0–100%` Boundary Warp)** slider, and an interactive 120 Hz **`Result | Alignment`** diagnostic canvas (`PanoramaAlignmentMapRenderer.swift`) visualizing warped camera footprints, Graph-Cut seams, and matched RANSAC feature keypoints.

### 12.5 Focus-Stack Alignment Bokeh-Zoom ZNCC Gate & Coarse-Octave Energy Halo Prevention
- **Source:** `[Agent Audit]` (Caught by `KestrelVerify` Check #11 `testMetalFocusStacking`: fused sharpness scored `36,318` vs `21,115` single-slice instead of `~56,000+`).
- **Root Cause:** By Jensen's inequality ($E[|X - E[Y]|] < E[|X - Y|]$), the new 6-DOF affine stage (`refineAffineStep` in `FocusStackAlignment.swift`) could lower raw truncated-L1 residual on sparse-overlap brackets by zooming (`sx = 0.85, tx = +28`) into featureless out-of-focus background (`ZNCC ≈ 0`), cropping sharp peripheral focal planes out of the canvas. Additionally, re-applying the 9-tap (`±4 px`) bilateral energy smoother across coarse pyramid octaves `l = 1..6` widened its effective blur footprint to `±32..256` sensor pixels.
- **How We Fixed It:** Added a zero-mean normalized cross-correlation (`evaluateZNCC >= 0.15` and non-degrading over identity) structural gate plus an explicit `0.16` off-canvas coverage-loss penalty in `FocusStackAligner`, and confined the 9-tap bilateral energy smoother strictly to Level 0 (`l == 0`) in both `MetalFocusStackService.swift` and `FocusStackCPUFallback.swift`.

---

## Sprint 11 (`ee5077d`, 2026-12-31) — Zero-Popup Staged Apple Photos Trash, Cursor-Anchored Zoom & Zero-Copy APFS RAW Staging

### 11.1 Repetitive macOS `"Allow Kestrel to delete N photos?"` TCC Confirmation Popups
- **Source:** `[User Observed]` (macOS PhotoKit enforced a modal TCC confirmation dialog on every single `⌫` or `Keep Only This` burst cull).
- **Root Cause:** Apple's `PHAssetChangeRequest.deleteAssets` triggers an un-bypassable out-of-process macOS TCC prompt per transaction.
- **How We Fixed It:** Built **Staged Apple Photos Deletion** (`staged_photo_deletions` SQLite table in `SidecarCatalog.swift` + `AppState.swift`): pressing `⌫` or `⌥⌫` hides photos in `< 1 ms` with **zero popups**, supports instant multi-step **`Ctrl+Z` (`⌃Z`) / `⌘Z` Undo** and **`Ctrl+Y` (`⌃Y`) / `⇧⌘Z` Redo**, persists across restarts, commits all staged deletions in **one single macOS confirmation (`⇧⌘⌫` / Empty Staged Trash)**, and prompts cleanly on **`⌘Q`** quit.
- **Audit Bug Caught & Fixed Before Push:** `[Agent Audit]` Check #19 revealed `Ctrl+Z` sends ASCII `0x1A` (`keyCode == 6`) rather than `"z"`, and an uncancelled test `NSEvent` key monitor could intercept subsequent harness events; added explicit `0x1A`/`0x19` key handling and deterministic `cancelAllBackgroundTasks()` teardown.

### 11.2 Pinch-to-Zoom Zooming Into Frame Center Instead of Mouse Cursor
- **Source:** `[User Observed]` (Pinching to zoom in Loupe always zoomed toward the center of the photo rather than the subject under the cursor).
- **How We Fixed It:** Implemented cursor-anchored focal-point math $P_1 = \text{cursor}_{\text{NDC}} - (\text{cursor}_{\text{NDC}} - P_0) \cdot (Z_1 / Z_0)$ across trackpad `magnify(with:)`, `⌥`/`⌘`-scroll zoom, and double-click `1:1` zoom in both `MetalImageViewport.swift` and `MergedMasterCanvasOverlay` (`ContextualGroupWorkflowHUD.swift`).

### 11.3 Slow Pixelated-to-Sharp Transition When Zooming Into Apple Photos RAWs
- **Source:** `[User Observed]` (Zooming in showed a low-res pixelated preview for too long before full RAW sharpness arrived).
- **Root Cause:** PhotoKit's `requestImageDataAndOrientation` serialized entire 50–80 MB RAW files over XPC into heap `Data`, and zooming at `> 1.15×` cancelled an already-running `#4k` decode instead of bridging through it.
- **How We Fixed It:** Switched `PhotosLibraryService` to `PHContentEditingInput.fullSizeImageURL` + **zero-copy APFS `clonefile(2)`** (`< 1 ms` kernel metadata clone, zero byte copy), raised the instant embedded RAW JPEG zoom bridge to `3072 px`, enabled `#4k` GPU neighbor prefetching, and let in-flight `#4k` decodes display immediately before `#full` sensor promotion (`LiveServicesWiring.swift`, `RAWDecoder.swift`).

---

## Sprint 10 (`ccced3b`, 2026-12-31) — Background Merge Queue, Trackpad Pan, 120-Slice Stack Contrast, 1-Click Burst Cull & Multi-Select

### 10.1 Background Progress While Navigating Away From Focus Stack / Panorama Merges
- **Source:** `[User Observed]` (Requested ability to leave a running 120-slice Focus Stack or Panorama merge and monitor progress elsewhere in the app).
- **How We Fixed It:** Decoupled merge execution from active group selection via a sequential background merge queue in `ContextualWorkflowController`, added a toolbar circular progress ring + popover + Gallery card mini-ring, and surfaced a 1-click completion `"Focus Stack Ready · View"` banner when an off-focus merge finishes.

### 10.2 Two-Finger Trackpad Pan While Zoomed
- **Source:** `[User Observed]` (Wanted native two-finger trackpad scroll panning in addition to click-and-drag when zoomed in).
- **How We Fixed It:** Handled `NSEvent.scrollWheel` (`hasPreciseScrollingDeltas` without zoom modifiers) at 120 Hz ProMotion directly on `MetalImageViewport` and `MergedMasterCanvasOverlay`.

### 10.3 Washed-Out Contrast & Color Shift on 120-Slice Focus Stacks
- **Source:** `[User Observed]` (Side-by-side screenshot showing a desert shrub looking paler and less contrasty in the 120-slice merged Focus Stack than in individual slices).
- **Root Cause:** Softmax energy weights summed across 120 slices diluted high-frequency Laplacian detail bands toward blurry bokeh averages (`1/120` uniform leakage), and Display P3 vs sRGB working color-space tagging mismatched `RAWDecoder`.
- **How We Fixed It:** Added top-$K$ / sharpness-ratio bokeh suppression, Display P3 working color-space preservation, and gain-normalized contrast preservation across `FocusStackShaders.swift`, `MetalFocusStackService.swift`, and `FocusStackCPUFallback.swift`.

### 10.4 1-Click Burst Culling (`Keep Only This`) & `⌘` / `⇧` Multi-Photo Selection
- **Source:** `[User Observed]` (Wanted a direct mode to keep 1 photo and delete the rest of a burst, plus `⌘-Click` / `⇧-Click` multi-photo batch delete).
- **How We Fixed It:** Added **`Keep Only This`** (`⌥⌫`) in the Loupe Burst HUD and **`Keep Only Winner`** in 2-Up Compare, plus full macOS `⌘-Click`, `⇧-Click`, `⇧-Arrow`, and `⌘A` multi-selection with batch `⌫` deletion across both Gallery and the Loupe Filmstrip.

---

## Sprint 9 (`a11adcb` & `30cc1b5`, 2026-12-30) — Empty-Filter Chip Layout, Loupe Animal Box, Cross-Group Compare Bug & Panorama False Positives

### 9.1 Vertical Text Wrapping & Filter Non-Reset on `"No Matching Groups"` Suggestion Chips
- **Source:** `[User Observed]` (Screenshot showing `"Bir / ds 1/9/3"` and `"Ma / m / ma / ls"` wrapping character-by-character inside narrow capsules).
- **How We Fixed It:** Added `.fixedSize(horizontal: true, vertical: false)` + `.lineLimit(1)` to empty-state suggestion chips and reset restrictive sidebar triage filters alongside applying the biological search token (`30cc1b5`).

### 9.2 Unrelated Photos Shown Side-by-Side in 2-Up Compare, Arrow-Key Loupe Lockout, & Misclassified Telephoto Panoramas
- **Source:** `[User Observed]` (2-Up Compare paired a portrait shot from an old group with a landscape shot from a newly selected group; arrow keys didn't step freely in Loupe after searching; rapid telephoto panning bursts were misclassified as Panoramas; clicking the Wildlife Species card stopped toggling the animal bounding box).
- **How We Fixed It (`a11adcb`):**
  - Scoped `compareCandidateAssetID` strictly to `selectedGroup.assetIDs` and auto-reset Compare on group change.
  - Released `⌘F` `NSTextField` first-responder focus automatically on entering Loupe and allowed `←`/`→` to step seamlessly across group boundaries.
  - Enforced a strict **Burst-First Panorama Gate** (`<= 105 mm` focal length, `>= 0.38 s` minimum step / `>= 0.48 s` median sweep cadence, rejecting high-speed wildlife panning bursts) and added in-app **`Not a Pano` / `Not a Stack`** + species feedback persisted in SQLite (`classification_feedback`).
  - Wired on-demand ANE `detectPrimarySubjectBox` fallback whenever an older catalog record lacked `subjectBoundingBox`, restoring instant click-to-highlight animal callouts.

---

## Sprint 8 (`9287b9d` & `b2b0aa8`, 2026-12-30) — Tab-Switch Scan Stability, 100% ANE Throughput, Whole-Gallery Insights & Bare Delete

### 8.1 Wildlife Scan Stopping on Tab Switch, Slow Scan Speed, & Insights Showing Only 5 Photos
- **Source:** `[User Observed]` (Switching workspace tabs interrupted Wildlife Identification; scan ran slower than research benchmarks; `Insights` charts only counted 5 photos instead of the whole 3,850-photo gallery; toolbar `✕` stop button overlapped Liquid Glass capsule borders; `Delete` required `⌘⌫`).
- **How We Fixed It:**
  - Moved `wildlifeScanTask` ownership onto root `KestrelAppState` (decoupled from child view `onDisappear`), pipelined preview decoding 3 groups ahead of ANE inference with a 1-crop non-wildlife fast gate (`100% ANE`), and enabled bare `⌫` deletion (`9287b9d`).
  - Added background header-only optical EXIF indexing (`persisted_optical_exif` SQLite table) so `Insights` reflects all 3,850+ photos across camera bodies, lenses, and focal lengths (`b2b0aa8`).

---

## Sprint 7 (`dd81326`, 2026-12-30) — `⌘F` Biological Search, 100k-Photo Sub-ms Scrubbing, Apple Photos Edit Transfer & Focus-Stack False Positives

### 7.1 Bursts Misclassified as Focus Stacks, Missing Apple Photos Edits in Previews, & 100k Scrubbing Audit
- **Source:** `[User Observed]` (Sharp wildlife bursts were classified as Focus Stacks; asked about transferring Apple Photos edits and adding `"bird"` / `"plant"` search) + `[Agent Audit]` (100,000-photo CPU/GPU/ANE/Memory benchmark audit).
- **How We Fixed It:**
  - Tightened `MultiSignalGroupingService` to **Burst-by-Default**, requiring `< 1.5%` translation AND a `>= 2.4×` bidirectional $16\times 16$ spatial Laplacian focus-plane shift before promoting to `.focusBracket`.
  - Rendered user Apple Photos adjustments (`PHAssetResourceType.fullSizePhoto`) in browsing previews while keeping unadjusted `.photo` RAWs for Focus Stack and Panorama compute.
  - Built zero-allocation `PhotoSearchEngine` (`53 ms` across 100,000 photos) + ANE `sceneTags`, 3-tier `< 0.1 ms` `p50` cached GPU arrow-key scrubbing on dual `MTLCommandQueue`s, auto-collapsing Info Inspector in Gallery, and hardware telemetry in `KestrelVerify`.

---

## Sprints 1–6 (`715a68a` → `8a7c3ea`, 2026-12-29 to 2026-12-30) — Foundation, Windhover Icon, Decoupled Architecture & Bundled ANE Model Pack

- **1,000-Photo Cap & Transition Flash (`8a7c3ea`):** `[User Observed]` Removed the initial 1,000-photo fetch cap (`limit: 0` full-library hydration with 48-photo chunked background scoring), eliminated the `"Choose a shoot to begin"` transition flash by keeping the previous Metal texture mounted until the next frame resolves, and removed all transition zoom animations.
- **Bundled 36,059-Species BioCLIP 2.5 ANE Pack & `.pkg` Installer (`4658978`, `7db1e1d`):** `[User Observed]` Embedded the 4-part FP16 `ViT-H/14` Core ML Neural Engine model pack (`100% ANE` op placement, `0.3 * ln(1 + obs)` empirical observation prior, species + family roll-up) directly inside `Kestrel.app/Contents/Resources/ModelPack/` and `dist/Kestrel-Installer.pkg`, detached off `@MainActor`.
- **Startup Lag & UX Simplification (`03a2908`, `bcc622c`, `0256746`):** `[User Observed]` + `[Agent Audit]` Eliminated launch lag via `< 50 ms` progressive SQLite WAL `SidecarCatalog` hydration, froze `KestrelCore` service protocols so `KestrelUI` has zero backend imports and zero `@State` macros, and designed the symmetrical Light + Frosted Dark **Windhover** app icons (`a4d6fb2`, `6776679`).
