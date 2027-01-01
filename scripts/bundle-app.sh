#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CONFIG="${1:-release}"
APP_NAME="Kestrel"
APP_VERSION="${KESTREL_APP_VERSION:-0.2.0}"
BUILD_NUMBER="${KESTREL_BUILD_NUMBER:-2}"
APP_BUNDLE="${KESTREL_OUTPUT_APP_BUNDLE:-${ROOT_DIR}/dist/${APP_NAME}.app}"
CONTENTS_DIR="${APP_BUNDLE}/Contents"
MACOS_DIR="${CONTENTS_DIR}/MacOS"
RESOURCES_DIR="${CONTENTS_DIR}/Resources"

JOBS_ARGS=(-j "${KESTREL_BUILD_JOBS:-4}")

TMPDIR_WORK="$(mktemp -d "${TMPDIR:-/tmp}/kestrel-bundle.XXXXXX")"
trap 'rm -rf "${TMPDIR_WORK}"' EXIT

validate_model_pack() {
  local pack_dir="$1"
  if [[ ! -f "${pack_dir}/manifest.json" ]]; then
    echo "Error: model pack missing manifest.json at ${pack_dir}" >&2
    return 1
  fi
  for part in part0 part1 part2 part3; do
    if [[ ! -d "${pack_dir}/${part}.mlmodelc" ]]; then
      echo "Error: model pack missing ${part}.mlmodelc at ${pack_dir}" >&2
      return 1
    fi
  done

  python3 - "${pack_dir}" <<'PY'
import hashlib, json, pathlib, sys

pack = pathlib.Path(sys.argv[1])
manifest_path = pack / "manifest.json"
try:
    manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
except Exception as exc:
    print(f"Error: invalid manifest.json in {pack}: {exc}", file=sys.stderr)
    sys.exit(1)

for key in ("embeddingsFilename", "taxonomyFilename", "geoPriorFilename"):
    name = manifest.get(key)
    if name and not (pack / name).is_file():
        print(f"Error: model pack missing {name} referenced by {key}", file=sys.stderr)
        sys.exit(1)

def verify_sha256(file_path: pathlib.Path, expected: str) -> None:
    digest = hashlib.sha256()
    with file_path.open("rb") as fh:
        for chunk in iter(lambda: fh.read(1024 * 1024), b""):
            digest.update(chunk)
    actual = digest.hexdigest().lower()
    if actual != expected.lower():
        print(f"Error: SHA-256 mismatch for {file_path.name}: expected {expected}, got {actual}", file=sys.stderr)
        sys.exit(1)

verified = 0
artifacts = manifest.get("artifacts")
if isinstance(artifacts, list):
    for art in artifacts:
        if not isinstance(art, dict):
            continue
        filename = art.get("filename")
        expected = art.get("sha256")
        if filename and expected and (pack / filename).is_file():
            verify_sha256(pack / filename, expected)
            verified += 1

sums_file = pack / "SHA256SUMS"
if sums_file.is_file():
    for raw in sums_file.read_text(encoding="utf-8").splitlines():
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        parts = line.split()
        if len(parts) < 2:
            continue
        expected, rel_name = parts[0], parts[1].lstrip("*")
        target = pack / rel_name
        if not target.is_file():
            print(f"Error: SHA256SUMS references missing file {rel_name}", file=sys.stderr)
            sys.exit(1)
        verify_sha256(target, expected)
        verified += 1

if verified > 0:
    print(f"==> Verified {verified} SHA-256 checksum(s) in {pack}")
else:
    print(f"==> Validated part0..part3 and manifest.json in {pack} (no SHA-256 entries present)")
PY
}

echo "==> Building KestrelApp (${CONFIG})..."
# Note: `--build-system native` is required on CLT-only macOS toolchains where SwiftPM's default
# build system fails with an `XCBuild.SwiftBuildMessage` error without full Xcode.
swift build --package-path "${ROOT_DIR}" --build-system native --disable-sandbox "${JOBS_ARGS[@]}" -c "${CONFIG}" --product KestrelApp

# Resolve the built binary directly to avoid a second `swift build` invocation.
BIN_PATH=""
if [[ -x "${ROOT_DIR}/.build/${CONFIG}/KestrelApp" ]]; then
  BIN_PATH="${ROOT_DIR}/.build/${CONFIG}/KestrelApp"
