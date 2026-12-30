# Kestrel — Execution Roadmap

This roadmap breaks Kestrel into six incremental, testable phases. Each phase produces a runnable native macOS app adhering to [Apple's Human Interface Guidelines](https://developer.apple.com/design/human-interface-guidelines) with clear acceptance criteria so work can proceed cleanly across future sessions.

---

## Phase 0 — Foundation & RAW Metal Harness
**Goal:** Stand up the native SwiftUI + Metal macOS app shell and validate fast RAW previewing + 16-bit GPU decoding on real camera files.

- **Deliverables:**
  - App project setup (`Kestrel.xcodeproj` / modular Swift Packages: `KestrelCore`, `KestrelCompute`, `KestrelML`, `KestrelPhotos`, `KestrelUI`).
  - `NavigationSplitView` skeleton with drag-and-drop folder opening.
  - `RAWDecoder` protocol + `CIRAWFilter` GPU decoder and `CGImageSource` Tier 1 embedded preview + EXIF extractor.
  - `MTKView` color-managed (Display P3) image viewport with smooth 120Hz pan, zoom, and fit-to-screen.
  - Synthetic & real RAW test fixture harness (burst, focus bracket, panorama, wildlife shots).
- **Acceptance Criteria:**
  - Opening a folder of 200 RAW files displays thumbnails in `< 2 s`.
  - Pan/zoom on a 45 MP RAW renders smoothly at 60–120 FPS with `< 1.5 GB` RAM.

---

## Phase 1 — MVP: Smart Grouping, Burst Culling & Apple Photos Ingest
**Goal:** Ship a genuinely useful daily-driver RAW culling tool that beats traditional grid sorting and syncs picks into Apple Photos.

- **Deliverables:**
  - Local SQLite sidecar catalog (`KestrelCore`) storing asset metadata, embeddings, scores, and pick/reject flags.
  - Multi-signal auto-grouper: EXIF timestamps + `VNGenerateImageFeaturePrintRequest` (ANE) + pairwise translation check → classifies **Bursts**, **Focus Bracket Candidates**, **Panorama Candidates**, and **Singles**.
  - Manual group overrides (split, merge, reclassify).
  - Subject-aware burst ranker: `VNGenerateForegroundInstanceMaskRequest` + `VNClassifyImageRequest` + foreground mask + Metal/Accelerate in-mask sharpness + Vision aesthetics → top-pick crown badge.
  - Keyboard-first triage (`←`/`→`, `P`, `X`, `Return`, `Z`, `C` 2-up synced compare centered on subject, `F` focus-peaking overlay).
  - **Stage & Ingest to Apple Photos:** `PhotoKit` export pipeline sending picked RAWs/exports into Apple Photos with album creation and IPTC metadata.
- **Acceptance Criteria:**
  - Correctly groups bursts with `> 90%` accuracy on real wildlife shoots without manual tagging.
  - Auto-ranked "Best Shot" picks the sharpest-on-subject frame in the top 1–2 slots on real bursts.
  - Picks import cleanly into Apple Photos preserving full RAW, EXIF, GPS, and keywords.

---

## Phase 2 — Metal Focus Stacking Engine
**Goal:** Deliver 1-click, halo-free 16-bit GPU focus stacking directly from detected focus brackets.

- **Deliverables:**
  - Metal compute alignment pipeline (multi-scale affine/homography pyramid correcting handheld drift & focus breathing).
  - Streaming multi-scale Laplacian pyramid fusion in MSL (keeps peak memory bounded on 16 GB Macs).
  - Focus-peaking overlay + per-slice include/exclude toggles + Focus Coverage Map + before/after split preview.
  - 16-bit TIFF / 10-bit HEIF / JPEG export with inherited EXIF/GPS and direct Apple Photos import.
- **Acceptance Criteria:**
  - Merges a 15-frame 24–45 MP RAW focus stack in `< 4 s` on M-series Apple Silicon with `< 2.5 GB` peak RAM.
  - No visible seam halos or brightness flicker compared against reference stacks.

---

## Phase 3 — Metal Panorama Stitching Engine
**Goal:** Deliver 1-click, seamless 16-bit GPU panorama stitching from detected panorama sweeps.

- **Deliverables:**
  - GPU keypoint extraction + RANSAC homography matching + global rotation bundle adjustment (`Accelerate`).
  - Planar, Cylindrical, and Spherical projections with automatic FOV-based selection.
  - Exposure/white-balance gain equalization across overlap zones.
  - Optimal seam finding + Burt–Adelson multi-band Laplacian pyramid blending in Metal + tiled output for giant (>16k px) panoramas.
  - Interactive horizon leveling & auto-crop UI.
- **Acceptance Criteria:**
  - Stitches a 5-frame 45 MP horizontal RAW sweep in `< 6 s` with seamless sky gradients and zero visible exposure steps.

---

## Phase 4 — Wildlife Species ID (Offline ANE + Optional Online Lookup)
**Goal:** Automatic offline species-level identification with geo-prior re-ranking and opt-in online verification.

- **Deliverables:**
  - Two-stage ANE pipeline: animal detection/crop (`Vision` foreground mask/saliency + optional MegaDetector Core ML once benchmarked) → fine-grained species classifier (empirically proven **BioCLIP 2.5 Huge FP16, 4-part ANE split**, plus future lighter packs after passing the 264-photo benchmark).
  - On-demand model pack manager in Settings (download, checksum verify, versioned storage in Application Support, and `com.apple.e5rt.e5bundlecache` cleanup for superseded versions).
  - Offline spatiotemporal geo-prior table (EXIF GPS + radius widening + sparse-record safeguards) to boost regionally plausible species.
  - Species Inspector card (top-3 candidates, confirm/override, apply to whole burst, overconfidence caveat) + sidebar **By Species** filter + IPTC/XMP species metadata writing on export/Apple Photos ingest.
  - Optional opt-in online verification provider protocol (candidate-grounded BYO Vision-LLM with Keychain API key storage + optional BYO Pl@ntNet API for flora, sending only stripped downscaled animal crops; public iNaturalist `/v1/taxa` used strictly for read-only taxonomy/reference links).
- **Acceptance Criteria:**
  - Offline species ID runs at **~68 ms per crop (~200 ms ANE model time per 3-crop photo)** on M2 ANE (100% ops on ANE verified via `MLComputePlan`) with zero network traffic by default.
  - Online verification works cleanly when explicitly triggered and caches results locally.

---

## Phase 5 — Apple Photos Library Sidekick & Production Polish
**Goal:** Seamless bi-directional browsing of existing Apple Photos libraries and release-grade macOS polish.

- **Deliverables:**
  - **Apple Photos Sidekick Browser:** Browse Photos albums/date ranges via `PhotoKit`, handle iCloud download progress cleanly, write Favorites/merged stacks/panos/species captions back to Photos.
  - Full Undo/Redo stack, VoiceOver audit, Reduced Motion support, thermal throttling tests on fanless MacBook Air.
  - Code signing, Hardened Runtime, notarization, and release packaging (`.dmg` / notarized `.app`).
- **Acceptance Criteria:**
  - Zero crashes or runaway memory across a 1,000-photo shoot and an iCloud-backed Apple Photos album.
  - Clean notarization with strict sandbox/privacy entitlements (`NSPhotoLibraryUsageDescription`).

---

## Suggested Module Layout (Swift Package Architecture)

```text
Kestrel/
├── Package.swift            # SwiftPM package manifest
├── Sources/
│   ├── KestrelCore/         # Models, SQLite catalog, EXIF/IPTC, grouping & burst ranker
│   ├── KestrelCompute/      # CIRAWFilter bridge, Metal shaders (.metal), focus stacker, pano stitcher
│   ├── KestrelML/           # Vision wrappers, Core ML species pipeline, geo-prior, online lookup providers
│   ├── KestrelPhotos/       # PhotoKit staging ingest + Apple Photos library browser
│   ├── KestrelUI/           # SwiftUI HIG views, MTKView viewport, compare loupe, inspector, settings
│   ├── KestrelApp/          # macOS app entry point
│   └── KestrelVerify/       # CLI / verification harness
├── Tests/
│   └── KestrelTests/        # Unit, Metal golden-image, and grouping benchmark tests
├── scripts/
│   └── bundle-app.sh        # .app bundle packaging script
├── assets/                  # App icons & static assets
└── docs/                    # Architecture, HIG UX, Roadmap, ADRs, species-id benchmarks
```
