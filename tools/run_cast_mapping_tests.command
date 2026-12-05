#!/usr/bin/env bash
# Table-driven tests for cast profile mapping, scrcpy flag budget and the drag overlay/ACK rules.
#
# This is a plain `swiftc` compile of the pure logic files — it needs only the Xcode/CLT Swift
# toolchain, no Xcode project, no Gradle, no phone and no network.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
cd "$REPO_ROOT"

if ! command -v swiftc >/dev/null 2>&1; then
  echo "[cast-tests] swiftc not found (install Xcode Command Line Tools)." >&2
  exit 2
fi

BUILD_DIR="$(mktemp -d /tmp/ab_cast_tests.XXXXXX)"
trap 'rm -rf "$BUILD_DIR"' EXIT

echo "[cast-tests] compiling pure logic (CastProfileTable, ScrcpyCommandLine, DragTargetPolicy)"
swiftc -O -swift-version 6 \
  -o "$BUILD_DIR/cast_mapping_tests" \
  macos/AndroidBridgeMac/Features/CastProfileTable.swift \
  macos/AndroidBridgeMac/Shared/ScrcpyCommandLine.swift \
  macos/AndroidBridgeMac/Shared/DragTargetPolicy.swift \
  macos/Tests/CastMappingTests/main.swift

echo "[cast-tests] running"
"$BUILD_DIR/cast_mapping_tests"
