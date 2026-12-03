#!/usr/bin/env bash
set -euo pipefail

# Packages the Flutter Linux release bundle into a Debian .deb installer:
#   flutter_app/dist/polymusic_<ver>_<arch>.deb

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
  "$ROOT/pubspec.yaml" \
  "$ROOT/assets/icons/poly_app_icon.png" \
  "$PACKAGING_DIR/icons/hicolor/256x256/apps/com.polyhrom.poly_music.png" \
  "$PACKAGING_DIR/icons/hicolor/scalable/apps/com.polyhrom.poly_music.svg" \
  "$PACKAGING_DIR/com.polyhrom.poly_music.desktop" \
  "$PACKAGING_DIR/deb/DEBIAN/control" \
  "$PACKAGING_DIR/deb/DEBIAN/postinst" \
  "$PACKAGING_DIR/deb/DEBIAN/postrm"

if ! command -v dpkg-deb >/dev/null 2>&1; then
  echo "ERROR: dpkg-deb is required to build .deb packages (install dpkg-dev / dpkg)." >&2
  exit 1
fi

VER_RAW="$(awk '/^version:/ { sub(/^version:[[:space:]]*/, ""); sub(/[[:space:]]*#.*$/, ""); gsub(/["'\''[:space:]\r]/, ""); print; exit }' "$ROOT/pubspec.yaml")"
if [[ -z "$VER_RAW" ]]; then
  echo "ERROR: Could not parse version from $ROOT/pubspec.yaml" >&2
  exit 1
fi
DEB_VER="${VER_RAW/+/-}"

if command -v dpkg >/dev/null 2>&1; then
  ARCH="$(dpkg --print-architecture)"
else
  case "$(uname -m)" in
    x86_64|amd64) ARCH="amd64" ;;
    aarch64|arm64) ARCH="arm64" ;;
    *)
      echo "ERROR: Unsupported architecture: $(uname -m)" >&2
      exit 1
      ;;
  esac
fi

STAGE_DIR="$ROOT/build/linux/pkg-deb/polymusic_${DEB_VER}_${ARCH}"
rm -rf "$STAGE_DIR"
mkdir -p \
  "$STAGE_DIR/DEBIAN" \
  "$STAGE_DIR/opt/polymusic" \
  "$STAGE_DIR/usr/bin" \
  "$STAGE_DIR/usr/share/applications" \
  "$STAGE_DIR/usr/share/icons/hicolor/scalable/apps"

for sz in 16x16 24x24 32x32 48x48 64x64 128x128 256x256 512x512; do
  mkdir -p "$STAGE_DIR/usr/share/icons/hicolor/${sz}/apps"
  cp "$PACKAGING_DIR/icons/hicolor/${sz}/apps/com.polyhrom.poly_music.png" \
    "$STAGE_DIR/usr/share/icons/hicolor/${sz}/apps/com.polyhrom.poly_music.png"
  chmod 0644 "$STAGE_DIR/usr/share/icons/hicolor/${sz}/apps/com.polyhrom.poly_music.png"
done

cp "$PACKAGING_DIR/icons/hicolor/scalable/apps/com.polyhrom.poly_music.svg" \
  "$STAGE_DIR/usr/share/icons/hicolor/scalable/apps/com.polyhrom.poly_music.svg"
chmod 0644 "$STAGE_DIR/usr/share/icons/hicolor/scalable/apps/com.polyhrom.poly_music.svg"

cp -a "$BUNDLE_DIR/." "$STAGE_DIR/opt/polymusic/"
chmod -R a+rX "$STAGE_DIR/opt/polymusic"
chmod 0755 "$STAGE_DIR/opt/polymusic/poly_music"

cat > "$STAGE_DIR/usr/bin/polymusic" <<'EOF'
#!/bin/sh
exec /opt/polymusic/poly_music "$@"
EOF
chmod 0755 "$STAGE_DIR/usr/bin/polymusic"

cp "$PACKAGING_DIR/com.polyhrom.poly_music.desktop" \
  "$STAGE_DIR/usr/share/applications/com.polyhrom.poly_music.desktop"
chmod 0644 "$STAGE_DIR/usr/share/applications/com.polyhrom.poly_music.desktop"

INSTALLED_SIZE="$(du -sk "$STAGE_DIR/opt" "$STAGE_DIR/usr" | awk '{sum += $1} END {print sum}')"

sed \
  -e "s|__VERSION__|${DEB_VER}|g" \
  -e "s|__ARCH__|${ARCH}|g" \
  -e "s|__INSTALLED_SIZE__|${INSTALLED_SIZE}|g" \
  "$PACKAGING_DIR/deb/DEBIAN/control" > "$STAGE_DIR/DEBIAN/control"
chmod 0644 "$STAGE_DIR/DEBIAN/control"

cp "$PACKAGING_DIR/deb/DEBIAN/postinst" "$STAGE_DIR/DEBIAN/postinst"
cp "$PACKAGING_DIR/deb/DEBIAN/postrm" "$STAGE_DIR/DEBIAN/postrm"
chmod 0755 "$STAGE_DIR/DEBIAN/postinst" "$STAGE_DIR/DEBIAN/postrm"

# Normalize directory permissions to 0755 regardless of host umask for dpkg-deb.
find "$STAGE_DIR" -type d -exec chmod 0755 {} +

mkdir -p "$ROOT/dist"
OUT_DEB="$ROOT/dist/polymusic_${DEB_VER}_${ARCH}.deb"
rm -f "$OUT_DEB"
dpkg-deb --root-owner-group --build "$STAGE_DIR" "$OUT_DEB"

DEB_BYTES="$(wc -c < "$OUT_DEB" | tr -d '[:space:]')"
echo "DEB: $OUT_DEB ($DEB_BYTES bytes)"
