#!/usr/bin/env bash
set -euo pipefail

# Reproducible Debian/Ubuntu build & packaging script for Poly Music.
#
# Usage:
#   bash flutter_app/tool/build-linux.sh [--install-deps] [--skip-appimage]

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=../linux_packaging/common.sh
source "$ROOT/linux_packaging/common.sh"

INSTALL_DEPS=0
SKIP_APPIMAGE=0

usage() {
  cat <<'EOF'
Usage: build-linux.sh [options]

Options:
  --install-deps   Install required Debian/Ubuntu build & packaging dependencies via apt-get
  --skip-appimage  Build release bundle and .deb only, skipping AppImage generation
  -h, --help       Show this help message
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --install-deps)
      INSTALL_DEPS=1
      shift
      ;;
    --skip-appimage)
      SKIP_APPIMAGE=1
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "Unknown option: $1" >&2
      usage >&2
      exit 2
      ;;
  esac
done

install_deps() {
  if ! command -v apt-get >/dev/null 2>&1; then
    echo "ERROR: --install-deps requires apt-get (Debian/Ubuntu)." >&2
    exit 1
  fi

  local -a sudo_cmd=()
  if [[ "$(id -u)" -ne 0 ]]; then
    if ! command -v sudo >/dev/null 2>&1; then
      echo "ERROR: root privileges or sudo are required for --install-deps." >&2
      exit 1
    fi
    sudo_cmd=(sudo)
  fi

  local -a pkgs=(
    clang
    cmake
    ninja-build
    pkg-config
    libgtk-3-dev
    liblzma-dev
    libstdc++-12-dev
    libasound2-dev
    libsecret-1-dev
    libayatana-appindicator3-dev
    file
    dpkg-dev
    patchelf
    curl
    xz-utils
    ca-certificates
  )

  echo "==> Installing Debian/Ubuntu build dependencies..."
  "${sudo_cmd[@]}" env DEBIAN_FRONTEND=noninteractive apt-get update
  "${sudo_cmd[@]}" env DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends "${pkgs[@]}"
}

if [[ "$INSTALL_DEPS" -eq 1 ]]; then
  install_deps
fi

# Ensure Cargo and Flutter are in PATH even from non-login shells.
for dir in "$HOME/.cargo/bin" "$HOME/flutter/bin" "$HOME/dev/flutter/bin" "/opt/flutter/bin"; do
  if [[ -d "$dir" && ":$PATH:" != *":$dir:"* ]]; then
    export PATH="$dir:$PATH"
  fi
done

if ! command -v flutter >/dev/null 2>&1; then
  echo "ERROR: 'flutter' not found in PATH." >&2
  exit 1
fi
if ! command -v cargo >/dev/null 2>&1; then
  echo "ERROR: 'cargo' not found in PATH (\$HOME/.cargo/bin)." >&2
  exit 1
fi

cd "$ROOT"

echo "==> Running flutter pub get..."
flutter pub get --offline || flutter pub get

echo "==> Building Flutter Linux release (obfuscated + stripped)..."
mkdir -p "$ROOT/build/symbols/linux"
REMAP_FLAGS="--remap-path-prefix=$ROOT=/src --remap-path-prefix=$HOME=/u"
export RUSTFLAGS="${RUSTFLAGS:+$RUSTFLAGS }$REMAP_FLAGS"
flutter build linux --release --no-pub --obfuscate --split-debug-info=build/symbols/linux

BUNDLE_DIR="$(poly_linux_detect_bundle_dir "$ROOT" || true)"
poly_linux_verify_bundle "$BUNDLE_DIR"
chmod +x "$BUNDLE_DIR/poly_music"

echo "==> Verifying release bundle: $BUNDLE_DIR"
echo "  poly_music: $(wc -c < "$BUNDLE_DIR/poly_music" | tr -d '[:space:]') bytes"
echo "  libpoly_core.so: $(wc -c < "$BUNDLE_DIR/lib/libpoly_core.so" | tr -d '[:space:]') bytes"

echo "==> Packaging .deb..."
bash "$ROOT/tool/pack-linux-deb.sh" "$BUNDLE_DIR"

if [[ "$SKIP_APPIMAGE" -eq 0 ]]; then
  echo "==> Packaging AppImage..."
  bash "$ROOT/tool/pack-linux-appimage.sh" "$BUNDLE_DIR"
fi

echo "==> Artifacts in $ROOT/dist:"
shopt -s nullglob
artifacts=("$ROOT/dist"/*.deb "$ROOT/dist"/*.AppImage)
shopt -u nullglob
if [[ ${#artifacts[@]} -eq 0 ]]; then
  echo "ERROR: No artifacts produced in $ROOT/dist." >&2
  exit 1
fi
for f in "${artifacts[@]}"; do
  sz="$(wc -c < "$f" | tr -d '[:space:]')"
  echo "  $f ($sz bytes)"
done
