#!/bin/sh
# Builds a universal (arm64 + x86_64) vfb. Needs the Xcode command line tools.
set -eu
cd "$(dirname "$0")"
out=${1:-vfb}
clang -fobjc-arc -O2 -Wall -Wextra -Wno-unused-parameter \
  -arch arm64 -arch x86_64 -mmacosx-version-min=12.0 \
  -framework Foundation -framework CoreGraphics \
  vfb.m -o "$out"
codesign -s - -f "$out"
