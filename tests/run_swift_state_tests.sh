#!/bin/zsh
set -euo pipefail
SOURCE_ROOT="${0:A:h:h}"
TEST_BUILD_DIR="$(mktemp -d /private/tmp/lis-state-tests.XXXXXX)"
trap 'rm -rf "$TEST_BUILD_DIR"' EXIT
ARCH="$(uname -m)"
SWIFTC="${LIS_SWIFTC:-/usr/bin/swiftc}"
source "$SOURCE_ROOT/macos/archive_flags.zsh"
"$SWIFTC" "${archive_flags[@]}" -parse-as-library -swift-version 5 -target "$ARCH-apple-macos13.0" \
  -module-cache-path "$TEST_BUILD_DIR/cache" \
  -lsqlite3 -framework AppKit -framework SwiftUI -framework UniformTypeIdentifiers -framework AVKit -framework AVFoundation \
  "$SOURCE_ROOT/macos/Localization.swift" \
  "$SOURCE_ROOT/macos/Models.swift" \
  "$SOURCE_ROOT/macos/BackendController.swift" "$SOURCE_ROOT/macos/VideoJobs.swift" \
  "$SOURCE_ROOT/macos/NativePromptService.swift" \
  "$SOURCE_ROOT/macos/NativeLibrary.swift" \
  "$SOURCE_ROOT/macos/StudioStore.swift" \
  "$SOURCE_ROOT/macos/VideoWorkspaceView.swift" \
  "$SOURCE_ROOT/macos/ContentView.swift" \
  "$SOURCE_ROOT/tests/StudioStateTests.swift" \
  -o "$TEST_BUILD_DIR/StudioStateTests"
"$TEST_BUILD_DIR/StudioStateTests"
