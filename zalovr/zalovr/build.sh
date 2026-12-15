#!/usr/bin/env bash
# Build ZaloVR.dylib (arm64, iOS) — a standalone recorder dylib that is
# injected into a sideloaded Zalo IPA (alongside ZolaRK). No Theos needed.
set -euo pipefail

SDK="$(xcrun --sdk iphoneos --show-sdk-path)"
echo "Using iOS SDK: $SDK"

clang -dynamiclib \
  -arch arm64 \
  -target arm64-apple-ios14.0 \
  -isysroot "$SDK" \
  -fobjc-arc \
  -Wall \
  Tweak.m \
  -framework UIKit \
  -framework AVFoundation \
  -framework AVFAudio \
  -framework QuartzCore \
  -framework CoreMedia \
  -framework CoreVideo \
  -framework CoreGraphics \
  -o ZaloVR.dylib

# Strip for size (keeps it small inside the IPA).
strip -x ZaloVR.dylib

echo "Built ZaloVR.dylib"
file ZaloVR.dylib 2>/dev/null || true