else
  for candidate in "${ROOT_DIR}/.build/"*"/${CONFIG}/KestrelApp"; do
    if [[ -x "${candidate}" ]]; then
      BIN_PATH="${candidate}"
      break
    fi
  done
fi

if [[ -z "${BIN_PATH}" || ! -x "${BIN_PATH}" ]]; then
  echo "Error: compiled binary not found under ${ROOT_DIR}/.build for config '${CONFIG}'" >&2
  exit 1
fi

echo "==> Assembling ${APP_BUNDLE} (v${APP_VERSION})..."
rm -rf "${APP_BUNDLE}"
mkdir -p "${MACOS_DIR}" "${RESOURCES_DIR}"
cp "${BIN_PATH}" "${MACOS_DIR}/${APP_NAME}"
chmod +x "${MACOS_DIR}/${APP_NAME}"

# Optional: Embed pre-compiled BioCLIP 2.5 Neural Engine pack inside Kestrel.app/Contents/Resources/ModelPack
# Set KESTREL_MODEL_PACK_DIR=/path/to/pack (or place pack at dist/model-pack) to build a batteries-included .app.
MODEL_PACK_SRC="${KESTREL_MODEL_PACK_DIR:-${ROOT_DIR}/dist/model-pack}"
if [[ -d "${MODEL_PACK_SRC}" && "${MODEL_PACK_SRC}" != "/nonexistent" ]]; then
  if [[ -d "${MODEL_PACK_SRC}/part0.mlmodelc" || -f "${MODEL_PACK_SRC}/manifest.json" ]]; then
    validate_model_pack "${MODEL_PACK_SRC}"
    echo "==> Embedding BioCLIP 2.5 Neural Engine model pack from ${MODEL_PACK_SRC}..."
    mkdir -p "${RESOURCES_DIR}/ModelPack"
    cp -cR "${MODEL_PACK_SRC}/." "${RESOURCES_DIR}/ModelPack/" 2>/dev/null || cp -R "${MODEL_PACK_SRC}/." "${RESOURCES_DIR}/ModelPack/"
    if [[ -f "${MODEL_PACK_SRC}/THIRD_PARTY_NOTICES.txt" ]]; then
      cp "${MODEL_PACK_SRC}/THIRD_PARTY_NOTICES.txt" "${RESOURCES_DIR}/THIRD_PARTY_NOTICES.txt"
    fi
  fi
fi

# Also copy THIRD_PARTY_NOTICES.txt from default model-pack if present when bundling a lean app.
if [[ ! -f "${RESOURCES_DIR}/THIRD_PARTY_NOTICES.txt" && -f "${ROOT_DIR}/dist/model-pack/THIRD_PARTY_NOTICES.txt" ]]; then
  cp "${ROOT_DIR}/dist/model-pack/THIRD_PARTY_NOTICES.txt" "${RESOURCES_DIR}/THIRD_PARTY_NOTICES.txt"
fi

# Copy Dark & Light icon PNGs into Resources and generate Kestrel.icns
ICON_LIGHT="${ROOT_DIR}/assets/kestrel-icon.png"
ICON_DARK="${ROOT_DIR}/assets/kestrel-icon-dark.png"
if [[ -f "${ICON_DARK}" ]]; then
  cp "${ICON_DARK}" "${RESOURCES_DIR}/KestrelIconDark.png"
fi

if [[ -f "${ICON_LIGHT}" ]]; then
  cp "${ICON_LIGHT}" "${RESOURCES_DIR}/KestrelIconLight.png"
  ICONSET_DIR="${TMPDIR_WORK}/Kestrel.iconset"
  mkdir -p "${ICONSET_DIR}"
  for sz in 16 32 128 256 512; do
    sips -s format png -z "${sz}" "${sz}" "${ICON_LIGHT}" --out "${ICONSET_DIR}/icon_${sz}x${sz}.png" >/dev/null
    sz2=$((sz * 2))
    sips -s format png -z "${sz2}" "${sz2}" "${ICON_LIGHT}" --out "${ICONSET_DIR}/icon_${sz}x${sz}@2x.png" >/dev/null
  done
  if ! iconutil -c icns "${ICONSET_DIR}" -o "${RESOURCES_DIR}/Kestrel.icns" 2>/dev/null; then
    python3 - "${ICONSET_DIR}" "${RESOURCES_DIR}/Kestrel.icns" <<'PY'
