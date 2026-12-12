#!/bin/bash
# Build RadarHook.dylib (arm64, iOS 13+). Jalankan di macOS dengan Xcode command line tools.
set -e
xcrun -sdk iphoneos clang++ -arch arm64 -std=c++17 -fobjc-arc -dynamiclib \
  -miphoneos-version-min=13.0 \
  -framework Foundation -framework Metal -framework UIKit \
  -install_name @rpath/RadarHook.dylib \
  -o RadarHook.dylib RadarHook.mm
codesign -f -s - RadarHook.dylib || true
echo "OK: RadarHook.dylib"
