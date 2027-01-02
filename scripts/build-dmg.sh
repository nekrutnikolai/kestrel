#!/usr/bin/env bash
set -euo pipefail

# Builds a lean drag-to-Applications .dmg installer for Kestrel (dist/Kestrel-<version>-arm64.dmg)
# and writes its SHA-256 checksum file (dist/Kestrel-<version>-arm64.dmg.sha256).
# The lean Kestrel.app excludes the embedded 1.2 GB BioCLIP 2.5 model pack so it can be
# downloaded on demand by Kestrel's in-app model downloader (or installed alongside a .pkg).
#
# Usage:
#   ./scripts/build-dmg.sh [release|debug]
#
# Optional release environment variables (not required for local ad-hoc builds):
#   KESTREL_APP_VERSION          App version string (default: 0.2.1)
#   KESTREL_CODESIGN_IDENTITY    Developer ID Application identity for Kestrel.app & .dmg (default: ad-hoc '-')
#   KESTREL_ENTITLEMENTS         Optional entitlements plist path for hardened-runtime app signing
#   KESTREL_NOTARY_PROFILE       notarytool keychain profile for notarization & stapling

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DIST_DIR="${ROOT_DIR}/dist"
CONFIG="${1:-release}"
APP_VERSION="${KESTREL_APP_VERSION:-0.2.1}"
OUTPUT_DMG="${DIST_DIR}/Kestrel-${APP_VERSION}-arm64.dmg"
OUTPUT_SHA256="${OUTPUT_DMG}.sha256"

if [[ "${CONFIG}" == "-h" || "${CONFIG}" == "--help" ]]; then
  echo "Usage: ./scripts/build-dmg.sh [release|debug]"
  exit 0
fi

if [[ "${CONFIG}" != "release" && "${CONFIG}" != "debug" ]]; then
  echo "Error: invalid configuration '${CONFIG}' (expected 'release' or 'debug')." >&2
  exit 1
fi

echo "==> Building lean ${CONFIG} Kestrel.app v${APP_VERSION}..."
KESTREL_APP_VERSION="${APP_VERSION}" KESTREL_MODEL_PACK_DIR="/nonexistent" "${ROOT_DIR}/scripts/bundle-app.sh" "${CONFIG}"

STAGE_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/kestrel-dmg.XXXXXX")"
trap 'rm -rf "${STAGE_ROOT}"' EXIT

echo "==> Staging drag-to-Applications DMG payload..."
cp -R "${DIST_DIR}/Kestrel.app" "${STAGE_ROOT}/Kestrel.app"
ln -s /Applications "${STAGE_ROOT}/Applications"

mkdir -p "${DIST_DIR}"
rm -f "${OUTPUT_DMG}" "${OUTPUT_SHA256}"

echo "==> Creating compressed disk image ${OUTPUT_DMG}..."
hdiutil create \
  -volname "Kestrel ${APP_VERSION}" \
  -srcfolder "${STAGE_ROOT}" \
  -ov \
  -format UDZO \
  "${OUTPUT_DMG}"

if [[ -n "${KESTREL_CODESIGN_IDENTITY:-}" && "${KESTREL_CODESIGN_IDENTITY}" != "-" ]]; then
  echo "==> Signing ${OUTPUT_DMG} with Developer ID identity..."
  codesign --force --sign "${KESTREL_CODESIGN_IDENTITY}" --timestamp "${OUTPUT_DMG}"
fi

if [[ -n "${KESTREL_NOTARY_PROFILE:-}" ]]; then
  echo "==> Submitting ${OUTPUT_DMG} for notarization..."
  xcrun notarytool submit "${OUTPUT_DMG}" --keychain-profile "${KESTREL_NOTARY_PROFILE}" --wait
  xcrun stapler staple "${OUTPUT_DMG}"
fi

(cd "${DIST_DIR}" && shasum -a 256 "$(basename "${OUTPUT_DMG}")" > "${OUTPUT_SHA256}")

echo "==> Ready: ${OUTPUT_DMG}"
echo "==> Checksum: ${OUTPUT_SHA256}"
