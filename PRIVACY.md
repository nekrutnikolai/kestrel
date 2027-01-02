# Privacy Policy

**Last updated:** January 2, 2027

Kestrel is built for photographers who want their library to stay on their own Mac. There are no accounts, no cloud sync services run by Kestrel, no analytics, no telemetry, and no automatic crash reporters.

## 1. Local by default

Everything Kestrel does—scanning folders, reading EXIF metadata, grouping bursts, ranking sharpness, stacking focus brackets, stitching panoramas, and storing your picks and overrides—runs locally on your Mac. Kestrel does not send usage data or library contents anywhere automatically.

## 2. Your original photos are never modified

- **Local folders and SD cards:** Kestrel opens local RAW, HEIC, and JPEG files read-only. Deleting a local file moves it to the macOS Finder Trash via standard system APIs.
- **Apple Photos library:** Kestrel reads previews and originals through Apple's PhotoKit APIs. Favoriting (`F`), saving merged outputs to your **"Kestrel Masters"** album, and emptying **Staged Trash** (`⇧⌘⌫`) happen strictly through PhotoKit—staged deletions always wait for macOS confirmation before moving items to *Recently Deleted*.

## 3. Offline Wildlife ID

Wildlife species identification runs 100% on-device on the Apple Neural Engine using BioCLIP 2.5.

- The model pack is optional. Kestrel only connects to the internet for Wildlife ID if you click **Download Wildlife Model**.
- Downloading the model contacts GitHub Releases over HTTPS (`models-bioclip25-v1`) and verifies SHA-256 checksums for every artifact before installation. No photo data or personal information is uploaded during download.
- You can remove the downloaded model pack at any time from **Settings → Wildlife ID**. If you linked an external folder instead of downloading a managed copy, removing it only unlinks the folder—your files are never deleted.

## 4. Optional online verification (off by default)

Kestrel includes an optional, bring-your-own-key **Verify Online** action for second-opinion species checks (Vision-LLM or Pl@ntNet). It is **off by default** and never runs in the background.

When you explicitly click **Verify Online**:

- Kestrel generates an **EXIF-stripped crop** (`<= 1024 px`) with camera metadata and GPS tags removed.
- Exact GPS coordinates are never sent. Only if you explicitly turn on the coarse-location toggle does Kestrel share an approximate **~10 km** location.
- Requests go over HTTPS directly to the provider you chose, authenticated with your own API key stored in the **macOS Keychain**.

## 5. Diagnostics & feedback

Nothing is sent automatically when something goes wrong.

- **`Help → Copy Diagnostics`** builds a plain-text summary you can inspect before pasting into a bug report. It **excludes** photo filenames, album names, GPS coordinates, and API keys.
- **Classification feedback** is stored locally in SQLite and is only exported to a file when you explicitly click **Export JSON…**.

## 6. Local storage locations

Kestrel keeps its data in standard local macOS locations that you can inspect or delete anytime:

```text
~/Library/Application Support/Kestrel/
├── catalog.sqlite                                           # Sidecar picks, sharpness scores, overrides, feedback, staged trash
├── MergedArtifacts/                                         # Cached focus-stack / panorama previews, alignment maps, tile pyramids
└── Models/                                                  # Optional downloaded BioCLIP 2.5 model pack

~/Library/Caches/com.nekrutnikolai.kestrel/
└── com.apple.e5rt.e5bundlecache                             # Compiled Core ML ANE caches (cleared on model switch/removal)

~/Library/Preferences/com.nekrutnikolai.kestrel.plist        # Local app preferences
```

Optional API keys for **Verify Online** are stored in your **macOS Keychain**.

## 7. Changes & contact

If Kestrel's privacy behavior ever changes, this document will be updated alongside the code. Questions or concerns? Open an issue at [github.com/nekrutnikolai/kestrel/issues](https://github.com/nekrutnikolai/kestrel/issues/new/choose).
