<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="assets/kestrel-icon-dark.png">
    <source media="(prefers-color-scheme: light)" srcset="assets/kestrel-icon.png">
    <img src="assets/kestrel-icon.png" alt="Kestrel app icon" width="144" height="144">
  </picture>
</p>

<h1 align="center">Kestrel</h1>

<p align="center">
  <strong>Meet Kestrel, the photos app built for outdoor photography.</strong><br>
  Turn thousands of bursts, focus stacks, and panoramas into keepers—right on top of your Apple Photos library, with instant arrow-key scrubbing and offline wildlife ID on Apple Silicon.
</p>

<p align="center">
  macOS 15+ · Apple Silicon · <a href="https://developer.apple.com/design/human-interface-guidelines">Native SwiftUI &amp; Metal</a> · <a href="https://github.com/nekrutnikolai/kestrel/releases/latest">Download latest release</a>
</p>

---

Come home from a morning outside with 3,000 RAW files and most photo apps hand you a flat grid and wish you luck. Kestrel works the way you actually shot: it groups your continuous bursts, focus brackets, and panorama sweeps automatically, lets you fly through them with the arrow keys, merges the multi-frame stuff on your Mac's GPU, and puts everything back cleanly inside Apple Photos.

### What it does well

- **Groups first, frames second.** Point Kestrel at your Apple Photos library, an album, an SD card, or a local folder. Bursts are the default and come pre-ranked by subject sharpness so you can pick the sharpest frame and prune the rest in one click (`⌥⌫`). Focus brackets and panorama sweeps are only split out when the frames genuinely look like a bracket or a deliberate sweep—and if Kestrel ever guesses wrong, hit **Not a Pano** / **Not a Stack** and it remembers your call in SQLite.
- **Scrubs fast and stays sharp.** Arrow-key browsing stays instant even on 100,000-photo libraries thanks to a three-tier Metal texture cache and background prefetching. Your Apple Photos crops and color edits show up automatically in previews, while pinch and double-click zoom anchor right under your cursor instead of snapping back to the middle of the frame.
- **Focus stacks and panoramas on the GPU.** Merge macro focus brackets (either creamy **Natural** depth-map fusion or crisp **Detailed** pyramid fusion) or stitch full-resolution panoramas in the background while you keep culling. Inspect the result side by side or pull up the coverage map / alignment seams overlay—and every finished merge saves straight to your **Kestrel Masters** album in Apple Photos.
- **Finds what you shot—offline.** Hit `⌘F` and search naturally for `"bird"`, `"owl"`, `"plant"`, `"mountain"`, `"favorite"`, or `"600mm"`. Run wildlife identification anytime to label species and families across 36,059 taxa completely offline on the Apple Neural Engine using an optional on-device BioCLIP 2.5 pack (optional online verification is strictly opt-in).
- **Culling without constant permission popups.** Deleting from Apple Photos hides shots immediately with zero interruptions, supports full Undo/Redo (`⌘Z` / `⌃Z`), and waits until you empty **Staged Trash** (`⇧⌘⌫`) or quit (`⌘Q`) to ask macOS for confirmation once. Original RAW files on disk are never modified.

---

## Install

Requires an Apple Silicon Mac (`arm64`) running **macOS 15+**.

