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

### 12.6 Live Sorting Telemetry Observation — Core Image `CIContext` Internal `MTLHeap` Pool High-Water Mark (`2.5 GB`)
- **Source:** `[Agent Audit]` (Live `vmmap -summary` + unified log monitoring on `PID 42812` across a 3-hour sorting session on 3,850 40 MP Fujifilm X-T5 / 20 MP Canon 7D2 RAWs).
- **What Was Noticed:** Memory remained rock-solid for 3+ hours (`1.2 GB` resident, `341.6 MB` dirty resident, `136.3 MB` heap allocated, `0.0%` idle CPU, `0` errors), down 82% from `18.18 GB`. However, `vmmap` revealed `2.7 GB` (`24 × 115.1 MiB` slabs, `7 MB` resident + `2.7 GB` cold swapped) under `owned unmapped (graphics)` even after `TextureCache.removeAll()` and `ciContext.clearCaches()` fired, keeping `UnifiedMemoryWatchdog` above its `2.2 GiB` critical threshold.
- **Root Cause:** Apple's `CIContext(mtlCommandQueue:)` retains a private internal C++ `CI::MetalContext` `MTLHeap` render-target slab pool across multi-pass 40 MP X-Trans `CIRAWFilter` renders; `ciContext.clearCaches()` flushes digest caches without releasing the `MTLHeap` slabs until the `CIContext` instance itself is rotated.
- **How We Fixed It:** Made `MetalContext.ciContext` lock-protected and rotatable via `MetalContext.recycleCIContext()` (`MetalContext.swift`, triggered every 8 `CIRAWFilter` renders in `RAWDecoder.swift` and on `trimCaches`/`clearCaches` in `LiveServicesWiring.swift`), and added a 15-second purge cooldown / 30-second log cooldown on steady-state pressure levels in `UnifiedMemoryWatchdog.swift`.

### 12.7 Slow Thumbnail Loading While Scrolling Gallery Grid
- **Source:** `[User Observed]` ("when scrolling thru gallery takes a while for images to load") + `[Agent Audit]` (`AppState.swift`, `GroupGalleryGridView.swift`, `PhotosLibraryService.swift`, and live `PID 42812` watchdog trace).
- **Root Cause:** Five compounding bottlenecks throttled Gallery scrolling:
  1. `requestThumbnailIfNeeded` passed `fastFormat: false` (`deliveryMode = .highQualityFormat`) and `allowNetworkAccess: true` with only `maxConcurrentThumbnailLoads = 6` (`AppState.swift`), forcing `photolibraryd` to decode full 50–80 MB RAWs (`60–250 ms`/tile) instead of reading pre-baked `ithmb` table thumbnails (`< 2 ms`), while any cloud-evicted tile blocked the 6 shared slots.
  2. Because `CIContext`'s `2.7 GB` cold `MTLHeap` (§12.6) kept `UnifiedMemoryWatchdog` in `.critical` every 2.0 seconds, `LivePhotoSourceAdapter` lacked an override for `trimTransientCaches(keepFocusedOnly:)` and fell back to `clearSourceCaches()`—wiping `assetCache` (`[String: PHAsset]`) every 2 seconds and trimming `thumbnails` down to `96` entries while scrolling.
  3. `PhotosLibraryService.loadThumbnail` called `resolvePHAsset` synchronously on `@MainActor` on cache misses and copied `<= 640 px` bitmaps with `.interpolationQuality = .high` even at exact `1:1` pixel size.
  4. `GroupGalleryTile.onAppear` had zero scroll-direction lookahead prefetching (`LazyVGrid` only requested tiles after entering the clip rect).
  5. `thumbnailTasks`, `thumbnailLRUOrder`, and `pendingThumbnailQueue` lacked `@ObservationIgnored` on `@Observable KestrelAppState`, and individual tile completions mutated `thumbnails[id]` 16–35 separate times per scroll burst instead of coalescing within a frame.
