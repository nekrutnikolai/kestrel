#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CONFIG="${1:-release}"
APP_NAME="Kestrel"
APP_BUNDLE="${KESTREL_OUTPUT_APP_BUNDLE:-${ROOT_DIR}/dist/${APP_NAME}.app}"
CONTENTS_DIR="${APP_BUNDLE}/Contents"
MACOS_DIR="${CONTENTS_DIR}/MacOS"
RESOURCES_DIR="${CONTENTS_DIR}/Resources"

JOBS_ARGS=()
if [[ -n "${KESTREL_BUILD_JOBS:-}" ]]; then
  JOBS_ARGS=(-j "${KESTREL_BUILD_JOBS}")
fi

echo "==> Building KestrelApp (${CONFIG})..."
swift build --package-path "${ROOT_DIR}" --build-system native --disable-sandbox "${JOBS_ARGS[@]}" -c "${CONFIG}" --product KestrelApp
BIN_DIR="$(swift build --package-path "${ROOT_DIR}" --build-system native --disable-sandbox "${JOBS_ARGS[@]}" -c "${CONFIG}" --show-bin-path)"
BIN_PATH="${BIN_DIR}/KestrelApp"

if [[ ! -x "${BIN_PATH}" ]]; then
  echo "Error: compiled binary not found at ${BIN_PATH}" >&2
  exit 1
fi

echo "==> Assembling ${APP_BUNDLE}..."
rm -rf "${APP_BUNDLE}"
mkdir -p "${MACOS_DIR}" "${RESOURCES_DIR}"
cp "${BIN_PATH}" "${MACOS_DIR}/${APP_NAME}"
chmod +x "${MACOS_DIR}/${APP_NAME}"

# Optional: Embed pre-compiled BioCLIP 2.5 Neural Engine pack inside Kestrel.app/Contents/Resources/ModelPack
# Set KESTREL_MODEL_PACK_DIR=/path/to/pack (or place pack at dist/model-pack) to build a batteries-included .app.
MODEL_PACK_SRC="${KESTREL_MODEL_PACK_DIR:-${ROOT_DIR}/dist/model-pack}"
if [[ -d "${MODEL_PACK_SRC}/part0.mlmodelc" && -d "${MODEL_PACK_SRC}/part3.mlmodelc" ]]; then
  echo "==> Embedding BioCLIP 2.5 Neural Engine model pack from ${MODEL_PACK_SRC}..."
  mkdir -p "${RESOURCES_DIR}/ModelPack"
  cp -cR "${MODEL_PACK_SRC}/." "${RESOURCES_DIR}/ModelPack/" 2>/dev/null || cp -R "${MODEL_PACK_SRC}/." "${RESOURCES_DIR}/ModelPack/"
fi

# Copy Dark & Light icon PNGs into Resources and generate Kestrel.icns
ICON_LIGHT="${ROOT_DIR}/assets/kestrel-icon.png"
ICON_DARK="${ROOT_DIR}/assets/kestrel-icon-dark.png"
if [[ -f "${ICON_DARK}" ]]; then
  cp "${ICON_DARK}" "${RESOURCES_DIR}/KestrelIconDark.png"
fi

if [[ -f "${ICON_LIGHT}" ]]; then
  cp "${ICON_LIGHT}" "${RESOURCES_DIR}/KestrelIconLight.png"
  ICONSET_DIR="${ROOT_DIR}/.build/Kestrel.iconset"
  rm -rf "${ICONSET_DIR}"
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
  rm -rf "${ICONSET_DIR}"
fi

cat > "${CONTENTS_DIR}/Info.plist" <<'PLIST'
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
  <string>0.1.0</string>
  <key>CFBundleVersion</key>
  <string>2</string>
  <key>LSApplicationCategoryType</key>
  <string>public.app-category.photography</string>
  <key>LSMinimumSystemVersion</key>
  <string>15.0</string>
  <key>NSHighResolutionCapable</key>
  <true/>
  <key>NSPhotoLibraryUsageDescription</key>
  <string>Kestrel reads your Apple Photos albums to group bursts, focus stacks, and panoramas, and saves your selected picks and merged masters back to Apple Photos.</string>
  <key>NSPhotoLibraryAddUsageDescription</key>
  <string>Kestrel imports your selected RAW picks and merged focus stacks or panoramas into Apple Photos.</string>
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

echo "==> Ad-hoc signing ${APP_BUNDLE}..."
codesign --force --sign - "${APP_BUNDLE}"

echo "==> Ready: ${APP_BUNDLE}"
