#!/usr/bin/env bash
set -euo pipefail

# Builds a native macOS .pkg installer (dist/Kestrel-Installer.pkg) using Apple's pkgbuild + productbuild.
# Installs:
#   1. /Applications/Kestrel.app (~8 MB native Apple Silicon app)
#   2. /Library/Application Support/Kestrel/Models/bioclip-2.5-vith14-fp16/ (~1.2 GB 4-part ANE model pack, when provided or --generate-model-pack is passed)
#
# Usage:
#   ./scripts/build-pkg-installer.sh [--generate-model-pack] [--model-pack-dir /path/to/pack]
#
# Optional release environment variables (not required for local ad-hoc builds):
#   KESTREL_APP_VERSION          App version string (default: 0.2.0)
#   KESTREL_CODESIGN_IDENTITY    Developer ID Application identity for Kestrel.app (default: ad-hoc '-')
#   KESTREL_ENTITLEMENTS         Optional entitlements plist path for hardened-runtime signing
#   KESTREL_INSTALLER_IDENTITY   Developer ID Installer identity for productbuild --sign
#   KESTREL_NOTARY_PROFILE       notarytool keychain profile for notarization & stapling

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DIST_DIR="${ROOT_DIR}/dist"
APP_VERSION="${KESTREL_APP_VERSION:-0.2.0}"
MODEL_PACK_DIR="${KESTREL_MODEL_PACK_DIR:-${DIST_DIR}/model-pack}"
GENERATE_PACK=0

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