- **How We Fixed It:**
  - **2-Stage Fast + Crisp Thumbnail Pipeline (`AppState.swift`):** Pass 1 runs **16 concurrent local-only fast loads** (`maxPixelSize: 360, fastFormat: true, allowNetworkAccess: false`, `< 2 ms` PhotoKit `ithmb` / embedded RAW JPEG hit) so tiles paint immediately with zero blank gray placeholders; Pass 2 runs an isolated **4-slot background upgrade queue** (`fastFormat: false, allowNetworkAccess: true`) promoting micro-thumbnails (`< 240 px`) to full `360 px` Retina sharpness and fetching iCloud-only assets without ever blocking local scrolling.
  - **Directional `+28`-Group Gallery Lookahead & Batch `PHAsset` Pre-Warm (`GroupGalleryGridView.swift`, `AppState.swift`, `PhotosLibraryService.swift`):** Added `requestGalleryGroupThumbnail(for:)` tracking scroll direction via `O(1)` `resolvedFilteredGroupIndexMap`, pre-queuing 28 upcoming groups at the bottom of the LIFO stack and batch-resolving missing `PHAsset` proxies off `@MainActor` in a single PhotoKit query (`prefetchGalleryAssets`, `maxCachedPHAssets = 1,024`).
  - **10 ms Frame Coalescing & `@ObservationIgnored` Hygiene:** Marked internal thumbnail queues/tasks `@ObservationIgnored`, coalesced concurrent completions into 10 ms frame batches (`stageThumbnailForPublish`), raised `maxCachedThumbnails` to `768` (`288` retained in Gallery under pressure), detached `resolvePHAsset` misses off `@MainActor`, and switched 1:1 `extractBitmapCGImage` copies to `.interpolationQuality = .none`.
- **Verification:** Check #20K in `KestrelUIExperienceChecks.swift` verifies `MetalContext.recycleCIContext()`, directional `+28`-group batch `prefetchGalleryAssets`, and 2-stage `120 px -> 360 px` fast-to-crisp Gallery thumbnail promotion.

### 12.8 Panorama `>= 4`-Frame `Range requires lowerBound <= upperBound` Crash (`SIGTRAP`)
- **Source:** `[User Observed]` (Crash report `Kestrel-2026-12-31-133626.ips` while stitching a 12-frame panorama: `EXC_BREAKPOINT (SIGTRAP)` on Thread 11 at `PanoramaRegistration.swift:135`).
- **Root Cause:** In `PanoramaRegistrationEngine.registerFrames` (`Sources/KestrelCompute/Panorama/PanoramaRegistration.swift:133-135`), the 2D multi-row loop-closure scan `if count >= 4 { for i in 0..<count { for j in (i + 2)..<count` evaluated `(11 + 2)..<12` (`13..<12`) when `i = count - 1`, triggering a fatal Swift range precondition trap on every panorama with `>= 4` frames (previously masked in `KestrelVerify` because synthetic panorama tests used 3 frames).
- **How We Fixed It:** Bounded the outer loop to `for i in 0..<(count - 2)` (`PanoramaRegistration.swift:134`), audited all range expressions across `Sources/KestrelCompute/Panorama/*` and `FocusStack/*`, and upgraded `KestrelVerifyRunner.testMetalPanoramaStitching` to a 4-frame (`count >= 4`) sweep.

### 12.9 Stuck Blank Multi-Frame Burst Tiles in Gallery After Scrolling
- **Source:** `[User Observed]` (Gallery screenshot showing several visible multi-frame burst cards remaining permanently blank gray placeholders while adjacent tiles rendered normally).
- **Root Cause:** `GroupGalleryTile` (`GroupGalleryGridView.swift`) only requested thumbnails inside `.onAppear`. Whenever background burst ranking (`groupRefinementTask`) updated `group.recommendedAssetID` (changing `primaryAsset` while the tile was already mounted on screen), or whenever a rapid multi-page scroll overflowed `pendingThumbnailQueue` / triggered a watchdog trim while the tile remained mounted in `LazyVGrid`, `.onAppear` never fired a second time—leaving the tile permanently blank.
- **How We Fixed It:** Added a reactive `.task(id: "\(displayedAsset?.id ?? primaryAsset?.id ?? "")-\(displayedThumbnail == nil)")` with a `180 ms` self-healing retry loop on `GroupGalleryTile` so any mounted tile whose `displayedThumbnail` is `nil` (or whose crown keyframe changes) immediately fetches its thumbnail.

