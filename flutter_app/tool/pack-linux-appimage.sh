#!/usr/bin/env bash
set -euo pipefail

# Packages the Flutter Linux release bundle into a portable AppImage:
#   flutter_app/dist/PolyMusic-<x86_64|aarch64>.AppImage

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PACKAGING_DIR="$ROOT/linux_packaging"
# shellcheck source=../linux_packaging/common.sh
source "$PACKAGING_DIR/common.sh"

if [[ $# -ge 1 && -n "$1" ]]; then
  BUNDLE_DIR="$1"
else
  BUNDLE_DIR="$(poly_linux_detect_bundle_dir "$ROOT" || true)"
fi

poly_linux_verify_bundle "$BUNDLE_DIR"
poly_linux_require_nonempty \
  "$ROOT/assets/icons/poly_app_icon.png" \
  "$PACKAGING_DIR/icons/hicolor/256x256/apps/com.polyhrom.poly_music.png" \
  "$PACKAGING_DIR/icons/hicolor/512x512/apps/com.polyhrom.poly_music.png" \
  "$PACKAGING_DIR/icons/hicolor/scalable/apps/com.polyhrom.poly_music.svg" \
  "$PACKAGING_DIR/com.polyhrom.poly_music.desktop" \
  "$PACKAGING_DIR/appimage/AppRun"

case "$BUNDLE_DIR" in
  */x64/release/bundle) APP_ARCH="x86_64" ;;
  */arm64/release/bundle) APP_ARCH="aarch64" ;;
  *)
    case "$(uname -m)" in
      x86_64|amd64) APP_ARCH="x86_64" ;;
      aarch64|arm64) APP_ARCH="aarch64" ;;
      *)
        echo "ERROR: Unsupported architecture for AppImage: $(uname -m)" >&2
        exit 1
        ;;
    esac
    ;;
esac

APPDIR="$ROOT/build/linux/pkg-appimage/PolyMusic.AppDir"
rm -rf "$APPDIR"
mkdir -p \
  "$APPDIR/usr/bin" \
  "$APPDIR/usr/share/applications" \
  "$APPDIR/usr/share/icons/hicolor/scalable/apps"

cp -a "$BUNDLE_DIR/." "$APPDIR/usr/bin/"
chmod -R a+rX "$APPDIR/usr/bin"
chmod 0755 "$APPDIR/usr/bin/poly_music"

cp "$PACKAGING_DIR/appimage/AppRun" "$APPDIR/AppRun"
chmod 0755 "$APPDIR/AppRun"

sed 's|^Exec=.*|Exec=poly_music %u|' \
  "$PACKAGING_DIR/com.polyhrom.poly_music.desktop" > "$APPDIR/com.polyhrom.poly_music.desktop"
chmod 0644 "$APPDIR/com.polyhrom.poly_music.desktop"
cp "$APPDIR/com.polyhrom.poly_music.desktop" \
  "$APPDIR/usr/share/applications/com.polyhrom.poly_music.desktop"

for sz in 16x16 24x24 32x32 48x48 64x64 128x128 256x256 512x512; do
  mkdir -p "$APPDIR/usr/share/icons/hicolor/${sz}/apps"
  cp "$PACKAGING_DIR/icons/hicolor/${sz}/apps/com.polyhrom.poly_music.png" \
    "$APPDIR/usr/share/icons/hicolor/${sz}/apps/com.polyhrom.poly_music.png"
  chmod 0644 "$APPDIR/usr/share/icons/hicolor/${sz}/apps/com.polyhrom.poly_music.png"
done

cp "$PACKAGING_DIR/icons/hicolor/scalable/apps/com.polyhrom.poly_music.svg" \
  "$APPDIR/usr/share/icons/hicolor/scalable/apps/com.polyhrom.poly_music.svg"
chmod 0644 "$APPDIR/usr/share/icons/hicolor/scalable/apps/com.polyhrom.poly_music.svg"

cp "$PACKAGING_DIR/icons/hicolor/512x512/apps/com.polyhrom.poly_music.png" "$APPDIR/com.polyhrom.poly_music.png"
cp "$PACKAGING_DIR/icons/hicolor/512x512/apps/com.polyhrom.poly_music.png" "$APPDIR/.DirIcon"
chmod 0644 \
  "$APPDIR/com.polyhrom.poly_music.png" \
  "$APPDIR/.DirIcon"

