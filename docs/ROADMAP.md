# Kestrel — Execution Roadmap & Parallel Implementation Plan

This roadmap defines Kestrel's six phases, the **strictly decoupled Frontend/Backend contract boundary**, and the **3-Wave Parallel Multi-Agent Execution Plan**. Every deliverable produces native macOS software adhering to [Apple's Human Interface Guidelines](https://developer.apple.com/design/human-interface-guidelines) and Google-style Swift docstrings.

---

## 1. Frontend / Backend Decoupling Contract (`KestrelCore/Contracts`)

`KestrelUI` is strictly decoupled from all compute, ML, SQLite, and `PhotoKit` implementations so the entire UI can be redesigned, previewed, or tested against instant mocks without touching backend engines:

```mermaid
flowchart TD
    APP["KestrelApp (Composition Root)\nAssembles KestrelServices.live"]
    UI["KestrelUI (Pure Frontend: SwiftUI + MapKit + SwiftCharts)\nZero imports of KestrelCompute, KestrelML, or KestrelPhotos"]
    CORE["KestrelCore/Contracts (Frozen Protocol & DTO Boundary)\nPhotoSourceService · ImageRenderService · GroupingService\nFocusStackService · PanoramaService · SpeciesIDService\nLibraryExportService · ShootInsightsAggregator · MockKestrelServices"]

    COMP["KestrelCompute\nAppleRAWDecoder · MetalViewportSurface\nFocusStacker · PanoramaStitcher"]
    ML["KestrelML\nMultiSignalGrouper · BioCLIP 2.5 ANE\nGeoPrior · OnlineSpeciesVerifiers"]
    PH["KestrelPhotos\nPhotosLibraryService · PhotoKitExporter"]

    APP --> UI
    APP --> COMP
    APP --> ML
    APP --> PH
    UI --> CORE
    COMP -. implements .-> CORE
    ML -. implements .-> CORE
    PH -. implements .-> CORE
```

### Frozen Service Protocols (`Sources/KestrelCore/Contracts/`)
1. **`PhotoSourceService`** — Lists albums/folders, streams fast `PhotoAsset` headers, and loads Tier 1 preview `CGImage`s with cancellation.
2. **`ImageRenderService`** — Decodes Tier 1/Tier 2 frames into an opaque `Sendable` `RenderedFrame` handle and vends a native `NSView` / SwiftUI viewport surface (keeping `Metal` / `CIRAWFilter` out of `KestrelUI`).
3. **`GroupingService`** — Runs multi-signal grouping (`Burst`, `Focus Bracket`, `Panorama`, `Single`), subject-masked sharpness + aesthetics ranking, and manual `split` / `merge` / `reclassify` commands.
4. **`FocusStackService`** — Aligns focus brackets and runs streaming pyramid fusion with progress, cancellation, slice exclusion masks, and Focus Coverage Map output.
5. **`PanoramaService`** — Matches, bundle-adjusts, warps, exposure-equalizes, and multi-band blends panorama sweeps with horizon/projection/auto-crop parameters.
6. **`SpeciesIDService`** — Manages local/downloaded BioCLIP 2.5 Core ML model packs (including E5 cache cleanup), runs offline multi-crop ANE + geo-prior + `70%` roll-up inference, and executes opt-in online verification.
7. **`LibraryExportService`** — Exports picked RAWs and merged masters (`10-bit HEIF`, `16-bit TIFF`, `Full-Quality JPEG`) to Apple Photos (`PHAssetCreationRequest`) or disk with IPTC/XMP tags, and writes Favorites back to existing Photos assets.
8. **`ShootInsightsAggregator`** *(pure value-type analytics in `KestrelCore`)* — Computes geotagged map clusters (excluding `>24h` stale GPS fixes), sighting-counted species distribution, focal-length bins, and camera/lens usage in `< 5 ms`.

---

## 2. Three-Wave Parallel Multi-Agent Execution Plan

```mermaid
flowchart LR
    W0["Wave 0: Contract Freeze\n(Coordinator)\nKestrelCore/Contracts +\nDecouple KestrelUI"] --> A1["Agent 1: Smart Grouping\nSources/KestrelML/Grouping/"]
    W0 --> A2["Agent 2: Focus Stacker\nSources/KestrelCompute/FocusStack/"]
    W0 --> A3["Agent 3: Panorama Stitcher\nSources/KestrelCompute/Panorama/"]
    W0 --> A4["Agent 4: Wildlife Species ID\nSources/KestrelML/SpeciesID/"]
    W0 --> A5["Agent 5: PhotoKit Export\nSources/KestrelPhotos/Export/"]
    W0 --> A6["Agent 6: Gallery & Insights UI\nSources/KestrelUI/Gallery & Insights/"]
    W0 --> A7["Agent 7: Loupe Workflows UI\nSources/KestrelUI/Workflows/"]

    A1 --> W2["Wave 2: Merge + Live Wiring\nM2 GPU/ANE Verification +\nCarbon (High) Audit + Release .app"]
    A2 --> W2
    A3 --> W2
    A4 --> W2
    A5 --> W2
    A6 --> W2
    A7 --> W2
```

### Wave 0 — Contract Freeze & Frontend Decoupling *(Coordinator)*
- Define all protocols, DTOs, `ShootInsightsAggregator`, and `MockKestrelServices` in `Sources/KestrelCore/Contracts/` & `Analytics/`.
- Refactor `Package.swift` and `KestrelUI` so `KestrelUI` depends **only** on `KestrelCore` (+ system `SwiftUI`, `AppKit`, `MapKit`, `Charts`), injecting live backends solely inside `Sources/KestrelApp/`.
- Gate: `KestrelVerify` passes 9/9 checks with zero compiler warnings before branching Wave 1.

### Wave 1 — 7 Parallel Isolated Subagents *(`Workspace: "branch"`, Zero File Overlap)*

| Agent | Exclusive Directory Ownership | Phases Covered | Concrete Deliverables |
| --- | --- | --- | --- |
| **1. Smart Grouping Agent** | `Sources/KestrelML/Grouping/` | Phase 1 | ANE `VNGenerateImageFeaturePrintRequest` + `VNTranslationalImageRegistrationRequest` + $16\times 16$ tile focus-shift classifier (**Bursts**, **Focus Brackets**, **Panoramas**, **Singles**), Vision Aesthetics composite score, and manual Split/Merge/Reclassify logic. |
| **2. Focus Stack Agent** | `Sources/KestrelCompute/FocusStack/` | Phase 2 | Multi-scale Metal affine/homography alignment (handheld drift + focus breathing) + streaming 5–7 level Laplacian pyramid fusion (`< 2.5 GB` peak RAM) + Focus Coverage Map + 1 Creative Commons focus-bracket verification fixture. |
| **3. Panorama Agent** | `Sources/KestrelCompute/Panorama/` | Phase 3 | GPU keypoints + RANSAC homography + `Accelerate` rotation bundle adjustment + Planar/Cylindrical/Spherical projection + gain equalization + minimum-energy seam + Burt–Adelson multi-band pyramid blending + tiled `>16k px` output + 1 CC panorama fixture. |
| **4. Species ID Agent** | `Sources/KestrelML/SpeciesID/` | Phase 4 | 4-part split **BioCLIP 2.5 Huge** Core ML loader (`MLComputePlan` ≥95% ANE check + padded `MLMultiArray` stride handling + E5 cache cleanup), local-folder import + SHA-256 download manager, multi-crop ANE pipeline + dog/scene gate, offline geo-prior (`50 → 400 km` radius, `≤ 3` sparse-record genus fallback, worldwide sanity check, `70%` roll-up, reptile/fish embeddings), and opt-in BYO Vision-LLM / Pl@ntNet verifier. |
| **5. PhotoKit Export Agent** | `Sources/KestrelPhotos/Export/` | Phases 1 & 5 | `Send Picks to Apple Photos` (`PHAssetCreationRequest` preserving RAW + IPTC/XMP species/stack tags + album creation), disk exporter (`10-bit HEIF`, `16-bit TIFF`, `Full-Quality JPEG`), and bi-directional Photos Favorite & merged-master write-back. |
| **6. Gallery & Insights UI Agent** | `Sources/KestrelUI/Gallery/`, `Sources/KestrelUI/Insights/` | Phases 1 & 4 | Centered `Gallery (⌘1 / G) | Loupe (⌘2) | Insights (⌘3)` switcher; **Group-First Gallery Grid** (1 tile/group, stacked-card edge + single top-left `[icon count]` pill on multi-frame groups only, hover-skimming, pinch sizing); **`MapKit` Sightings Map + 3 clickable `SwiftCharts` filter cards** (Sighting-counted Species, Focal Length bins, Camera & Lens; auto-collapsing map when no GPS). Built purely against `MockKestrelServices`. |
| **7. Loupe Workflows UI Agent** | `Sources/KestrelUI/Workflows/`, `InspectorView.swift` | Phases 1–5 | **2-Up Locked Compare (`C` + `Return` commit)**; contextual floating **`[Merge Stack]`** (slice toggles, Result/Split/Source Map) and **`[Stitch]`** (horizon dial, projection, auto-crop) pills; quiet **Info Inspector Species header** + 1-click *"Apply to burst"* popover; **`Send to Photos…` (`⌘⇧E`)** popover; Settings Model Pack Manager; **`UndoManager` (`⌘Z`/`⌘⇧Z`)**. Built purely against `MockKestrelServices`. |

### Wave 2 — Integration, Orthogonal Hardware Verification & Audit *(Coordinator + Auditor)*
1. Merge the 7 disjoint branches cleanly into `main` and wire `KestrelServices.live` in `Sources/KestrelApp/KestrelApp.swift`.
2. Add **strictly one orthogonal verification check per new engine** in `KestrelVerify` (no redundant/overlapping tests) and run the full suite on **Apple M2 Metal GPU + Neural Engine** (plus live Apple Photos library latency check).
3. Run an independent **Gemini Carbon (High)** adversarial audit across concurrency, memory bounds, HIG minimalism, and docstrings; fix all findings; bundle the `-O` release `dist/Kestrel.app`; and push to `main`.

---

## 3. Phase-by-Phase Deliverables Checklist

### Phase 0 — Foundation & RAW Metal Harness (`✅ Completed`)
- [x] Modular Swift 6 Package (`KestrelCore`, `KestrelCompute`, `KestrelML`, `KestrelPhotos`, `KestrelUI`, `KestrelApp`, `KestrelVerify`) + `-O` release bundler (`scripts/bundle-app.sh`).
- [x] Non-blocking `< 50 ms` (`0.17 ms` sync init) `NavigationSplitView` + `.inspector` workspace with folder & Dock drag-and-drop and `PhotoKit` read-only album browsing.
- [x] Two-Tier `AppleRAWDecoder` (`CGImageSource` preview + scale-aware 16-bit Display P3 `CIRAWFilter` with 9-level GPU mipmaps) + orientation/timezone/subsec/stale-GPS EXIF extractor.
- [x] 120 Hz Display P3 `MTKView` with exponential zoom, aspect-clamped pan, true 1:1 `100%` loupe, and mip-aware Metal Sobel focus peaking (`F`).
- [x] Non-destructive WAL SQLite `SidecarCatalog`, baseline temporal burst grouper, ANE foreground-mask + `vDSP` burst sharpness scorer, and Apple M2 GPU verification suite.

### Phase 1 — MVP: Smart Grouping, Gallery, Compare, Insights & Apple Photos Ingest (`✅ Completed`)
- [x] WAL SQLite catalog, continuous cross-group keyboard triage, and foreground-masked `vDSP` burst sharpness scorer.
- [x] **Wave 0:** Decoupled `KestrelCore/Contracts` protocol boundary + `ShootInsightsAggregator` + `MockKestrelServices`.
- [x] **Agent 1:** Multi-signal ANE auto-grouper (**Bursts**, **Focus Brackets**, **Panoramas**, **Singles**) + manual Split/Merge/Reclassify.
- [x] **Agent 6:** **Group-First Gallery Grid (`G` / `⌘1`)** with stacked-card edges, multi-frame `[icon count]` pills, hover-skimming, and pinch sizing.
- [x] **Agent 6:** **Insights & Sightings Map (`⌘3`)** (`MapKit` clustered thumbnail pins + clickable `SwiftCharts` Focal Length and Camera & Lens filter cards; vanity shutter/ISO/aperture charts excluded).
- [x] **Agent 7:** **2-Up Synced 100% Compare (`C` + `Return` commit)** with locked pan/zoom and full-sensor 1:1 candidate upgrade.
- [x] **Agent 5 & 7:** **Send Picks to Apple Photos / Disk (`⌘⇧E`)** preserving full RAW, EXIF, GPS, and IPTC/XMP tags.

### Phase 2 — Metal Focus Stacking Engine (`✅ Completed`)
- [x] **Agent 2:** Multi-scale GPU affine/homography + 4-DOF focus-breathing slice alignment.
- [x] **Agent 2:** Streaming 13-kernel multi-scale Laplacian pyramid fusion in MSL (`O(1)` memory w.r.t. slice count, `< 2.5 GB` peak RAM) + Turbo Focus Coverage Map.
- [x] **Agent 7:** Contextual floating `[Merge Stack]` pill, slice exclude toggles, and interactive Result / Split / Source Map preview + master export.

### Phase 3 — Metal Panorama Stitching Engine (`✅ Completed`)
- [x] **Agent 3:** Vision + Harris/ZNCC RANSAC homography matching + `Accelerate` rotation bundle adjustment + Planar/Cylindrical/Spherical projection.
- [x] **Agent 3:** Overlap RGB exposure/WB gain compensation + DP minimum-energy seam + tiled `2048×2048` Burt–Adelson multi-band pyramid blending (`>16k px` safe) + `O(W*H)` auto-crop.
- [x] **Agent 7:** Contextual floating `[Stitch]` pill, horizon-leveling dial, projection picker, and auto-crop.

### Phase 4 — Wildlife Species ID (`✅ Completed`)
- [x] **Agent 4:** 4-part split **BioCLIP 2.5 Huge FP16** Core ML loader (`MLComputePlan` ≥95% ANE guard, padded `MLMultiArray` stride handling, E5 cache cleanup) + local-folder import & streaming SHA-256 download manager.
- [x] **Agent 4:** Multi-crop ANE pipeline + `VNClassifyImageRequest` dog/scene gate + offline geo-prior (`50 → 400 km` radius, `≤ 3` sparse-record genus fallback, worldwide sanity check, `70%` roll-up, Latin spelling normalization) + honest Tier-0 Vision fallback when no pack is installed.
- [x] **Agent 4:** Opt-in `OnlineSpeciesProvider` (candidate-grounded BYO Vision-LLM with macOS Keychain API key + optional BYO Pl@ntNet v2 API for flora; EXIF-stripped `≤1024 px` subject crop; read-only iNaturalist `/v1/taxa` links).
- [x] **Agent 6 & 7:** Quiet Species header in Info Inspector (`I`) with Top-3 popover & *"Apply to burst"*, sidebar *By Species* filter, **Sighting-counted Species Distribution card + taxonomic map pins in `Insights` (`⌘3`)**, and IPTC/XMP species export tags.

### Phase 5 — Bi-Directional Apple Photos Write-Back, Deep-Zoom Persistence & v0.2.0 Hardening (`✅ Completed — Local Release Bundle`)
- [x] Read-only `PhotoKit` album browser with progressive iCloud download percentage and task cancellation.
- [x] **Agent 5:** Bi-directional Apple Photos write-back (Favorites `♥` → Photos Favorites, merged masters & species captions back to target albums without duplicating existing Photos assets).
- [x] **Agent 7:** Full `⌘Z` / `⌃Z` Undo & `⇧⌘Z` / `⌃Y` Redo stack (`O(k)` delta undo) across staged deletions, favorites, group overrides, and species tags.
- [x] **Favorites + Staged Trash UX:** Retired legacy Pick/Reject UI in favor of Apple Photos Favorites (`F` / `.`), reversible Staged Trash (`⌫` → single `⇧⌘⌫` batch commit), and `Keep Only This` (`⌥⌫`).
- [x] **Deep-Zoom & Persistent Artifacts:** `1,024 px` Display P3 `PanoramaTilePyramid` + 120 Hz `MetalTiledImageViewport`, persistent Focus Stack & Panorama artifacts (`MergedArtifacts/`, `1 GiB` LRU quota, `merged_masters` SQLite table), and `"Jump to Source Frames"` navigation.
- [x] **v0.2.0 Audit Remediation & Security Hardening:** Single canonical `KestrelVerify` suite (`Tests/KestrelTests/` removed; `[PASS]`/`[SKIP]`/`[FAIL]` + `--require-gpu`/`--require-ane`; zero real `~/.Trash` or hardcoded user paths), HTTPS/redirect/model-name/secret-scrubbing hardening, `2 MB` manifest cap, `16,384 px` texture clamp, `⌥⌘F` Focus Peaking, `⌘+`/`⌘-` zoom, and `dist/model-pack/THIRD_PARTY_NOTICES.txt`.
- [x] **v0.2.1 Public-Release Must-Haves:** Lean `.dmg` + separate `models-bioclip25-v1` GitHub Release pack with per-part download resume/remove/disk-space checks, `Copy Diagnostics` & `Report a Bug…` (redacted), Photos `Denied` / `Restricted` / `Limited Access` states, `PRIVACY.md`, `SECURITY.md`, issue templates, and CI workflow.
- [ ] Optional external Apple Developer ID notarization & `.dmg` distribution signing (requires paid Developer ID certificate).

---

## 4. Post-v0.2.1 Feature Backlog & Milestones

### `v0.2.2` — Combine Groups & Human / Non-Animal Vision Search *(`✅ Completed — Verified on M2`)*
- [x] **Combine / Split Groups (`manual_group_id`):** Multi-select 2+ Gallery cards → right-click **`Combine N Groups`** (plus **`Combine as Burst / Focus Stack / Panorama`** submenu), **`Split Combined Group`**, chronological member sorting, highest-sharpness crown selection, `linkedMergedMastersByGroupID` preservation via `sourceAssetIDs` overlap, SQLite `manual_group_id` persistence across refinement & restarts, and full `⌘Z` / `⌃Z` Undo/Redo.
- [x] **Simple Human Presence & Non-Animal Apple Vision Search:** Privacy-safe, offline `"person"` / `"people"` rollup + `VNDetectHumanRectanglesRequest` full-body hiker detection (zero biometric identity DB), wire up previously unused `fungiRollupFragments`, exact-token matching to avoid substring traps (`"surface"`/`"face"`, `"starling"`/`"star"`, `"terrain"`/`"rain"`), expanded `PhotoSearchEngine.sceneSynonyms` across architecture/trails/camping/vehicles/night sky/weather/food/documents, and `scene_tags_version` SQLite migration so existing libraries refresh tags smoothly in the background.

### High-Leverage Next Milestones
- [ ] **Zoom to Subject:** One-key shortcut to jump straight to 100% centered on `subjectBoundingBox` (synchronized across 2-Up Compare `C`).
- [ ] **First-Class RAW+JPEG Pairing:** Pair by filename stem + capture timestamp so bursts don't double-count, `Keep Only This` (`⌥⌫`) and Trash act on both together, and merges/exports always prefer RAW.
- [ ] **GPX Tracklog Auto-Geotagging:** Drop a `.gpx` file from Garmin/AllTrails/Strava onto a shoot (with timezone-offset preview) to populate missing GPS on mirrorless bodies, unlocking the `Insights` map and sharper BioCLIP geo-prior accuracy.
- [ ] **Exposure Bracket / HDR Merge (Natural Exposure Fusion):** Detect `ExposureBiasValue` brackets and run Mertens fusion via the existing Metal pyramid pipeline (16-bit Display P3 output, zero tone-mapping sliders).

### Outdoor & Naturalist Differentiators
- [ ] **Eye-Sharpness & Head-Angle Tiebreaker in Bursts:** Bias burst sharpness ranking toward the subject's head/eye region rather than overall feather/body sharpness.
- [ ] **iNaturalist / eBird Sighting Export:** Export a lightweight sightings CSV (species/family, timestamp, coordinates, frame count) or 1-click iNat-ready JPEG bundle (EXIF/GPS, taxon draft, optional subject crop).
- [ ] **Quiet Date / Session Headers + Optional Implicit "Needs Review" Jump:** Sticky day/session headers in Gallery plus an automatic-only unreviewed filter (without reviving manual "Picked" clutter).

### Optional Polish
- [ ] **Smart "Likely Misfires" Filter:** Review-only bottom-percentile sharpness / clipped-exposure filter (never auto-delete, since intentional panning blurs and silhouettes score low).
- [ ] **SD-Card Safe Ingest / Checksummed Copy:** Optional folder-workflow copy-and-verify (`YYYY-MM-DD_Seq` rename + hash verification) for photographers not using Apple Photos.
- [ ] **Passive Update Checker & Polished `.dmg` Window:** Non-invasive GitHub Releases version check banner and styled drag-to-`Applications` Finder background.
- [ ] **Optional Sign/Trail OCR (`VNRecognizeTextRequest`):** Searchable text inside trailhead markers, signs, and gear labels.

### Explicitly Out of Scope
- RAW develop sliders (exposure, WB, curves, denoise, healing) — keep previews honoring Apple Photos edits and hand keepers off.
- Reviving Pick/Reject + star ratings / color labels — keep triage focused on **Favorite + Keep Only This + Staged Trash (`⌘Z`)**.
- Generative AI edits (upscaling, sky replacement, object removal).
- Cloud accounts, human video editing, and named human face recognition (`PhotoKit` does not expose Apple Photos' People identities).

---

## 5. Target Directory Layout

```text
Kestrel/
├── Package.swift
├── Sources/
│   ├── KestrelCore/
│   │   ├── Contracts/       # Frozen protocols, DTOs & MockKestrelServices (Wave 0)
│   │   ├── Analytics/       # ShootInsightsAggregator (Wave 0)
│   │   ├── Models/          # PhotoAsset, PhotoGroup, EXIFMetadata
│   │   ├── Indexing/        # EXIFExtractor, FolderScanner, SidecarCatalog
│   │   └── Grouping/        # Baseline TemporalGrouper
│   ├── KestrelCompute/
│   │   ├── FocusStack/      # Agent 2: Metal alignment & streaming Laplacian fusion
│   │   ├── Panorama/        # Agent 3: Metal homography, warp & multi-band blending
│   │   └── ...              # AppleRAWDecoder, MetalContext, TextureCache, ViewportSurface
│   ├── KestrelML/
│   │   ├── Grouping/        # Agent 1: Multi-signal ANE FeaturePrint + registration grouper
│   │   ├── SpeciesID/       # Agent 4: 4-part BioCLIP 2.5 ANE, geo-prior & online verifiers
│   │   └── VisionAnalyzer.swift
│   ├── KestrelPhotos/
│   │   ├── Export/          # Agent 5: PhotoKit ingest, master export & Favorite write-back
│   │   └── PhotosLibraryService.swift
│   ├── KestrelUI/           # Depends ONLY on KestrelCore (+ SwiftUI/AppKit/MapKit/Charts)
│   │   ├── Gallery/         # Agent 6: Group-First Gallery Grid (G / ⌘1)
│   │   ├── Insights/        # Agent 6: MapKit Sightings Map & SwiftCharts filter cards (⌘3)
│   │   ├── Workflows/       # Agent 7: 2-Up Compare, Stack/Pano HUDs, Export & Undo
│   │   └── ...              # AppState, KestrelRootView, FilmstripView, InspectorView
│   ├── KestrelApp/          # Composition root wiring KestrelServices.live
│   └── KestrelVerify/       # Single canonical CLI, UI, GPU/ANE & scale verification suite
├── dist/model-pack/         # Optional BioCLIP 2.5 ANE pack + THIRD_PARTY_NOTICES.txt
├── scripts/bundle-app.sh
├── assets/
└── docs/
```