### 12.10 Direct 1-Click `"Save to Photos"` / `"Save Master"` Button in Focus Stack & Panorama Loupe HUDs
- **Source:** `[User Observed]` (Asked where merged Focus Stacks go, whether they create a new file without altering originals, and how saving is performed in the UI).
- **How We Improved It:** In addition to batch export (`↑` / `⌘⇧E`), added a 1-click **`Save to Photos`** / **`Save Master`** button (`saveMergedMaster(for:state:)` in `ContextualGroupWorkflowHUD.swift`) directly inside both the Focus Stack and Panorama Loupe HUDs. Clicking it writes a brand-new non-destructive `<FirstFrame>_FocusStack` or `<FirstFrame>_Panorama` master (`10-bit HEIF`, `16-bit TIFF`, or `JPEG` per Settings) directly into Apple Photos (`"Kestrel Masters"` album, preserving capture date, GPS, and species keywords) or into the local shoot folder while leaving all original RAW frames untouched.

### 12.11 12-Frame Telephoto Panorama Ribbon Collapse (`Auto-Crop`) & Vertically Crushed Panorama HUD Text (`H/o/r/i/z/o/n`)
- **Source:** `[User Observed]` (Screenshot of a stitched 12-frame mountain-to-desert panorama cropped into a razor-thin ~20:1 horizontal slit decapitating the left mountain peaks and bottom foreground, with `"Horizon"` and `"Warp"` wrapped vertically character-by-character inside a bloated bottom HUD pill) + `[Agent Audit]` (5-minute live `vmmap` telemetry observing a `5.3 GB` transient RAW decode peak across 12 full-res frames).
- **Root Cause:**
  1. **Telephoto `isMultiRowGrid` Misclassification, `straightenHorizonWave` Rank Degeneracy & `>= 4`-Frame `.planar` Chaining (`PanoramaRegistration.swift`, `PanoramaProjectionMath.swift`):** Any single-row `>= 4`-frame sweep whose cumulative vertical drift `spanY` exceeded `0.55 * refH` (`~5%` per frame across 12 frames) was misclassified as a 2D `isMultiRowGrid` (`PanoramaRegistration.swift:180`), skipping drift leveling and forcing `.spherical`; `.auto` also fell back to `.planar` whenever total horizontal FOV `< 55°` (chaining 6 unconstrained 8-DOF homographies outward on 400–600 mm telephoto sweeps); and `straightenHorizonWave` trusted Brown & Lowe's `sum(x_i x_i^T)` down to `λ_1 / λ_2 > 1e-3` (`~1.8°` arc), where handheld wrist roll is collinear with `x_z` and pitches the cylinder axis in `YZ`. Furthermore, when following a descending mountain ridge with a gravity-level camera (`roll ≈ 0°`, gradual `3°–4°` pitch descent), Frame 1 sits higher in elevation than Frame 12 while the real horizon remains level.
  2. **Unconstrained Global `largestInscribedRectangle` + Bounding-Box-Stretching `BoundaryWarp` (`PanoramaAutoCrop.swift`, `MetalPanoramaService.swift`):** With `Warp = 0%`, maximizing `rectW × rectH` across a `12`-frame diagonal band always preferred full width (`8W × 0.25H`), guillotining 75% of single-frame vertical height (`H_med`) into a thin slit—while `PanoramaBoundaryWarpField` mapped `[topEnv, botEnv]` onto `[0, canvasHeight - 1]` instead of an aspect-preserving `[targetTop, targetBottom]` band of height `H_med`.
  3. **12-Control Single-Row Panorama HUD Overflow (`ContextualGroupWorkflowHUD.swift`):** Packing 12 inline controls (~`1,060 pt`) into one `HStack` without `.fixedSize()` compressed `Text("Horizon")` and `Text("Warp")` to 1–2 characters per line.
