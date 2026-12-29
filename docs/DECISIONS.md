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

- **Context:** High-accuracy wildlife species classifiers (e.g., BioCLIP / iNat21 ViT/ConvNeXt + optional MegaDetector) are 150–600 MB even when FP16/INT8 quantized—too heavy to bloat every app binary update.
- **Decision:** Keep the core Kestrel binary lightweight and download versioned, SHA-256-verified `.mlpackage` model packs on first opt-in enablement into `~/Library/Application Support/Kestrel/Models/`. Pair with an embedded lightweight offline geo-prior table.
- **Consequences:**
  - Fast app installs and updates; models can evolve independently (e.g., swapping to newer BioCLIP or regional bird/mammal packs).
  - Requires a clean model-manager UI in Settings and graceful fallback to Apple's built-in `VNRecognizeAnimalsRequest` when no species pack is installed yet.

---

## ADR-005: Explicit Opt-In Privacy Contract for Online Species Lookup

- **Context:** Offline models handle ~80–90% of clear wildlife shots well, but edge cases (distant juvenile raptors, rare morphs, occluded subjects) benefit from online biodiversity databases or Vision-LLMs.
- **Decision:** Online lookup is **off by default**, requires explicit user action (**"Verify Online"**) or opt-in auto-assist, and sends **only a downscaled JPEG crop of the animal** with camera EXIF/serials stripped (and optional coarsened ~10 km GPS + month). API keys for optional BYO Vision-LLMs live strictly in macOS Keychain.
- **Consequences:**
  - Strong privacy story (location of sensitive/endangered wildlife isn't leaked; unpicked personal photos never leave the Mac).
  - Clean provider protocol (`OnlineSpeciesProvider`) lets iNaturalist and BYO VLM backends coexist cleanly.

---

## ADR-006: Non-Destructive Local SQLite Catalog (No RAW Mutation)

- **Context:** Photographers expect culling tools to never corrupt or alter original RAW files on SD cards or disks.
- **Decision:** Store all embeddings, sharpness scores, grouping graphs, picks/rejects, and species IDs in a local SQLite catalog keyed by partial content hash + path / PhotoKit `localIdentifier`. Only write IPTC/XMP metadata onto **exported copies / newly created Apple Photos assets** (or optional XMP sidecars if user enables them later).
- **Consequences:**
  - Zero risk of RAW file corruption; instant re-opening of previously scanned folders.

---

## Open Questions for Before Phase 1 Coding

1. **Primary camera body / RAW formats to test first:** Which camera(s) (e.g., Sony ARW, Canon CR3, Nikon NEF, Fujifilm RAF, OM/Olympus ORF) should be in the initial Phase 0 test suite?
2. **Preferred master format sent to Apple Photos:** 10-bit HEIF (tiny, HDR-ready, great for iCloud) vs. 16-bit TIFF (maximum editability, large) vs. full-quality JPEG? (Plan: default to 10-bit HEIF or high-quality JPEG for Apple Photos with a 1-click setting for 16-bit TIFF.)
3. **Initial Wildlife Species Model Pack *(Resolved — see [SPECIES_ID_RESEARCH.md](SPECIES_ID_RESEARCH.md))*:** Use MIT-licensed **BioCLIP 2 (`ViT-L/14`) + `MDv6-mit-yolov9-c`** as the Default Pack and **BioCLIP 2.5 Huge (`ViT-H/14`, 4-part ANE split) + `MDv1000-redwood`** as the optional Pro Pack, paired with a CC0/CC-BY GBIF H3 offline geo-prior (avoiding `iNat21` `CC-BY-NC-4.0` checkpoints and `SpeciesNet`'s narrow 2.5k-taxon camera-trap taxonomy).
