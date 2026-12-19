#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
APP=build/VolumeMixer.app
mkdir -p build "$APP/Contents/MacOS"
SDK=$(xcrun --show-sdk-path)
clang -fobjc-arc -mmacosx-version-min=14.2 -isysroot "$SDK" -c Sources/engine.m -o build/engine.o
swiftc -O -parse-as-library -target arm64-apple-macosx14.2 -sdk "$SDK" \
  -import-objc-header Sources/engine.h \
  Sources/Main.swift build/engine.o \
  -framework SwiftUI -framework AppKit -framework CoreAudio -framework AudioToolbox -framework Foundation \
  -o "$APP/Contents/MacOS/VolumeMixer"
cp Info.plist "$APP/Contents/Info.plist"
mkdir -p "$APP/Contents/Resources"
if [ -f AppIcon.icns ]; then cp AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"; fi
codesign --force --sign - "$APP" >/dev/null 2>&1 || true
echo "built $APP"
