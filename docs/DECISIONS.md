# Kestrel — Architectural Decision Records (ADRs)

Key design trade-offs captured upfront so future implementation sessions have clear defaults while keeping reversible seams where opinions may evolve. All user-facing workflows, controls, and macOS system integrations follow [Apple's Human Interface Guidelines](https://developer.apple.com/design/human-interface-guidelines).

---

## ADR-001: Hybrid Apple Photos Integration ("Stage & Ingest" + "Library Sidekick")

- **Context:** Users who shoot RAW often store their curated personal library in Apple Photos (with iCloud sync across devices), but importing raw SD cards directly into Apple Photos first pollutes iCloud with burst rejects and slows down local GPU compute.
- **Decision:** Make **SD Card / Local Folder Staging → Send Picks & Merged Masters to Apple Photos** (`PhotoKit`) the primary workflow, and also provide an **Apple Photos Sidekick Browser** (`PhotoKit`) for running grouping, stacking, stitching, and species ID on albums already in Apple Photos. Never access Apple Photos' internal SQLite database directly.
- **Consequences:**
  - Preserves iCloud storage and keeps Apple Photos curated.
  - Remains 100% App Sandbox–compatible and resilient to macOS Photos schema changes.
  - Requires thoughtful UX for handling iCloud-offloaded RAWs in Sidekick mode (explicit download progress & cancellation).

---

## ADR-002: Native `CIRAWFilter` First, Pluggable `RAWDecoder` Protocol

- **Context:** Supporting camera RAW formats can rely on Apple's built-in `CoreImage` (`CIRAWFilter`) or bundling C/C++ `LibRaw`.
- **Decision:** Default to `CGImageSource` (Tier 1 embedded previews) + `CIRAWFilter` (Tier 2 GPU 16-bit linear decode) behind a `RAWDecoder` protocol.
- **Consequences:**
  - Zero third-party C++ build complexity, native GPU acceleration, automatic macOS camera updates, and faithful Apple color pipelines matching Apple Photos.
  - If a newly released camera body isn't yet supported by macOS RAW, a `LibRawDecoder` adapter can be added later without touching Metal shaders or UI.

---

## ADR-003: Streaming Metal Compute Over Unified Memory

- **Context:** A 20–40 frame 45–60 MP 16-bit RAW focus stack can easily exceed 10 GB of uncompressed texture data if all frames and pyramids are allocated simultaneously.
- **Decision:** Process focus-stack frames sequentially into running GPU pyramid accumulators, and tile stitched panoramas exceeding `MTLDevice` texture/memory budgets.
- **Consequences:**
  - Slightly more intricate Metal pipeline orchestration, but enables reliable execution on base 16 GB Apple Silicon Macs without memory pressure or swap thrashing.

---

## ADR-004: Offline-First Core ML Species Models Delivered On-Demand

- **Context:** Empirically validated wildlife species classifiers are large even in FP16—too heavy to bloat every app binary update. On Apple Silicon, **BioCLIP 2.5 Huge (FP16)** is **1.2 GB split across 4 × ~300 MB `.mlmodelc` parts** so 100% of operations stay on the Apple Neural Engine (verified via `MLComputePlan`; a single 1.2 GB model silently falls back to CPU). It incurs a **14–26 s first-load compile** (`0.3 s` on subsequent cached loads), and macOS creates an additional **~1.2 GB E5 compiled cache** under `~/Library/Caches/<bundle-id>/com.apple.e5rt.e5bundlecache` (requiring old-version cache cleanup on model updates).
- **Decision:** Keep the core Kestrel binary lightweight and download versioned, SHA-256-verified `.mlpackage` / split `.mlmodelc` model packs on first opt-in enablement into `~/Library/Application Support/Kestrel/Models/`. Clean up superseded E5 cache entries on pack upgrade/removal, and pair with an embedded lightweight offline geo-prior table.
- **Consequences:**
  - Fast app installs and updates; models can evolve independently (e.g., swapping to newer BioCLIP or validated lighter packs) while avoiding unbounded cache growth in `com.apple.e5rt.e5bundlecache`.
  - Requires a clean model-manager UI in Settings (reporting both model weight size and compiled cache footprint) and graceful fallback to Apple's built-in `VNGenerateForegroundInstanceMaskRequest` + `VNClassifyImageRequest` when no species pack is installed yet. *(Note: `VNRecognizeAnimalsRequest` only detects domestic cats and dogs and is not used as a wildlife fallback.)*

---

## ADR-005: Explicit Opt-In Privacy Contract for Online Species Lookup

- **Context:** Offline models handle ~80–90% of clear wildlife shots well, but edge cases (distant juvenile raptors, rare morphs, occluded subjects) benefit from external verification. iNaturalist's `/v1/computervision/score_image` endpoint is undocumented/internal and must not be relied on as an image-upload CV provider.
- **Decision:** Online lookup is **off by default**, requires explicit user action (**"Verify Online"**) or opt-in auto-assist, and sends **only a downscaled JPEG crop of the animal** with camera EXIF/serials stripped (and optional coarsened ~10 km GPS + month). Primary verification uses a **candidate-grounded BYO Vision-LLM** (API key stored strictly in macOS Keychain) plus an optional **BYO Pl@ntNet API** for flora. Public iNaturalist `/v1/taxa` is used solely for read-only taxonomy and reference links—never for image uploads.
- **Consequences:**
  - Strong privacy story (location of sensitive/endangered wildlife isn't leaked; unpicked personal photos never leave the Mac).
  - Clean provider protocol (`OnlineSpeciesProvider`) lets candidate-grounded BYO Vision-LLM and optional BYO Pl@ntNet backends coexist cleanly without depending on undocumented endpoints.

---

## ADR-006: Non-Destructive Local SQLite Catalog (No RAW Mutation)

- **Context:** Photographers expect culling tools to never corrupt or alter original RAW files on SD cards or disks.
- **Decision:** Store all embeddings, sharpness scores, grouping graphs, picks/rejects, and species IDs in a local SQLite catalog keyed by partial content hash + path / PhotoKit `localIdentifier`. Only write IPTC/XMP metadata onto **exported copies / newly created Apple Photos assets** (or optional XMP sidecars if user enables them later).
- **Consequences:**
  - Zero risk of RAW file corruption; instant re-opening of previously scanned folders.

---

## ADR-007: Favorites (`♥`) & Reversible Staged Trash Replacing Pick/Reject UX *(Implemented — v0.2.0)*

- **Context:** Maintaining separate `Picked` vs. Apple Photos `Favorite` flags and `Rejected` vs. instant `Staged Trash` / `Keep Only This` (`⌥⌫`) duplicated controls across Sidebar, Loupe, Compare, Gallery, Insights, and Search.
- **Decision:** Retire Pick/Reject UI and filter tokens in favor of Apple Photos–native **Favorites (`♥`, `F` / `.`)**, zero-popup **Staged Trash (`⌫` → single `⇧⌘⌫` PhotoKit confirmation)** backed by `staged_photo_deletions`, and **`Keep Only This` (`⌥⌫`)**. Retain the legacy `pick_state` SQLite column (touched only when explicitly updated, untouched by `.unchanged` `CatalogBatchWrite`) for backward compatibility with existing catalogs.
- **Consequences:** Cleaner Apple Photos muscle memory, fewer toolbar/inspector controls, and `O(k)` delta Undo/Redo (`⌘Z`/`⌃Z`, `⇧⌘Z`/`⌃Y`).

---

## ADR-008: `KestrelVerify` as the Single Canonical Verification Suite *(Implemented — v0.2.0)*

- **Context:** Maintaining a sparse separate `Tests/KestrelTests/` target alongside the comprehensive `KestrelVerify` executable caused drift and duplication.
- **Decision:** Remove `Tests/KestrelTests/` and standardize on `KestrelVerify` as the sole canonical verification and hardware telemetry suite, with explicit `[PASS]` / `[SKIP]` / `[FAIL]` reporting and `--require-gpu` / `--require-ane` enforcement flags (failing non-zero on skips or CPU fallbacks when required).
- **Consequences:** One source of truth covering core invariants, SQLite migrations, security guards, Metal rendering, BioCLIP ANE placement, hosted AppKit UI journeys, and 100k-photo scale telemetry.

---

## ADR-009: `1,024 px` Panorama Tile Pyramid & Persistent Merged-Master Artifacts *(Implemented — v0.2.0)*

- **Context:** Single-texture GPU caps (`16,384 px` on Apple Silicon) and CoreAnimation `CALayer` limits made ultra-wide panoramas blurry or black when zoomed, and keeping diagnostic maps only in volatile RAM lost them on album switches and relaunches.
- **Decision:** Build disk-backed `1,024 × 1,024` Display P3 `PanoramaTilePyramid` mip trees rendered through a 120 Hz `MetalTiledImageViewport` (`<= 128 MB` LRU tile cache), persist lightweight diagnostics (`alignment.png`, `coverage.png`, `preview.jpg`, `reference.jpg`) and tiles under `MergedArtifacts/` (`1 GiB` LRU disk quota), and link them via SQLite `merged_masters` with `COALESCE`-preserving UPSERTs so source groups and exported masters round-trip cleanly.
- **Consequences:** True `1:1` native deep zoom on `40k+ px` panoramas, persistent diagnostics across relaunches, and `"Jump to Source Frames"` provenance navigation.

---

## ADR-010: Network, Manifest, Keychain & Cache Security Hardening *(Implemented — v0.2.0)*

- **Context:** Opt-in online species verification, remote model-pack manifest downloads, and local artifact/trash paths require strict input validation and secret hygiene.
- **Decision:** Enforce HTTPS-only endpoints, block HTTP redirects on authenticated requests, validate `geminiModel` identifiers against path traversal, scrub Pl@ntNet `api-key` parameters from logs and errors, cap remote model-pack manifest downloads at `2 MB`, clamp non-finite (`NaN`/overflow) API confidence values to `[0, 1]`, reject empty species names, and keep `KestrelVerify` completely isolated from `~/.Trash` and `~/Library/Application Support/Kestrel/`.
- **Consequences:** Defense-in-depth for BYO API keys and untrusted remote responses without impacting offline workflows.

---

## Open Questions *(Resolved in Shipped v0.2.0)*

1. **Primary camera body / RAW formats:** Verified across Sony `.ARW`, Canon `.CR2`/`.CR3`, and Fujifilm `.RAF` via native `CIRAWFilter` + APFS `clonefile` staging.
2. **Preferred master format sent to Apple Photos:** Configurable (`10-bit HEIF`, `16-bit LZW TIFF`, `Full-Quality JPEG`); masters exceeding `16,384 px` automatically encode as lossless 16-bit LZW TIFF to bypass HEIC hardware dimension caps.
3. **Initial Wildlife Species Model Pack *(Baseline Proven — see [SPECIES_ID_RESEARCH.md](SPECIES_ID_RESEARCH.md) & [species-id findings](research/species-id/README.md))*:** Shipped MIT-licensed **BioCLIP 2.5 Huge (FP16, 4-part ANE split)** with 36,059 taxa (`dist/model-pack/THIRD_PARTY_NOTICES.txt`), paired with a CC0/CC-BY GBIF offline geo-prior. **BioCLIP 2 (`ViT-L/14`), W8A16 quantization, and `MDv6-mit-yolov9-c`** remain candidate size-reduction optimizations pending benchmark validation.