- **How We Fixed It:**
  - **Telephoto Cylindrical Rule, Orthogonal Multi-Row Test, Loop-Closure RANSAC Gate & Rank-2 Straightening Guard (`PanoramaRegistration.swift`, `PanoramaProjectionMath.swift`):** Measured `isMultiRowGrid` via vertical residual thickness orthogonal to the linear sweep trajectory (`orthoSpanY > 0.45 * refH`), gated non-adjacent loop-closure edges on `inlierCount >= 8`, `nccScore >= 0.62`, and `0.28 * max(refW, refH)` odometry consistency (rejecting featureless blue-sky false matches), restricted `.auto -> .planar` to `count <= 3 && FOV < 45°` (so all `4+` frame sweeps use the 3D $SO(3)$ rotation bundle + `.cylindrical`), and required strong rank-2 conditioning (`λ_1 / λ_2 >= 0.16`, ~90°+ arc) with a `±5°` pitch-delta clamp before accepting `sum(x_i x_i^T)` over the camera-averaged gravity vector `meanYNorm`.
  - **Aspect-Preserving C2 Adaptive Boundary Warp + Height-Guarded `Auto-Crop` (`PanoramaAutoCrop.swift`, `MetalPanoramaService.swift`):** Added `PanoramaAutoCropper.medianValidSpans` (60th-percentile true single-frame height `H_med`), measured `leftRaw`/`rightRaw` along normalized vertical coordinate `v` inside `[topRaw(x), botRaw(x)]` (so diagonal sweeps never mistake their slanted top/bottom ridge for left/right borders), targeted `PanoramaBoundaryWarpField` (`inverseMap` & exact closed-form `forwardMap`) onto an aspect-preserving `[targetLeft, targetRight] × [targetTop, targetBottom]` band of height `H_med` with 3-pass C2 B-spline smoothing (`radiusX = w / 16`), engaged proportional Adaptive Boundary Warp automatically whenever `Auto-Crop` would otherwise discard `> 15%` of `H_med`, and enforced a `minimumHeight = 0.65 * H_med` guard in `largestInscribedRectangle`.
  - **Single-Line Panorama HUD with `Adjust` Popover (`ContextualGroupWorkflowHUD.swift`):** Moved `Projection`, `Horizon`, `Boundary Warp`, and `Auto-Crop` into a zero-`@State` `@Observable`-driven **`Adjust` (`slider.horizontal.3`) popover** (with active-override indicator dot, `Reset`, and `Stitch`/`Re-Stitch`) and added `.lineLimit(1)` + `.fixedSize(horizontal: true, vertical: false)` across HUD controls.
  - **12+ Frame RAW Decode Peak Memory Trim (`LiveServicesWiring.swift`, `MetalPanoramaService.swift`):** Rotated `metalContext.recycleCIContext()` every 4 multi-frame `CIRAWFilter` decodes + at end of Stage 1, and scaled default per-frame decode cap smoothly on `7+` frame sweeps (`3072 px` on `11–16` frames -> `~20,000 px` master at ~44% lower peak RAM).
- **Verification:** Check #12 (`KestrelVerifyRunner.swift`) now stitches both a 4-frame planar sweep and a 12-frame 400 mm diagonal ridge-following sweep (`dy = 0 -> 66 px` on `110 px` frames), proving `.cylindrical` resolution and full vertical height preservation without ribbon collapse or vertical stretch; Check #17 verifies the new `Adjust` popover state machine.

