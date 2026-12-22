#!/bin/bash
# XcodeGen for CI: always the same version, checked before it runs. Goes to build/tools/xcodegen.
set -euo pipefail
cd "$(dirname "$0")/.."
VERSION=2.49.1
SHA256=85a9fc411a8d0c1679093b9cd56f6cc4d6b360758eb8a0819cc730e10730f63b
mkdir -p build/tools
curl -fsSL --retry 3 -o build/tools/xcodegen.zip \
  "https://github.com/yonaskolb/XcodeGen/releases/download/$VERSION/xcodegen.zip"
echo "$SHA256  build/tools/xcodegen.zip" | shasum -a 256 -c -
rm -rf build/tools/xcodegen
unzip -q build/tools/xcodegen.zip -d build/tools
