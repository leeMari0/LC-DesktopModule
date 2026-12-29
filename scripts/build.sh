#!/bin/bash
# Build LCDesktopModule.dylib (arm64) for LiveContainer Sign.
# Requires macOS + Xcode (iPhoneOS SDK). Run locally on a Mac or in CI.
# Pattern follows existing LC host modules (single clang -dynamiclib call,
# no Xcode project): reserve ad-hoc signature space so LC's re-signing does
# not fail (OSStatus -67048), link Security (LC injection signing needs it,
# -67045 otherwise), do not preset LC_RPATH (LC adds it; duplicates break
# dlopen).
set -euo pipefail
cd "$(dirname "$0")/.."

SDK="$(xcrun --sdk iphoneos --show-sdk-path)"
mkdir -p dist

xcrun clang \
  -arch arm64 \
  -isysroot "$SDK" \
  -miphoneos-version-min=16.0 \
  -dynamiclib \
  -fobjc-arc -fblocks \
  -O2 -Wall -Wextra \
  -framework Foundation \
  -framework UIKit \
  -framework QuartzCore \
  -framework CoreGraphics \
  -framework SafariServices \
  -Wl,-needed_framework,Security \
  -Wl,-adhoc_codesign \
  -install_name @rpath/LCDesktopModule.dylib \
  -o dist/LCDesktopModule.dylib \
  Sources/LCDesktopModule.m

# Ad-hoc sign so the Mach-O is well-formed; LiveContainer re-signs on import
# with the user's certificate （模块页 Sign). Ad-hoc alone will NOT load.
codesign --force --sign - --identifier com.muse.lcdesktop \
  --timestamp=none dist/LCDesktopModule.dylib

file dist/LCDesktopModule.dylib
lipo -info dist/LCDesktopModule.dylib
shasum -a 256 dist/LCDesktopModule.dylib | tee dist/LCDesktopModule.dylib.sha256
echo "OK: dist/LCDesktopModule.dylib"