### 12.12 Eliminating the `13–16.5 GB` `owned unmapped (graphics)` Leak & `MDB_MAP_FULL` Shader-Cache Overflow
- **Source:** `[User Observed]` (`"hmm kestrel crashed again"` / `"kestrel is somehow again using 13gb of memory"`) + `[Agent Audit]` (Live `vmmap` + Unified Log forensic capture).
- **Root Cause:** Forensic `vmmap` snapshots captured `101+` `115.1 MiB` and `458.0 MiB` `owned unmapped (graphics)` slabs alongside Unified Log `(Metal) mdb_txn_commit error: MDB_MAP_FULL` shader-cache overflow errors. Calling `MetalContext.recycleCIContext()` (§12.6) rotated and recreated multiple `CIContext` instances on the same shared `MTLCommandQueue` inside a feedback loop with `UnifiedMemoryWatchdog`—retaining orphaned internal `CI::MetalContext` `MTLHeap` slab pools and thrashing Metal's on-disk LMDB shader cache until memory hit `13–16.5 GB` and the process crashed. Compounding the graphics footprint, Loupe `#full` textures allocated full mipmap pyramids on 16-bit float backing stores (`~458 MiB` per 40 MP frame) and concurrent startup optical EXIF reads saturated XPC workers.
- **How We Fixed It:**
  - **Single Persistent Immutable `CIContext` (`MetalContext.swift`):** Deleted `MetalContext.recycleCIContext()` completely and kept `metalCtx.ciContext` as a single immutable persistent instance; `metalCtx.clearCoreImageCaches()` calls `metalCtx.ciContext.clearCaches()` in place without ever rotating `MTLHeap` slab pools.
  - **10-Bit Display P3 `.bgr10a2Unorm` & Un-Mipmapped `#full` Textures (`RAWDecoder.swift`):** Switched Loupe `#full` textures to un-mipmapped `.bgr10a2Unorm` (`mipmapLevelCount == 1`, cutting per-frame graphics slab footprint **`458 MiB → 152 MiB`**) and `#4k` working textures to mipmapped `.bgr10a2Unorm` (`mipmapLevelCount > 1`, **`115 MiB → 56 MiB`**).
  - **Tighter `TextureCache` & Startup EXIF Gate (`TextureCache.swift`, `PhotosLibraryService.swift`):** Lowered the `TextureCache` ceiling to **`384 MiB`** and gated startup optical EXIF XPC reads to **4 concurrent slots**.
- **Verification:** Check #20K (`KestrelUIExperienceChecks.swift`) replaces the legacy `recycleCIContext()` rotation check with a **Persistent Single-`CIContext` Graphics Slab Invariant** (`metalCtx.ciContext === ctxBefore` across `metalCtx.clearCoreImageCaches()`).

### 12.13 Sub-25ms Crisp Loupe Zoom Bridge & Foreground Demosaic Preemption
- **Source:** `[User Observed]` + `[Agent Audit]` (Loupe pinch-to-zoom responsiveness trace on 40 MP `.RAF` assets).
- **Root Cause:** Four compounding bottlenecks delayed sharp detail when zooming into RAWs:
  1. `maxPixelSize: 2048 < 2560` bypassed the embedded-RAW-JPEG hardware decode path for fast scrub frames.
  2. There was no **`3840 px`** instant pinch-zoom bridge between the low-res scrub preview and full-sensor demosaic.
  3. `DemosaicConcurrencyGate` served requests strictly FIFO, stalling interactive foreground zoom decodes behind background `.utility` neighbor `#4k` prefetches.
  4. When jumping directly to `zoomScale >= 1.45`, Loupe sequentially queued both a `#4k` demosaic and a `#full` demosaic instead of jumping straight to `#full`.
- **How We Fixed It:**
  - Raised the scrub decode sizing threshold so embedded RAW JPEGs take the hardware decode path instead of falling back early.
  - Fired a **`3840 px` scrub zoom bridge** immediately on zoom gesture start for sub-25 ms crisp intermediate detail.
  - Added `ImageRenderService.prioritizeInteractiveDecode(for:)` (`KestrelContracts.swift`, `LiveServicesWiring.swift`) and `RAWDecoder.decode(..., isInteractive: Bool = true)` to cancel/preempt background `.utility` neighbor `#4k` prefetches ahead of foreground interactive decodes.
  - Updated `AppState.upgradeToFullSensorIfNeeded()` to preempt background prefetches and trigger a direct `#full` jump when `zoomScale >= 1.45` (skipping redundant sequential `#4k` work).
- **Verification:** Check #20K (`KestrelUIExperienceChecks.swift`) uses a tracking `ImageRenderService` on a `7728 × 5152` asset at `zoomScale = 2.0`, asserting `prioritizeInteractiveDecode(for:)` is called for the selected asset ID and `activeFrame?.isFullSensor == true`.