import pathlib, struct, sys

iconset = pathlib.Path(sys.argv[1])
out_path = pathlib.Path(sys.argv[2])
chunks = [
    (b"icp4", "icon_16x16.png"),
    (b"icp5", "icon_32x32.png"),
    (b"icp6", "icon_32x32@2x.png"),
    (b"ic07", "icon_128x128.png"),
    (b"ic08", "icon_256x256.png"),
    (b"ic09", "icon_512x512.png"),
    (b"ic10", "icon_512x512@2x.png"),
    (b"ic11", "icon_16x16@2x.png"),
    (b"ic13", "icon_128x128@2x.png"),
    (b"ic14", "icon_256x256@2x.png"),
]
body = bytearray()
for tag, name in chunks:
    data = (iconset / name).read_bytes()
    body.extend(tag)
    body.extend(struct.pack(">I", len(data) + 8))
    body.extend(data)
out_path.write_bytes(b"icns" + struct.pack(">I", len(body) + 8) + bytes(body))
PY
  fi
fi

cat > "${CONTENTS_DIR}/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key>
  <string>en</string>
  <key>CFBundleExecutable</key>
  <string>Kestrel</string>
  <key>CFBundleIconFile</key>
  <string>Kestrel</string>
  <key>CFBundleIdentifier</key>
  <string>com.nekrutnikolai.kestrel</string>
  <key>CFBundleInfoDictionaryVersion</key>
  <string>6.0</string>
  <key>CFBundleName</key>
  <string>Kestrel</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>CFBundleShortVersionString</key>
  <string>${APP_VERSION}</string>
  <key>CFBundleVersion</key>
  <string>${BUILD_NUMBER}</string>
  <key>LSApplicationCategoryType</key>
  <string>public.app-category.photography</string>
  <key>LSMinimumSystemVersion</key>
  <string>15.0</string>
  <key>NSHighResolutionCapable</key>
  <true/>
  <key>NSPhotoLibraryUsageDescription</key>
  <string>Kestrel reads your Apple Photos albums to group bursts, focus stacks, and panoramas, and saves your favorites and merged masters back to Apple Photos.</string>
  <key>NSPhotoLibraryAddUsageDescription</key>
  <string>Kestrel imports your favorite RAW photos and merged focus stacks or panoramas into Apple Photos.</string>
  <key>CFBundleDocumentTypes</key>
  <array>
    <dict>
      <key>CFBundleTypeName</key>
      <string>Folder</string>
      <key>CFBundleTypeRole</key>
      <string>Viewer</string>
      <key>LSHandlerRank</key>
      <string>Alternate</string>
      <key>LSItemContentTypes</key>
      <array>
        <string>public.folder</string>
      </array>
    </dict>
    <dict>
      <key>CFBundleTypeName</key>
      <string>RAW &amp; Photographic Image</string>
      <key>CFBundleTypeRole</key>
      <string>Viewer</string>
      <key>LSHandlerRank</key>
      <string>Alternate</string>
      <key>LSItemContentTypes</key>
      <array>
        <string>public.raw-image</string>
        <string>public.image</string>
      </array>
    </dict>
  </array>
</dict>
</plist>
PLIST

# Support optional Developer ID signing while defaulting to ad-hoc signing for local builds.
CODESIGN_IDENTITY="${KESTREL_CODESIGN_IDENTITY:--}"
CODESIGN_ARGS=(--force --sign "${CODESIGN_IDENTITY}")
if [[ "${CODESIGN_IDENTITY}" != "-" ]]; then
  echo "==> Signing ${APP_BUNDLE} with Developer ID identity..."
  CODESIGN_ARGS+=(--options runtime --timestamp)
  if [[ -n "${KESTREL_ENTITLEMENTS:-}" && -f "${KESTREL_ENTITLEMENTS}" ]]; then
    CODESIGN_ARGS+=(--entitlements "${KESTREL_ENTITLEMENTS}")
  fi
else
  echo "==> Ad-hoc signing ${APP_BUNDLE}..."
fi
codesign "${CODESIGN_ARGS[@]}" "${APP_BUNDLE}"

echo "==> Ready: ${APP_BUNDLE}"