1. **Download** `Kestrel-0.2.0-arm64.dmg` (~7 MB) from the [latest GitHub Release](https://github.com/nekrutnikolai/kestrel/releases/latest).
2. **Drag `Kestrel.app` into `Applications`**, then open it.
3. **Approve once on first launch** *(Kestrel is currently ad-hoc signed rather than notarized with a paid Apple Developer ID)*:
   - If macOS shows *"Apple could not verify 'Kestrel'"*, click **Done** *(not Move to Trash)*.
   - Open **System Settings → Privacy & Security**, scroll to **Security**, click **Open Anyway**, authenticate, and click **Open**.
   - Or run this once in Terminal:
     ```bash
     xattr -dr com.apple.quarantine /Applications/Kestrel.app
     ```
4. **Optional offline wildlife model (~1.0 GB download / 1.3 GB installed):** Culling, focus stacking, and panoramas work immediately. To enable offline species ID, click the **sparkles** icon in the top-right toolbar (or open **`⌘,` → Wildlife ID**) and choose **Download Wildlife Model (1.3 GB)**. The model downloads from GitHub Releases, verifies SHA-256 checksums, and stays installed across app updates.

To update later, drag the new `Kestrel.app` into `Applications` and click **Replace**—your sidecar catalog, favorites, overrides, and downloaded model pack stay intact.

---

## How it works

Kestrel loads your library metadata immediately, then runs grouping, preview decoding, wildlife ID, and GPU merges in the background so navigation never stalls.

```mermaid
flowchart TD
    Boot["Launch Kestrel\nOpen SQLite sidecar catalog & warm ANE model"] --> Source["Choose source\nApple Photos library, album, SD card, or folder"]
    Source --> Hydrate["Instant index & EXIF grouping\nMount Gallery / Loupe immediately"]

    Hydrate --> UI{"Workspace\nGallery (⌘1) · Loupe (⌘2) · Insights (⌘3)"}
    Hydrate -. "Background chunks (ANE)" .-> Refine["Refine bursts, brackets & panos\nScore sharpness & index scene tags"]
    Refine -. "Persist overrides & tags" .-> UI

    UI --> Search["⌘F Search\nSpecies, vernacular terms, scenes & EXIF"]
    Search --> Scrub["Arrow-key navigation\nPreheat adjacent PhotoKit & GPU textures"]

    Scrub --> Hit{"Cached texture?"}
    Hit -- "Yes" --> Swap["Instant GPU swap"]
    Hit -- "No" --> Fast["Fast preview decode\nHonors Apple Photos edits"]
    Fast --> Swap
    Swap --> Settle{"Paused ≥ 120 ms\nin Loupe?"}
    Settle -- "No" --> Scrub
    Settle -- "Yes (RAW)" --> Full["Full 16-bit Display P3 RAW decode"]
    Full --> Swap

    UI --> Cull["Triage & Undo\nFavorite (F) · Keep Only This (⌥⌫)\nStaged Trash (⌫ → ⇧⌘⌫ batch delete)"]
    UI --> ID["Identify Wildlife (ANE)\nOffline BioCLIP 2.5 · 36,059 taxa\nSubject bounding boxes & ETA ring"]
    ID -. "Updates search & Inspector" .-> UI

    UI --> Merge["Background GPU merges\nFocus Stack · Full-res Panorama\nPulls unadjusted original RAWs"]
    Merge --> Export["Auto-save to 'Kestrel Masters'\nor export HEIF / TIFF / JPEG + XMP (⌘⇧E)"]
```

---

## Under the hood

| Area | How it runs |
| --- | --- |
| **Scrubbing & zoom** | Unified-memory Metal texture cache, dedicated decode queue, 120 ms debounced 16-bit `CIRAWFilter`, and a tiled deep-zoom viewport for ultra-wide panoramas (`1,024 px` mip pyramid). |
| **Apple Photos sync** | `PHCachingImageManager` with zero-copy APFS `clonefile` RAW staging; shows `.fullSizePhoto` edits for browsing while sending unadjusted originals to Focus Stack and Panorama merges. |
| **Scale & persistence** | Local SQLite WAL sidecar (`asset_state`, `classification_feedback`, `staged_photo_deletions`, `merged_masters`) with O(1) in-memory maps and parallel search (`< 15 ms` at 100k photos). |
| **Wildlife ID** | 4-part FP16 BioCLIP 2.5 Huge (`ViT-H/14`) running 100% on the Apple Neural Engine, paired with a 36,059-taxon embedding bank, geographic frequency prior, and negative non-wildlife prompts. |
| **Focus stacking** | Metal compute shaders with 6-DOF alignment, automatic bokeh noise gate, **Natural** (guided depth map) and **Detailed** (linear pyramid) modes, and bounded memory for 100+ slice stacks. |
| **Panorama stitching** | Two-pass proxy-to-full-sensor column streaming in 16-bit linear Display P3, 3D rotation bundle adjustment, horizon wave straightening, vignette compensation, Graph-Cut seams, and Boundary Warp. |

---

## Keyboard shortcuts

| Shortcut | Action |
| --- | --- |
| `⌘1` / `⌘2` / `⌘3` | Switch to **Gallery**, **Loupe**, or **Insights** (`G` toggles Gallery ↔ Loupe) |
| `⌘F` | Focus **Search** |
| `←` / `→` | Previous / next photo (steps cleanly across groups in Loupe) |
| `↑` / `↓` | Previous / next group |
| `F` or `.` | Toggle **Favorite** (synced to Apple Photos) |
| `Space` or `Z` | Toggle **Fit ↔ 100% 1:1** zoom (or pinch / double-click under cursor) |
| `⌘+` / `⌘-` | Zoom in / out |
| `⌥⌘F` | Toggle **Focus Peaking** |
| `C` | Toggle **2-Up Synced Compare** |
| `⌥⌫` | **Keep Only This** (or winner in Compare) — stage/trash the rest of the group |
| `I` or `⌥⌘I` | Toggle **Info Inspector** (click the species card in Loupe to outline the animal) |
| `⌘-Click` / `⇧-Click` / `⌘A` | Multi-select in Gallery or Loupe filmstrip |
| `⌫` / `⌘⌫` | Stage Apple Photos deletion (or move local files to Finder Trash) |
| `⇧⌘⌫` | Commit **Staged Trash** in one Apple Photos confirmation prompt |
| `⌘⇧E` | Export favorites and merged masters (`HEIF`, `TIFF`, `JPEG` + XMP) |
| `⌘Z` / `⌃Z` · `⇧⌘Z` / `⌃Y` | Undo / Redo |

Press `?` or `⌘/` in the app anytime for the searchable shortcuts sheet and Kestrel Help window.

---

## Build & run

Requires an Apple Silicon Mac (`arm64`) running **macOS 15+** with Xcode or Swift 6 Command Line Tools:

```bash
# Run the verification suite & hardware telemetry (fails on skips/CPU fallback with these flags)
swift run --build-system native --disable-sandbox KestrelVerify --require-gpu --require-ane

# Build a self-contained dist/Kestrel.app (embeds dist/model-pack if present)
./scripts/bundle-app.sh release
open dist/Kestrel.app

# Build a lean drag-to-Applications .dmg (users download the wildlife model in-app)
./scripts/build-dmg.sh release

# Package the offline BioCLIP 2.5 model pack for GitHub Releases (add --publish to upload with gh)
./scripts/package-model-release.sh
```

### Rebuilding the offline wildlife model pack

`dist/model-pack/` isn't committed to git. To rebuild the 4-part Core ML Neural Engine pack from public BioCLIP 2.5 weights:

```bash
python3 docs/research/species-id/code/build_kestrel_pack.py dist/model-pack
```

At launch, Kestrel automatically looks for the pack in:
1. `Kestrel.app/Contents/Resources/ModelPack/`
2. `~/Library/Application Support/Kestrel/Models/`
3. `/Library/Application Support/Kestrel/Models/`
4. `KESTREL_MODEL_PACK_DIR` or `./dist/model-pack`

If you redistribute the model pack, include the generated `THIRD_PARTY_NOTICES.txt` (bundled automatically into `Kestrel.app/Contents/Resources/`). `bundle-app.sh` also verifies `SHA256SUMS` automatically when present in the model-pack directory.

---

## Docs

- [Engineering Log](docs/ENGINEERING_LOG.md) — Chronological record of user reports, audits, root causes, and fixes.
- [Architecture](docs/ARCHITECTURE.md) — Full module boundaries, data flow, and SQLite schema.
- [Computational Photography Research](docs/COMPUTATIONAL_PHOTOGRAPHY_RESEARCH.md) — Focus stacking and panorama engine design vs. industry tools.
- [UX & HIG Design](docs/UX_HIG_DESIGN.md) — Interface layout and keyboard-first culling rationale.
- [Roadmap](docs/ROADMAP.md) — Target architecture and milestone status.
- [Decisions](docs/DECISIONS.md) — Architecture decision records (ADRs).
- [Species ID Research](docs/SPECIES_ID_RESEARCH.md) & [ANE Benchmarks](docs/research/species-id/README.md) — Model selection, calibration, and M2 throughput notes.

---

## License

Copyright (c) 2026 Nikolai Nekrutenko. Released under the **[Kestrel Non-Commercial License 1.0](LICENSE)** — free for personal, educational, academic research, and non-profit use. Commercial use requires prior written permission from the copyright holder. Photographs and merged masters created with Kestrel remain solely your property.