### 12.14 Full Native Vertical Sensor Resolution Panoramas via Two-Pass Column Streaming
- **Source:** `[User Observed]` + `[Agent Audit]` (Multi-frame panorama output resolution vs native sensor height & Metal `16,384 px` 2D texture limits).
- **Root Cause:** Holding all full-resolution source frames and intermediate 16-bit panorama buffers simultaneously in Unified Memory forced aggressive per-frame working-dimension downscaling on multi-frame sweeps, reducing vertical resolution well below native sensor height. Additionally, ultra-wide full-sensor panoramas exceed Apple Silicon's `16,384 px` 2D Metal texture dimension ceiling when uploaded directly to Loupe.
- **How We Fixed It:**
  - **Two-Pass Proxy → Full-Sensor Column Streaming (`MetalPanoramaService`):** Pass 1 performs feature registration, bundle adjustment, and Graph-Cut seam solving on lightweight **`1024 px`** proxies; a deterministic **`upscaleLayout`** maps solved transforms and seam coordinates back to full sensor scale; Pass 2 streams Stage 6 tiles in **column-major order (`tx` outer, `ty` inner)** on demand when `maxWorkingDimension == nil`, preserving full native `~5,000 px` vertical sensor height within **`< 500 MB`** transient RAM.
  - **Fused Mask-First Cropped Stage 7 & GPU-Safe Preview (`PanoramaResult.displayPreviewImage`):** Executes Stage 7 blending/cropping on 16-bit masked valid regions and emits an optional `<= 15,360 px` GPU-safe `displayPreviewImage` whenever `stitchedImage` exceeds `15,360 px` so Loupe renders at 120 Hz while exporting the full-resolution master.
- **Verification:** Check #12 (`KestrelVerifyRunner.swift`) stitches a synthetic 3-frame overlapping `1800 × 1200` sweep with `maxWorkingDimension: nil` and asserts `fullResResult.pixelHeight >= 1050` (proving Stage 6 streams full-resolution tiles rather than truncating to the `1024 px` proxy's `682 px` height).

### 12.15 Gallery `Oldest First ↔ Newest First` Chronological Sort Toggle
- **Source:** `[User Observed]` (Requested ability to browse shoots in reverse-chronological order starting from newest captures without leaving Gallery).
- **How We Fixed It:**
  - Added `GallerySortOrder` (`.oldestFirst`, `.newestFirst`) in `KestrelContracts.swift` and `gallerySortOrder` (default `.oldestFirst`), `setGallerySortOrder(_:)`, and `toggleGallerySortOrder()` on `AppState`.
  - Exposed a compact sort toggle in the floating Gallery HUD, reversed `filteredGroups` in `O(N)` when `.newestFirst` is active, and kept directional **`+28`-group thumbnail lookahead** aligned with the active display order.
- **Verification:** Check #20K (`KestrelUIExperienceChecks.swift`) populates 3 groups across ascending timestamps `T0 < T1 < T2` and asserts `.oldestFirst` (`[G0, G1, G2]`) → toggle → `.newestFirst` (`[G2, G1, G0]`) → toggle → `.oldestFirst` (`[G0, G1, G2]`).

### 12.16 CoreAnimation-Safe `<= 8,192 px` Panorama Display Previews & `> 16,384 px` Lossless TIFF Apple Photos Encoding
- **Source:** `[User Observed]` (A stitched `43,926 × 3,837` / 168.5 MP Canon R5 `.CR3` panorama rendered as a solid black quad inside Loupe and failed `.heic` export/thumbnail finalization) + `[Agent Audit]` (CoreAnimation `CALayer` / `WindowServer` backing-store limits and `ImageIO` HEIC hardware dimension ceiling).
- **Root Cause:**
  1. The earlier `<= 15,360 px` `displayPreviewImage` cap (§12.14) still exceeded `WindowServer`'s CoreAnimation `CALayer` rendering threshold on ultra-wide `43,926 × 3,837` Display P3 panoramas, causing `SwiftUI.Image` to composite a black quad instead of the stitched canvas.
  2. Apple's hardware HEIC encoder rejects dimensions above **`16,384 px`**, producing `0 × 0` / broken `.heic` thumbnails and container finalization errors on ultra-wide stitched panoramas even when `.heif10Bit` is requested.
