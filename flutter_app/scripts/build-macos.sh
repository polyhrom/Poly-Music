#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
root=$PWD
export COCOAPODS_DISABLE_STATS=true
[[ $(uname -sm) == 'Darwin arm64' ]] || { echo "Requires macOS on Apple Silicon"; exit 1; }
for tool in cargo flutter pod dmgbuild; do command -v "$tool" >/dev/null || { echo "Missing $tool"; exit 1; }; done
cargo build --manifest-path rust/Cargo.toml --release --locked --target-dir "$root/rust/target"
mkdir -p build
work=$(mktemp -d "${TMPDIR:-/tmp}/polymusic.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
# Generate a standalone runner without Android push plugins or a second CargoKit build.
cp -R lib assets shaders pubspec.yaml pubspec.lock "$work/"
cd "$work"
flutter create --platforms=macos --org com.polyhrom --project-name poly_music --no-pub wrapper
cp -R wrapper/macos .
sed -i '' -e '/^  firebase_/d' -e '/^  poly_core:/,+1d' pubspec.yaml
sed -i '' -e "/import 'push.dart';/d" -e '/^  resetPushRegistrationState();/d' -e '/^    initPush();/d' -e '1i\
import "package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart" show ExternalLibrary;
' -e "s|RustLib.init()|RustLib.init(externalLibrary: ExternalLibrary.open('@executable_path/../Frameworks/libpoly_core.dylib'))|" lib/main.dart
sed -i '' 's/MACOSX_DEPLOYMENT_TARGET = 12.0;/MACOSX_DEPLOYMENT_TARGET = 13.0; EXCLUDED_ARCHS = x86_64;/g' macos/Runner.xcodeproj/project.pbxproj
sed -i '' 's/^PRODUCT_NAME = .*/PRODUCT_NAME = PolyMusic/' macos/Runner/Configs/AppInfo.xcconfig
sed -i '' 's/poly_music.app/PolyMusic.app/g' macos/Runner.xcodeproj/xcshareddata/xcschemes/Runner.xcscheme macos/Runner.xcodeproj/project.pbxproj
sed -i '' 's/let windowFrame = self.frame/let windowFrame = NSRect(x: 0, y: 0, width: 1160, height: 760)/;s/self.setFrame(windowFrame, display: true)/self.setFrame(windowFrame, display: true)\
    self.minSize = NSSize(width: 840, height: 560)\
    self.center()/' macos/Runner/MainFlutterWindow.swift
/usr/libexec/PlistBuddy -c "Delete :com.apple.security.app-sandbox" macos/Runner/Release.entitlements
for f in macos/Runner/Assets.xcassets/AppIcon.appiconset/*.png; do n=$(sips -g pixelWidth "$f"|awk '/pixelWidth/{print $2}'); sips -z $n $n assets/icons/poly_app_icon.png --out "$f" >/dev/null; done
flutter pub get
flutter build macos --release --no-pub
app="$work/build/macos/Build/Products/Release/PolyMusic.app"
lib="$app/Contents/Frameworks/libpoly_core.dylib"
cp "$root/rust/target/release/libpoly_core.dylib" "$lib"
install_name_tool -id @rpath/libpoly_core.dylib "$lib"
codesign --force -s - "$lib"
codesign --force --deep -s - "$app"
codesign --verify --deep --strict "$app"
version=$(awk '/^version:/{print $2}' pubspec.yaml)
out="$root/build/PolyMusic-$version-macOS-arm64.dmg"
dmgbuild -s "$root/macos_packaging/settings.py" -D "app=$app" -D "assets=$root/macos_packaging" "Poly Music" "$work/player.dmg"
hdiutil verify "$work/player.dmg"
mv "$work/player.dmg" "$out"
echo "$out"
