#!/usr/bin/env bash
# Shared helper functions for Linux release verification and packaging scripts.

poly_linux_detect_bundle_dir() {
  local root="$1"
  local pref_arch=""
  case "$(uname -m)" in
    x86_64|amd64) pref_arch="x64" ;;
    aarch64|arm64) pref_arch="arm64" ;;
  esac

  if [[ -n "$pref_arch" && -d "$root/build/linux/$pref_arch/release/bundle" ]]; then
    printf '%s\n' "$root/build/linux/$pref_arch/release/bundle"
    return 0
  fi

  local cand
  for cand in "$root"/build/linux/*/release/bundle; do
    if [[ -d "$cand" ]]; then
      printf '%s\n' "$cand"
      return 0
    fi
  done
  return 1
}

poly_linux_require_nonempty() {
  local path
  for path in "$@"; do
    if [[ ! -s "$path" ]]; then
      echo "ERROR: Missing or empty required file: $path" >&2
      return 1
    fi
  done
}

poly_linux_verify_bundle() {
  local bundle_dir="$1"
  if [[ -z "$bundle_dir" || ! -d "$bundle_dir" ]]; then
    echo "ERROR: Linux release bundle directory not found." >&2
    return 1
  fi

  poly_linux_require_nonempty \
    "$bundle_dir/poly_music" \
    "$bundle_dir/lib/libpoly_core.so" \
    "$bundle_dir/data/icudtl.dat" \
    "$bundle_dir/data/flutter_assets/FontManifest.json"
}