TOOLS_DIR="$ROOT/build/linux/tools"
TOOL_NAME="appimagetool-${APP_ARCH}.AppImage"
TOOL_PATH="${APPIMAGETOOL_BIN:-$TOOLS_DIR/$TOOL_NAME}"

# Pinned immutable upstream releases + SHA-256 digests (never blind unverified `continuous` downloads)
APPIMAGETOOL_VERSION="1.9.1"
APPIMAGE_RUNTIME_VERSION="20251108"
case "$APP_ARCH" in
  x86_64)
    TOOL_SHA256="ed4ce84f0d9caff66f50bcca6ff6f35aae54ce8135408b3fa33abfc3cb384eb0"
    RUNTIME_SHA256="2fca8b443c92510f1483a883f60061ad09b46b978b2631c807cd873a47ec260d"
    ;;
  aarch64)
    TOOL_SHA256="f0837e7448a0c1e4e650a93bb3e85802546e60654ef287576f46c71c126a9158"
    RUNTIME_SHA256="00cbdfcf917cc6c0ff6d3347d59e0ca1f7f45a6df1a428a0d6d8a78664d87444"
    ;;
  *)
    echo "ERROR: No pinned AppImage checksums for architecture: $APP_ARCH" >&2
    exit 1
    ;;
esac

verify_sha256() {
  local file="$1"
  local expected="$2"
  local actual=""
  if command -v sha256sum >/dev/null 2>&1; then
    actual="$(sha256sum "$file" | awk '{print $1}')"
  elif command -v shasum >/dev/null 2>&1; then
    actual="$(shasum -a 256 "$file" | awk '{print $1}')"
  else
    actual="$(python3 -c 'import hashlib, pathlib, sys; print(hashlib.sha256(pathlib.Path(sys.argv[1]).read_bytes()).hexdigest())' "$file")"
  fi
  if [[ "$actual" != "$expected" ]]; then
    echo "ERROR: SHA-256 mismatch for $file: expected $expected, got $actual" >&2
    return 1
  fi
  return 0
}

if [[ -z "${APPIMAGETOOL_BIN:-}" && -x "$TOOL_PATH" ]]; then
  if ! verify_sha256 "$TOOL_PATH" "$TOOL_SHA256" 2>/dev/null; then
    echo "==> Cached $TOOL_NAME does not match pinned v${APPIMAGETOOL_VERSION} SHA-256; refreshing..."
    rm -f "$TOOL_PATH"
  fi
fi

if [[ ! -x "$TOOL_PATH" ]]; then
  if ! command -v curl >/dev/null 2>&1; then
    echo "ERROR: curl is required to download $TOOL_NAME." >&2
    exit 1
  fi
  mkdir -p "$TOOLS_DIR"
  PINNED_TOOL_URL="https://github.com/AppImage/appimagetool/releases/download/${APPIMAGETOOL_VERSION}/${TOOL_NAME}"
  echo "==> Downloading pinned $TOOL_NAME (v${APPIMAGETOOL_VERSION}) into $TOOLS_DIR..."
  curl -fSL --retry 3 --retry-delay 2 "$PINNED_TOOL_URL" -o "${TOOL_PATH}.tmp"
  if [[ ! -s "${TOOL_PATH}.tmp" ]]; then
    echo "ERROR: Downloaded $TOOL_NAME is empty." >&2
    rm -f "${TOOL_PATH}.tmp"
    exit 1
  fi
  if ! verify_sha256 "${TOOL_PATH}.tmp" "$TOOL_SHA256"; then
    rm -f "${TOOL_PATH}.tmp"
    exit 1
  fi
  chmod 0755 "${TOOL_PATH}.tmp"
  mv "${TOOL_PATH}.tmp" "$TOOL_PATH"
fi

RUNTIME_FILE="${APPIMAGE_RUNTIME_FILE:-$TOOLS_DIR/runtime-${APP_ARCH}}"
if [[ -z "${APPIMAGE_RUNTIME_FILE:-}" && -s "$RUNTIME_FILE" ]]; then
  if ! verify_sha256 "$RUNTIME_FILE" "$RUNTIME_SHA256" 2>/dev/null; then
    echo "==> Cached runtime-${APP_ARCH} does not match pinned ${APPIMAGE_RUNTIME_VERSION} SHA-256; refreshing..."
    rm -f "$RUNTIME_FILE"
  fi
