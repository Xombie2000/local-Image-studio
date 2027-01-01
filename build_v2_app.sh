#!/bin/zsh
set -euo pipefail

PROJECT_DIR="${0:A:h}"
BUILD_ROOT="$PROJECT_DIR/build"
BUILD_APP="$BUILD_ROOT/Local Image Studio.app"
CONTENTS="$BUILD_APP/Contents"
DESTINATION="$HOME/Applications/Local Image Studio.app"
V1_FALLBACK="$HOME/Applications/Local Image Studio v1.app"
MODE="${1:---build-only}"
SWIFTC="${LIS_SWIFTC:-/usr/bin/swiftc}"

if [[ "$MODE" != "--install" && "$MODE" != "--build-only" && "$MODE" != "--preview" ]]; then
  print -u2 "Usage: $0 [--install|--build-only|--preview]"
  exit 2
fi

if [[ "$MODE" == "--preview" ]]; then
  BUILD_ROOT="$PROJECT_DIR/preview-build"
  BUILD_APP="$BUILD_ROOT/Local Image Studio.app"
  CONTENTS="$BUILD_APP/Contents"
fi
# Build directories only; never touch the installed application in preview mode.
rm -rf "$BUILD_ROOT"
mkdir -p "$CONTENTS/MacOS" "$CONTENTS/Resources"

source "$PROJECT_DIR/macos/archive_flags.zsh"
"$SWIFTC" "${archive_flags[@]}" -parse-as-library -swift-version 5 -target arm64-apple-macos13.0 \
  -lsqlite3 -framework AppKit -framework SwiftUI -framework UniformTypeIdentifiers -framework AVKit -framework AVFoundation \
  "$PROJECT_DIR/macos/Localization.swift" \
  "$PROJECT_DIR/macos/Models.swift" \
  "$PROJECT_DIR/macos/BackendController.swift" "$PROJECT_DIR/macos/VideoJobs.swift" \
  "$PROJECT_DIR/macos/NativePromptService.swift" \
  "$PROJECT_DIR/macos/NativeLibrary.swift" \
  "$PROJECT_DIR/macos/StudioStore.swift" \
  "$PROJECT_DIR/macos/VideoWorkspaceView.swift" \
  "$PROJECT_DIR/macos/ContentView.swift" \
  "$PROJECT_DIR/macos/LocalImageStudioApp.swift" \
  -o "$CONTENTS/MacOS/LocalImageStudio"

cp "$prefix/webp/COPYING" "$CONTENTS/Resources/WebP-LICENSE.txt"
cp "$prefix/libpng/LICENSE" "$CONTENTS/Resources/libpng-LICENSE.txt"
cp "$PROJECT_DIR/macos/Info.plist" "$CONTENTS/Info.plist"
cp "$PROJECT_DIR/mflux_worker.py" "$CONTENTS/Resources/mflux_worker.py"
"$SWIFTC" -swift-version 5 -target arm64-apple-macos13.0 "$PROJECT_DIR/macos/VideoSupervisor.swift" -o "$CONTENTS/MacOS/VideoSupervisor"
/usr/bin/codesign --force --sign - "$CONTENTS/MacOS/VideoSupervisor"
if [[ "$MODE" == "--preview" ]]; then
  /usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier local.ricknichols.LocalImageStudio.LTXPreview" "$CONTENTS/Info.plist"
  /usr/libexec/PlistBuddy -c "Add :LISPreviewLibraryRoot string $PROJECT_DIR/.preview-library" "$CONTENTS/Info.plist"
fi
for LOCALIZATION in "$PROJECT_DIR"/macos/Resources/*.lproj; do
  cp -R "$LOCALIZATION" "$CONTENTS/Resources/"
done

ICONSET="$BUILD_ROOT/AppIcon.iconset"
mkdir -p "$ICONSET"
ICON_RENDER_DIR="$BUILD_ROOT/IconRender"
mkdir -p "$ICON_RENDER_DIR"
if ! /usr/bin/qlmanage -t -s 1024 -o "$ICON_RENDER_DIR" "$PROJECT_DIR/assets/AppIcon.svg" >/dev/null 2>&1; then
  print -u2 "Could not render the Local Image Studio app icon."
  exit 1
fi
ICON_SOURCE="$ICON_RENDER_DIR/AppIcon.svg.png"
if [[ ! -s "$ICON_SOURCE" ]]; then
  print -u2 "The Local Image Studio app icon render is missing."
  exit 1
fi
for SPEC in "16 icon_16x16" "32 icon_16x16@2x" "32 icon_32x32" "64 icon_32x32@2x" "128 icon_128x128" "256 icon_128x128@2x" "256 icon_256x256" "512 icon_256x256@2x" "512 icon_512x512" "1024 icon_512x512@2x"; do
  SIZE="${SPEC%% *}"; NAME="${SPEC#* }"
  /usr/bin/sips -z "$SIZE" "$SIZE" "$ICON_SOURCE" --out "$ICONSET/$NAME.png" >/dev/null
done
/usr/bin/iconutil -c icns "$ICONSET" -o "$CONTENTS/Resources/AppIcon.icns"
if [[ ! -s "$CONTENTS/Resources/AppIcon.icns" ]]; then
  print -u2 "The Local Image Studio ICNS resource is missing."
  exit 1
fi

/usr/bin/codesign --force --sign - "$BUILD_APP" >/dev/null

if [[ "$MODE" == "--build-only" || "$MODE" == "--preview" ]]; then
  print "Built SwiftUI preview: $BUILD_APP"
  exit 0
fi

mkdir -p "$HOME/Applications"

if [[ -d "$DESTINATION" && ! -d "$V1_FALLBACK" ]]; then
  /usr/bin/ditto "$DESTINATION" "$V1_FALLBACK"
  print "Preserved v1 fallback: $V1_FALLBACK"
fi

if [[ -e "$DESTINATION" ]]; then
  mv "$DESTINATION" "$BUILD_ROOT/Previous.app"
fi
mv "$BUILD_APP" "$DESTINATION"
rm -rf "$BUILD_ROOT"

print "Installed SwiftUI v2: $DESTINATION"
