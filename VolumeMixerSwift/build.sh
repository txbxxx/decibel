#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
APP=build/VolumeMixer.app
mkdir -p build "$APP/Contents/MacOS"
SDK=$(xcrun --show-sdk-path)
clang -fobjc-arc -mmacosx-version-min=14.2 -isysroot "$SDK" -c Sources/engine.m -o build/engine.o
swiftc -O -parse-as-library -target arm64-apple-macosx14.2 -sdk "$SDK" \
  -import-objc-header Sources/engine.h \
  Sources/Main.swift Sources/BTAnimation.swift Sources/BTAnimSettings.swift build/engine.o \
  -framework SwiftUI -framework AppKit -framework CoreAudio -framework AudioToolbox -framework Foundation -framework IOBluetooth \
  -o "$APP/Contents/MacOS/VolumeMixer"
cp Info.plist "$APP/Contents/Info.plist"
mkdir -p "$APP/Contents/Resources"
if [ -f AppIcon.icns ]; then cp AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"; fi
if [ -d Resources/pet ]; then
  mkdir -p "$APP/Contents/Resources/pet"
  cp -R Resources/pet/. "$APP/Contents/Resources/pet/"
fi
# Prefer a stable local signing identity so TCC grants survive rebuilds; fall back to ad-hoc.
if security find-identity -v -p codesigning 2>/dev/null | grep -q "Decibel Local Signing"; then
  codesign --force --sign "Decibel Local Signing" "$APP" >/dev/null 2>&1 || true
else
  codesign --force --sign - "$APP" >/dev/null 2>&1 || true
fi
echo "built $APP"