- **How We Fixed It:**
  - **CoreAnimation-Safe 8-Bit Display P3 Previews (`MetalPanoramaService`, `MetalFocusStackService`):** Lowered `MetalPanoramaService.maxDisplayPreviewDimension` to **`8,192 px`** (generating an 8-bit Display P3 `displayPreviewImage` whenever `max(width, height) > 8_192 || bitsPerComponent > 8`), and populated an 8-bit Display P3 `displayPreviewImage` (`<= 3,072 px`) on `FocusStackResult` whenever `max(width, height) > 3_072 || bitsPerComponent > 8`.
  - **Automatic Lossless 16-Bit LZW TIFF Encoding Above `16,384 px` (`MasterImageEncoder`, `PhotoKitLibraryExportService`):** Added `MasterImageEncoder.maxHEICDimension == 16_384` so any master exceeding `16,384 px` automatically bypasses `.heic` (even when `format == .heif10Bit`) and writes a validated non-zero lossless 16-bit Display P3 LZW `.tiff` (`utType == .tiff`, `didFallbackFormat == true`), checking `PixelWidth > 0 && PixelHeight > 0` via `CGImageSource`. Also populated `ExportResult.createdMasterIdentifiers` across local and PhotoKit master exports.
- **Verification:** Check #12 (`KestrelVerifyRunner.swift`) asserts the 2-pass full-res 16-bit `PanoramaResult` carries an 8-bit `displayPreviewImage` with `max(width, height) <= 8_192` and verifies `compactedForPreviewRetention()` sets `isCompactedForPreview == true` while preserving logical `pixelWidth`/`pixelHeight`. Check #14 encodes a synthetic `18,000 × 64` Display P3 image (`< 5 MB` RAM) with `format: .heif10Bit`, asserting `.tiff` fallback (`didFallbackFormat == true`), verified `ImageIO` dimensions `18,000 × 64`, and non-empty `ExportResult.createdMasterIdentifiers`.

### 12.17 Automatic `"Kestrel Masters"` Save & Persistent Preview-Compacted Queue Retention
- **Source:** `[User Observed]` (Queued Focus Stacks merged in the background vanished from view after completing because earlier masters were evicted before the user clicked Save) + `[Agent Audit]` (`maxCachedMergedMasters = 2` and `handleMemoryWatchdogPressure` deletion loop in `AppState.swift`).
- **Root Cause:** Keeping `maxCachedMergedMasters = 2` alongside a `handleMemoryWatchdogPressure` loop that deleted every non-selected `focusStackResults` / `panoramaResults` entry meant queueing 3+ Focus Stacks or experiencing transient memory pressure discarded completed off-focus masters before the user could inspect or save them.
- **How We Fixed It:**
  - **Automatic Background Save to `"Kestrel Masters"` (`ContextualWorkflowController`):** Defaulted `autoSaveMergedMasters = true` so every completed Focus Stack or Panorama finished in `pumpQueueIfNeeded` is automatically written non-destructively to `"Kestrel Masters"` (or local shoot directory) and recorded in `savedMasterGroupIDs`.
  - **Raised `16`-Master Cache & In-Place Preview Compaction (`KestrelAppState`):** Raised `maxCachedMergedMasters` to **`16`**, tracked `unsavedMergedGroupIDs`, and updated `handleMemoryWatchdogPressure` (and post-save background completion) to compact saved masters in place via `.compactedForPreviewRetention()` rather than deleting non-selected `focusStackResults` / `panoramaResults`—leaving unsaved masters uncompacted and keeping full logical dimensions intact.
  - **Discoverability in Gallery & Activity Popover (`GroupGalleryGridView`, `KestrelRootView`):** Added `✓ Merged` Gallery badges and Activity popover shortcuts so every auto-saved master remains permanently stored and 1 click away.
- **Verification:** Check #20K Step 5 (`KestrelUIExperienceChecks.swift`) verifies 3 cached masters stay retained and saved non-selected masters compact in place (`isCompactedForPreview == true`) rather than deleting on `.elevated` pressure. Check #20K Step 9 enqueues 4 `.focusBracket` groups (`FG1`–`FG4`) while selected on `FG0`, waits for automatic `"Kestrel Masters"` export (`savedMasterGroupIDs` + tracking `LibraryExportService`), asserts all 4 results remain populated, and verifies `.critical` memory pressure retains all 4 results while compacting non-selected `FG2`–`FG4` in place with logical `640 × 480` dimensions preserved.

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
