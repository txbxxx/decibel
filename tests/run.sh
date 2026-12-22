#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p build
SDK=$(xcrun --show-sdk-path)
clang -fobjc-arc -mmacosx-version-min=14.2 -isysroot "$SDK" \
  tests/engine_tests.m -o build/decibel-tests \
  -framework CoreAudio -framework AudioToolbox -framework AppKit -framework Foundation -framework IOBluetooth
./build/decibel-tests
swiftc -O tests/anim_tests.swift VolumeMixerSwift/Sources/BTAnimation.swift -o build/anim-tests -framework SwiftUI -framework AppKit
./build/anim-tests