fi

if [[ ! -s "$RUNTIME_FILE" ]]; then
  mkdir -p "$TOOLS_DIR"
  RUNTIME_URL="https://github.com/AppImage/type2-runtime/releases/download/${APPIMAGE_RUNTIME_VERSION}/runtime-${APP_ARCH}"
  if command -v curl >/dev/null 2>&1; then
    echo "==> Caching pinned AppImage type2 runtime (${APP_ARCH}, ${APPIMAGE_RUNTIME_VERSION})..."
    if curl -fSL --max-time 30 --retry 2 "$RUNTIME_URL" -o "${RUNTIME_FILE}.tmp" 2>/dev/null && [[ -s "${RUNTIME_FILE}.tmp" ]]; then
      if ! verify_sha256 "${RUNTIME_FILE}.tmp" "$RUNTIME_SHA256"; then
        rm -f "${RUNTIME_FILE}.tmp"
        exit 1
      fi
      chmod 0755 "${RUNTIME_FILE}.tmp"
      mv "${RUNTIME_FILE}.tmp" "$RUNTIME_FILE"
    else
      rm -f "${RUNTIME_FILE}.tmp"
    fi
  fi
fi

if [[ ! -s "$RUNTIME_FILE" ]]; then
  # Offline / CDN-timeout fallback: extract the embedded official type2 ELF runtime
  # from any existing local PolyMusic AppImage using its exact --appimage-offset.
  for cand in "$ROOT/dist/PolyMusic-${APP_ARCH}.AppImage" "$HOME/poly-music/data/releases"/PolyMusic-*-"${APP_ARCH}".AppImage; do
    if [[ -x "$cand" ]]; then
      off="$("$cand" --appimage-offset 2>/dev/null || true)"
      if [[ "$off" =~ ^[0-9]+$ && "$off" -gt 65536 ]]; then
        if python3 - "$cand" "$off" "${RUNTIME_FILE}.tmp" <<'PY'
import pathlib, sys
src, off, dst = pathlib.Path(sys.argv[1]), int(sys.argv[2]), pathlib.Path(sys.argv[3])
data = src.read_bytes()
if len(data) <= off + 4 or data[:4] != b"\x7fELF" or data[off:off+4] != b"hsqs":
    raise SystemExit(1)
dst.write_bytes(data[:off])
PY
        then
          if verify_sha256 "${RUNTIME_FILE}.tmp" "$RUNTIME_SHA256" 2>/dev/null; then
            chmod 0755 "${RUNTIME_FILE}.tmp"
            mv "${RUNTIME_FILE}.tmp" "$RUNTIME_FILE"
            echo "==> Reused verified type2 runtime from $cand ($off bytes)"
            break
          else
            echo "==> Skipping $cand: extracted runtime SHA-256 mismatch" >&2
          fi
        fi
        rm -f "${RUNTIME_FILE}.tmp"
      fi
    fi
  done
fi

if [[ ! -s "$RUNTIME_FILE" ]]; then
  echo "ERROR: Verified pinned AppImage type2 runtime (${APPIMAGE_RUNTIME_VERSION}, ${APP_ARCH}) unavailable; refusing unpinned fallback." >&2
  exit 1
fi
if [[ -z "${APPIMAGE_RUNTIME_FILE:-}" ]]; then
  verify_sha256 "$RUNTIME_FILE" "$RUNTIME_SHA256"
fi

mkdir -p "$ROOT/dist"
OUT_APPIMAGE="$ROOT/dist/PolyMusic-${APP_ARCH}.AppImage"
rm -f "$OUT_APPIMAGE"

TOOL_ARGS=(--no-appstream --runtime-file "$RUNTIME_FILE")

echo "==> Running appimagetool ($APP_ARCH)..."
ARCH="$APP_ARCH" APPIMAGE_EXTRACT_AND_RUN=1 "$TOOL_PATH" "${TOOL_ARGS[@]}" "$APPDIR" "$OUT_APPIMAGE"
chmod 0755 "$OUT_APPIMAGE"

APPIMAGE_BYTES="$(wc -c < "$OUT_APPIMAGE" | tr -d '[:space:]')"
echo "APPIMAGE: $OUT_APPIMAGE ($APPIMAGE_BYTES bytes)"
