# Kestrel — Execution Roadmap

This roadmap breaks Kestrel into six incremental, testable phases. Each phase produces a runnable native macOS app adhering to [Apple's Human Interface Guidelines](https://developer.apple.com/design/human-interface-guidelines) with clear acceptance criteria so work can proceed cleanly across future sessions.

---

## Phase 0 — Foundation & RAW Metal Harness (`✅ Completed`)
**Goal:** Stand up the native SwiftUI + Metal macOS app shell and validate fast RAW previewing + 16-bit GPU decoding on real camera files.

- **Deliverables:**
  - [x] Modular Swift 6 Package setup (`KestrelCore`, `KestrelCompute`, `KestrelML`, `KestrelPhotos`, `KestrelUI`, `KestrelApp`, `KestrelVerify`) + `-O` release bundler (`scripts/bundle-app.sh`).
  - [x] Non-blocking `< 50 ms` `NavigationSplitView` + `.inspector` workspace with folder & Dock drag-and-drop and Apple Photos (`PhotoKit`) read-only album browsing.
  - [x] `RAWDecoder` protocol + `CIRAWFilter` scale-aware 16-bit GPU decoder (9-level mipmaps, Display P3) and `CGImageSource` Tier 1 embedded preview + orientation/timezone/subsec/GPS EXIF extractor.
  - [x] `MTKView` color-managed (Display P3) 120Hz viewport with exponential zoom, aspect-clamped pan, true 1:1 `100%` loupe, and mip-aware Metal Sobel focus peaking (`F`).
  - [x] Non-destructive WAL SQLite sidecar catalog (`SidecarCatalog`), baseline temporal burst grouper, and ANE foreground-mask + Accelerate `vDSP` burst sharpness scorer.
  - [x] Orthogonal Apple M2 GPU & subsystem verification harness (`KestrelVerify`).
- **Acceptance Criteria:**
  - [x] Non-blocking startup (`0.17 ms` sync main-thread init) and $O(1)$ `PhotoKit` album listing.
  - [x] Mipmapped Display P3 GPU decode + bounded `TextureCache` LRU & memory-pressure eviction verified on Apple M2.

---

## Phase 1 — MVP: Smart Grouping, Burst Culling & Apple Photos Ingest (`🚧 Partially Pulled Into Phase 0`)
**Goal:** Ship a genuinely useful daily-driver RAW culling tool that beats traditional grid sorting and syncs picks into Apple Photos.

- **Deliverables:**
  - [x] Local WAL SQLite sidecar catalog (`KestrelCore`) storing pick/reject flags, sharpness scores, and species labels.
  - [x] Baseline keyboard-first triage (`←`/`→` continuous cross-group, `↑`/`↓` group step, `P`, `X`, `U`, `Space`/`Z` 1:1 loupe, `F` focus peaking, `I` inspector).
  - [x] Baseline subject-aware burst sharpness ranker (`VNGenerateForegroundInstanceMaskRequest` + Accelerate `vDSP` luminance-normalized gradient energy → verified crown badge).
  - [ ] Decoupled service protocol layer (`KestrelCore/Contracts`) separating `KestrelUI` from all compute, ML, and `PhotoKit` backends.
  - [ ] Multi-signal ANE auto-grouper: EXIF timestamps + `VNGenerateImageFeaturePrintRequest` + `VNTranslationalImageRegistrationRequest` + tile focus-shift check → classifies **Bursts**, **Focus Bracket Candidates**, **Panorama Candidates**, and **Singles** (plusVision aesthetics composite scoring).
  - [ ] Manual group overrides (Split, Merge, Reclassify) and `Return` (Commit Group & advance).
  - [ ] **Group-First Gallery Grid (`G` / `⌘1`):** Zoomed-out Apple Photos–style grid rendering **one tile per group** with subtle stacked-card edges and a single top-left `[icon count]` pill on Bursts, Focus Stacks, and Panoramas (zero badge clutter on Singles), hover-skimming across bursts, and pinch/slider tile sizing.
  - [ ] **Insights & Sightings Map (`⌘3` — Optics & Map Foundation):** Native `MapKit` clustered thumbnail map (auto-collapsing when a shoot has no GPS and filtering stale `>24h` GPS fixes) + `SwiftCharts` **Focal Length** and **Camera & Lens** cards where clicking any pin/bar filters the Gallery Grid.
  - [ ] **2-Up Synced 100% Compare (`C` key):** Side-by-side locked-pan/locked-zoom Metal viewports auto-centered on the detected subject.
  - [ ] **Stage & Ingest to Apple Photos (`⌘⇧E`):** `PhotoKit` `PHAssetCreationRequest` & disk export pipeline sending picked RAWs/exports into Apple Photos with album creation and IPTC metadata.
- **Acceptance Criteria:**
  - [ ] Correctly classifies bursts, focus brackets, and panorama sweeps with `> 90%` accuracy on real shoots without manual tagging.
  - [ ] Auto-ranked "Best Shot" places the sharpest-on-subject frame in the top 1–2 slots on real wildlife bursts.
  - [ ] Picks import cleanly into Apple Photos preserving full RAW, EXIF, GPS, and keywords.

---

## Phase 2 — Metal Focus Stacking Engine (`⏳ Pending`)
**Goal:** Deliver 1-click, halo-free 16-bit GPU focus stacking directly from detected focus brackets.

- **Deliverables:**
  - [ ] Metal compute alignment pipeline (multi-scale affine/homography pyramid correcting handheld drift & focus breathing).
  - [ ] Streaming multi-scale Laplacian pyramid fusion in MSL (keeps peak memory bounded on 16 GB Macs).
  - [ ] Per-slice include/exclude toggles + Focus Coverage Map + before/after split preview via contextual canvas pill.
  - [ ] 16-bit TIFF / 10-bit HEIF / JPEG master export with inherited EXIF/GPS and direct Apple Photos import.
- **Acceptance Criteria:**
  - [ ] Merges a 15-frame 24–45 MP RAW focus stack in `< 4 s` on M-series Apple Silicon with `< 2.5 GB` peak RAM.
  - [ ] No visible seam halos or brightness flicker compared against Creative Commons reference focus brackets.

---

## Phase 3 — Metal Panorama Stitching Engine (`⏳ Pending`)
**Goal:** Deliver 1-click, seamless 16-bit GPU panorama stitching from detected panorama sweeps.

- **Deliverables:**
  - [ ] GPU keypoint extraction + RANSAC homography matching + global rotation bundle adjustment (`Accelerate`).
  - [ ] Planar, Cylindrical, and Spherical projections with automatic FOV-based selection.
  - [ ] Exposure/white-balance gain equalization across overlap zones.
  - [ ] Optimal seam finding + Burt–Adelson multi-band Laplacian pyramid blending in Metal + tiled output for giant (`>16k px`) panoramas.
  - [ ] Contextual floating horizon-leveling dial & auto-crop UI.
- **Acceptance Criteria:**
  - [ ] Stitches a 5-frame 45 MP horizontal sweep in `< 6 s` with seamless sky gradients and zero visible exposure steps.

---

## Phase 4 — Wildlife Species ID (Offline ANE + Optional Online Lookup) (`⏳ Pending`)
**Goal:** Automatic offline species-level identification with geo-prior re-ranking and opt-in online verification.

- **Deliverables:**
  - [ ] Two-stage ANE pipeline: multi-crop subject extractor (`Vision` foreground mask/saliency + `VNClassifyImageRequest` domestic-dog/scene gate + optional MegaDetector once benchmarked) → **BioCLIP 2.5 Huge FP16 (4-part ANE split)** with `MLComputePlan` verification and padded `MLMultiArray` stride handling.
  - [ ] On-demand model pack manager in Settings (download, SHA-256 verify, versioned storage in Application Support, and `com.apple.e5rt.e5bundlecache` cleanup for superseded versions).
  - [ ] Offline spatiotemporal geo-prior (EXIF GPS + `50 → 400 km` adaptive radius + `≤ 3` sparse-record genus fallback + worldwide sanity check + `70%` taxonomic roll-up + custom reptile/fish embeddings).
  - [ ] Quiet Species header in Info Inspector (`I`) with Top-3 popover, 1-click *"Apply to whole burst"*, overconfidence caveat, sidebar **By Species** filter, **Sighting-counted Species Distribution card + taxonomic map pins in `Insights` (`⌘3`)**, and IPTC/XMP species tags on export.
  - [ ] Optional opt-in online verification (`OnlineSpeciesProvider`: candidate-grounded BYO Vision-LLM with Keychain API key + optional BYO Pl@ntNet API for flora; read-only iNaturalist `/v1/taxa` reference links).
- **Acceptance Criteria:**
  - [ ] Offline species ID runs at **~68 ms per crop (~200 ms ANE model time per 3-crop photo)** on M2 ANE with zero network traffic by default.
  - [ ] Online verification works cleanly when explicitly triggered and caches results locally by crop hash.

---

## Phase 5 — Apple Photos Bi-Directional Write-Back & Production Polish (`⏳ Pending`)
**Goal:** Seamless bi-directional write-back to existing Apple Photos libraries and release-grade macOS polish.

- **Deliverables:**
  - [x] Read-only Apple Photos album browser (`PhotoKit`) with progressive iCloud download percentage and task cancellation.
  - [ ] Bi-directional Apple Photos write-back (syncing Picks → Photos Favorites, saving merged stacks/panos & species captions back to source albums).
  - [ ] Full `⌘Z` / `⌘⇧Z` Undo/Redo stack across triage flags, group edits, and species tags.
  - [ ] VoiceOver audit, Reduced Motion support, and thermal throttling tuning on fanless MacBook Air.
  - [ ] Developer ID code signing, Hardened Runtime, notarization, and release `.dmg` packaging.
- **Acceptance Criteria:**
  - [ ] Zero crashes or runaway memory across a 1,000-photo shoot and an iCloud-backed Apple Photos album.
  - [ ] Clean notarization with strict sandbox/privacy entitlements (`NSPhotoLibraryUsageDescription`).

---

## Module Layout (Swift Package Architecture)

```text
Kestrel/
├── Package.swift            # SwiftPM package manifest
├── Sources/
│   ├── KestrelCore/         # Domain models, service contracts (protocols), SQLite catalog, EXIF/IPTC
│   ├── KestrelCompute/      # CIRAWFilter bridge, Metal shaders, focus stacker, panorama stitcher
│   ├── KestrelML/           # Vision wrappers, multi-signal grouper, BioCLIP 2.5 ANE pipeline, online verifiers
│   ├── KestrelPhotos/       # PhotoKit album browser, RAW streamer, staging ingest & write-back
│   ├── KestrelUI/           # Decoupled SwiftUI HIG views, MTKView viewport, compare loupe, inspector
│   ├── KestrelApp/          # Composition root wiring live backends into KestrelUI
│   └── KestrelVerify/       # Orthogonal CLI & Apple Silicon Metal/ANE verification harness
├── Tests/
│   └── KestrelTests/        # Unit, Metal, and grouping benchmark tests
├── scripts/
│   └── bundle-app.sh        # Release (-O) .app bundle packaging & signing script
├── assets/                  # Light & Frosted Dark Windhover app icons
└── docs/                    # Architecture, HIG UX, Roadmap, ADRs, species-id benchmarks
```