while [[ $# -gt 0 ]]; do
  case "$1" in
    --generate-model-pack)
      GENERATE_PACK=1
      shift
      ;;
    --model-pack-dir)
      if [[ $# -lt 2 ]]; then
        echo "Error: --model-pack-dir requires a path argument." >&2
        exit 1
      fi
      MODEL_PACK_DIR="$2"
      shift 2
      ;;
    *)
      echo "Unknown option: $1" >&2
      exit 1
      ;;
  esac
done

if [[ "${GENERATE_PACK}" -eq 1 && ! -d "${MODEL_PACK_DIR}/part0.mlmodelc" ]]; then
  if ! command -v uv >/dev/null 2>&1; then
    echo "Error: 'uv' is required to run --generate-model-pack but was not found in PATH." >&2
    exit 1
  fi
  echo "==> Generating optimized 4-part BioCLIP 2.5 Neural Engine pack at ${MODEL_PACK_DIR}..."
  uv run "${ROOT_DIR}/docs/research/species-id/code/build_kestrel_pack.py" "${MODEL_PACK_DIR}"
fi

echo "==> Building release Kestrel.app v${APP_VERSION} (lean app binary; model pack packaged separately in .pkg)..."
KESTREL_APP_VERSION="${APP_VERSION}" KESTREL_MODEL_PACK_DIR="/nonexistent" "${ROOT_DIR}/scripts/bundle-app.sh" release

STAGE_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/kestrel-pkg-stage.XXXXXX")"
trap 'rm -rf "${STAGE_ROOT}"' EXIT

APP_PAYLOAD="${STAGE_ROOT}/app_payload/Applications"
mkdir -p "${APP_PAYLOAD}"
cp -R "${DIST_DIR}/Kestrel.app" "${APP_PAYLOAD}/Kestrel.app"

APP_COMPONENT_PKG="${STAGE_ROOT}/KestrelAppComponent.pkg"
pkgbuild \
  --root "${STAGE_ROOT}/app_payload" \
  --identifier "com.nekrutnikolai.kestrel.app" \
  --version "${APP_VERSION}" \
  --ownership recommended \
  --install-location "/" \
  "${APP_COMPONENT_PKG}"

HAS_MODEL_COMPONENT=0
MODEL_COMPONENT_PKG="${STAGE_ROOT}/KestrelBioCLIPComponent.pkg"
if [[ -d "${MODEL_PACK_DIR}" && ( -d "${MODEL_PACK_DIR}/part0.mlmodelc" || -f "${MODEL_PACK_DIR}/manifest.json" ) ]]; then
  validate_model_pack "${MODEL_PACK_DIR}"
  echo "==> Packaging BioCLIP 2.5 Neural Engine model pack component from ${MODEL_PACK_DIR}..."
  MODEL_PAYLOAD="${STAGE_ROOT}/model_payload/Library/Application Support/Kestrel/Models/bioclip-2.5-vith14-fp16"
  mkdir -p "${MODEL_PAYLOAD}"
  cp -R "${MODEL_PACK_DIR}/." "${MODEL_PAYLOAD}/"
  pkgbuild \
    --root "${STAGE_ROOT}/model_payload" \
    --identifier "com.nekrutnikolai.kestrel.bioclip-pack" \
    --version "2.5.0" \
    --ownership recommended \
    --install-location "/" \
    "${MODEL_COMPONENT_PKG}"
  HAS_MODEL_COMPONENT=1
else
  echo "==> Note: No pre-compiled model pack found at ${MODEL_PACK_DIR} (pass --generate-model-pack or --model-pack-dir to include the 1.2 GB ANE pack in the .pkg)."
fi

DIST_XML="${STAGE_ROOT}/distribution.xml"
if [[ "${HAS_MODEL_COMPONENT}" -eq 1 ]]; then
  cat > "${DIST_XML}" <<XML
<?xml version="1.0" encoding="utf-8"?>
<installer-gui-script minSpecVersion="2">
    <title>Kestrel</title>
    <options customize="allow" require-scripts="false" hostArchitectures="arm64"/>
    <choices-outline>
        <line choice="choice_app"/>
        <line choice="choice_model"/>
    </choices-outline>
    <choice id="choice_app" visible="true" enabled="false" selected="true" title="Kestrel for macOS" description="Hardware-accelerated Apple Silicon RAW photo triage, focus stacking, panorama stitching, and sightings map.">
        <pkg-ref id="com.nekrutnikolai.kestrel.app"/>
    </choice>
    <choice id="choice_model" visible="true" enabled="true" selected="true" title="BioCLIP 2.5 Neural Engine Wildlife Pack (1.2 GB)" description="Pre-compiled 4-part FP16 Core ML wildlife &amp; family identification model for instant 100% offline Apple Neural Engine inference.">
        <pkg-ref id="com.nekrutnikolai.kestrel.bioclip-pack"/>
    </choice>
    <pkg-ref id="com.nekrutnikolai.kestrel.app" version="${APP_VERSION}">KestrelAppComponent.pkg</pkg-ref>
    <pkg-ref id="com.nekrutnikolai.kestrel.bioclip-pack" version="2.5.0">KestrelBioCLIPComponent.pkg</pkg-ref>
</installer-gui-script>
XML
else
  cat > "${DIST_XML}" <<XML
<?xml version="1.0" encoding="utf-8"?>
<installer-gui-script minSpecVersion="2">
    <title>Kestrel</title>
    <options customize="never" require-scripts="false" hostArchitectures="arm64"/>
    <choices-outline>
        <line choice="choice_app"/>
    </choices-outline>
    <choice id="choice_app" visible="true" enabled="false" selected="true" title="Kestrel for macOS">
        <pkg-ref id="com.nekrutnikolai.kestrel.app"/>
    </choice>
    <pkg-ref id="com.nekrutnikolai.kestrel.app" version="${APP_VERSION}">KestrelAppComponent.pkg</pkg-ref>
</installer-gui-script>
XML
fi

OUTPUT_PKG="${DIST_DIR}/Kestrel-Installer.pkg"
PRODUCTBUILD_ARGS=(
  --distribution "${DIST_XML}"
  --package-path "${STAGE_ROOT}"
)
if [[ -n "${KESTREL_INSTALLER_IDENTITY:-}" ]]; then
  echo "==> Signing installer package with Developer ID Installer identity..."
  PRODUCTBUILD_ARGS+=(--sign "${KESTREL_INSTALLER_IDENTITY}")
fi
productbuild "${PRODUCTBUILD_ARGS[@]}" "${OUTPUT_PKG}"

if [[ -n "${KESTREL_NOTARY_PROFILE:-}" ]]; then
  echo "==> Submitting ${OUTPUT_PKG} for notarization..."
  xcrun notarytool submit "${OUTPUT_PKG}" --keychain-profile "${KESTREL_NOTARY_PROFILE}" --wait
  xcrun stapler staple "${OUTPUT_PKG}"
fi

echo "==> Ready: ${OUTPUT_PKG}"
