#!/usr/bin/env bash
# Builds a self-contained macOS .app bundle, .dmg installer, and portable .zip for Mnemo.
# Defaults to Intel Mac (osx-x64). Must be run on macOS (uses sips, iconutil, codesign, hdiutil).
#
# Usage:
#   ./scripts/build-macos-intel-dmg.sh [options]
#
# Options:
#   --rid <osx-x64|osx-arm64>   Target .NET runtime identifier (default: osx-x64)
#   --version <semver>          Override app version (default: read from Directory.Build.props)
#   --output-dir <path>         Output directory for .dmg/.zip (default: build/macos)
#   --sign-identity <name>      Developer ID Application identity (default: "-" ad-hoc)
#   --entitlements <path>       Custom entitlements plist path
#   --oauth-file <path>         Optional Google OAuth client JSON for Drive sync
#   --skip-web-build            Reuse existing mnemo-web/dist
#   --skip-typst                Do not run scripts/restore-typst.sh
#   --help                      Show this help message
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

RID="osx-x64"
VERSION=""
OUTPUT_DIR="$REPO_ROOT/build/macos"
SIGN_IDENTITY="-"
ENTITLEMENTS=""
OAUTH_FILE=""
SKIP_WEB_BUILD=0
SKIP_TYPST=0
BUNDLE_ID="Mnemo.Desktop.V2"
APP_NAME="Mnemo"
MAIN_EXE="Mnemo.Host"
MIN_MACOS="12.0"

while [ $# -gt 0 ]; do
  case "$1" in
    --rid)           RID="$2"; shift 2 ;;
    --version)       VERSION="$2"; shift 2 ;;
    --output-dir)    OUTPUT_DIR="$2"; shift 2 ;;
    --sign-identity) SIGN_IDENTITY="$2"; shift 2 ;;
    --entitlements)  ENTITLEMENTS="$2"; shift 2 ;;
    --oauth-file)    OAUTH_FILE="$2"; shift 2 ;;
    --skip-web-build) SKIP_WEB_BUILD=1; shift ;;
    --skip-typst)    SKIP_TYPST=1; shift ;;
    --help|-h)
      sed -n '2,18p' "$0" | sed 's/^# \{0,1\}//'
      exit 0
      ;;
    *)
      echo "Unknown argument: $1" >&2
      exit 2
      ;;
  esac
done

if [ "$(uname -s)" != "Darwin" ]; then
  echo "Error: This script must run on macOS (requires sips, iconutil, codesign, and hdiutil)." >&2
  echo "Tip: Run the 'Build Intel Mac DMG' GitHub Actions workflow (.github/workflows/build-osx-x64-dmg.yml)." >&2
  exit 1
fi

case "$RID" in
  osx-x64|osx-arm64) ;;
  *)
    echo "Error: Unsupported macOS RID '$RID'. Expected 'osx-x64' or 'osx-arm64'." >&2
    exit 2
    ;;
esac

for cmd in dotnet sips iconutil codesign hdiutil ditto zip unzip file shasum; do
  command -v "$cmd" >/dev/null 2>&1 || { echo "Error: Required command '$cmd' not found." >&2; exit 1; }
done

# Read default version from Directory.Build.props if not overridden.
if [ -z "$VERSION" ]; then
  VERSION="$(sed -n 's:.*<Version>\([^<]*\)</Version>.*:\1:p' "$REPO_ROOT/Directory.Build.props" | head -n1)"
  [ -n "$VERSION" ] || { echo "Error: Could not read <Version> from Directory.Build.props." >&2; exit 1; }
fi
VERSION_PREFIX="${VERSION%%-*}"
VERSION_PREFIX="${VERSION_PREFIX%%+*}"

echo "Building $APP_NAME $VERSION ($RID)..."

WORK_DIR="$(mktemp -d)"
trap 'rm -rf "$WORK_DIR"' EXIT

PUBLISH_DIR="$WORK_DIR/publish"
APP_BUNDLE="$WORK_DIR/$APP_NAME.app"
DMG_STAGE="$WORK_DIR/dmg-stage"
ICONSET_DIR="$WORK_DIR/$APP_NAME.iconset"
ICNS_PATH="$WORK_DIR/$APP_NAME.icns"

mkdir -p "$OUTPUT_DIR"

# 1. Build web frontend
if [ "$SKIP_WEB_BUILD" -eq 0 ]; then
  command -v npm >/dev/null 2>&1 || { echo "Error: npm is required to build mnemo-web." >&2; exit 1; }
  echo "==> Building web UI (mnemo-web)..."
  (
    cd "$REPO_ROOT/mnemo-web"
    npm ci
    npm run build
  )
fi

if [ ! -f "$REPO_ROOT/mnemo-web/dist/index.html" ]; then
  echo "Error: mnemo-web/dist/index.html is missing. Build the web UI first or remove --skip-web-build." >&2
  exit 1
fi

# 2. Restore Typst binary for target RID
if [ "$SKIP_TYPST" -eq 0 ]; then
  echo "==> Restoring Typst binary for $RID..."
  "$SCRIPT_DIR/restore-typst.sh" --rid "$RID"
fi

# 3. Publish self-contained .NET host
echo "==> Publishing $MAIN_EXE for $RID..."
publish_args=(
  "$REPO_ROOT/Mnemo.Host/Mnemo.Host.csproj"
  -c Release
  -r "$RID"
  --self-contained true
  "-p:Version=$VERSION"
  "-p:VersionPrefix=$VERSION_PREFIX"
  -o "$PUBLISH_DIR"
)

if [ -n "$OAUTH_FILE" ]; then
  [ -f "$OAUTH_FILE" ] || { echo "Error: OAuth file not found: $OAUTH_FILE" >&2; exit 1; }
  publish_args+=("-p:MnemoGoogleOAuthFile=$OAUTH_FILE")
fi

# Cross-arch ReadyToRun (e.g. building osx-x64 on an arm64 Mac) can fail if the matching
# crossgen2 pack is not installed; detect host arch and disable R2R only when cross-compiling.
HOST_ARCH="$(uname -m)"
if { [ "$RID" = "osx-x64" ] && [ "$HOST_ARCH" != "x86_64" ]; } || \
   { [ "$RID" = "osx-arm64" ] && [ "$HOST_ARCH" != "arm64" ]; }; then
  echo "    (Cross-architecture build on $HOST_ARCH -> $RID; disabling PublishReadyToRun)"
  publish_args+=("-p:PublishReadyToRun=false")
fi

dotnet publish "${publish_args[@]}"

if [ ! -f "$PUBLISH_DIR/wwwroot/index.html" ]; then
  echo "Error: $PUBLISH_DIR/wwwroot/index.html is missing after publish." >&2
  exit 1
fi

# 4. Zip typst-packages so codesign does not reject dotted folders (e.g. mitex/0.2.7) as bundles.
if [ -d "$PUBLISH_DIR/TypstRuntime/typst-packages" ]; then
  echo "==> Packing Typst packages into typst-packages.zip..."
  (
    cd "$PUBLISH_DIR/TypstRuntime"
    (cd typst-packages && zip -qrX ../typst-packages.zip .)
    rm -rf typst-packages
    zip_entries="$(unzip -Z1 typst-packages.zip)"
    printf '%s\n' "$zip_entries" | grep -Eq '^preview/mitex/[^/]+/typst\.toml$'
  )
fi

# 5. Build macOS .icns icon from 1024px branding PNG
echo "==> Generating $APP_NAME.icns..."
SRC_ICON="$REPO_ROOT/Mnemo.Host/Branding/Default/mnemo-1024.png"
mkdir -p "$ICONSET_DIR"
for entry in icon_16x16=16 icon_16x16@2x=32 icon_32x32=32 icon_32x32@2x=64 \
             icon_128x128=128 icon_128x128@2x=256 icon_256x256=256 \
             icon_256x256@2x=512 icon_512x512=512 icon_512x512@2x=1024; do
  sips -z "${entry#*=}" "${entry#*=}" "$SRC_ICON" --out "$ICONSET_DIR/${entry%=*}.png" >/dev/null
done
iconutil -c icns "$ICONSET_DIR" -o "$ICNS_PATH"

# 6. Assemble .app bundle
echo "==> Assembling $APP_NAME.app..."
mkdir -p "$APP_BUNDLE/Contents/MacOS" "$APP_BUNDLE/Contents/Resources"
cp -R "$PUBLISH_DIR/." "$APP_BUNDLE/Contents/MacOS/"
cp "$ICNS_PATH" "$APP_BUNDLE/Contents/Resources/$APP_NAME.icns"

chmod +x "$APP_BUNDLE/Contents/MacOS/$MAIN_EXE"
if [ -f "$APP_BUNDLE/Contents/MacOS/TypstRuntime/binaries/$RID/typst" ]; then
  chmod +x "$APP_BUNDLE/Contents/MacOS/TypstRuntime/binaries/$RID/typst"
fi

echo "==> Verifying bundled architectures for $RID..."
for bin in \
  "$APP_BUNDLE/Contents/MacOS/$MAIN_EXE" \
  "$APP_BUNDLE/Contents/MacOS/libe_sqlite3.dylib" \
  "$APP_BUNDLE/Contents/MacOS/PhotinoX.Native.dylib" \
  "$APP_BUNDLE/Contents/MacOS/TypstRuntime/binaries/$RID/typst"; do
  if [ -f "$bin" ]; then
    file "$bin"
  fi
done

cat > "$APP_BUNDLE/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key>
  <string>$APP_NAME</string>
  <key>CFBundleDisplayName</key>
  <string>$APP_NAME</string>
  <key>CFBundleIdentifier</key>
  <string>$BUNDLE_ID</string>
  <key>CFBundleVersion</key>
  <string>$VERSION_PREFIX</string>
  <key>CFBundleShortVersionString</key>
  <string>$VERSION</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>CFBundleExecutable</key>
  <string>$MAIN_EXE</string>
  <key>CFBundleIconFile</key>
  <string>$APP_NAME</string>
  <key>LSMinimumSystemVersion</key>
  <string>$MIN_MACOS</string>
  <key>LSApplicationCategoryType</key>
  <string>public.app-category.productivity</string>
  <key>NSHighResolutionCapable</key>
  <true/>
  <key>NSPrincipalClass</key>
  <string>NSApplication</string>
</dict>
</plist>
EOF

# 7. Sign native binaries and bundle with .NET hardened-runtime entitlements
if [ -z "$ENTITLEMENTS" ]; then
  ENTITLEMENTS="$WORK_DIR/entitlements.plist"
  cat > "$ENTITLEMENTS" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>com.apple.security.cs.allow-jit</key>
  <true/>
  <key>com.apple.security.cs.allow-unsigned-executable-memory</key>
  <true/>
  <key>com.apple.security.cs.disable-library-validation</key>
  <true/>
</dict>
</plist>
EOF
fi

codesign_args=(--force --options runtime --sign "$SIGN_IDENTITY")
if [ "$SIGN_IDENTITY" != "-" ]; then
  codesign_args+=(--timestamp)
fi

asset_codesign_args=(--force --sign "$SIGN_IDENTITY")
if [ "$SIGN_IDENTITY" != "-" ]; then
  asset_codesign_args+=(--timestamp)
fi

echo "==> Signing Mach-O binaries and bundle files inside $APP_NAME.app/Contents/MacOS (identity: $SIGN_IDENTITY)..."
find "$APP_BUNDLE/Contents/MacOS" -type f \
  ! -path "$APP_BUNDLE/Contents/MacOS/$MAIN_EXE" \
  -print0 | while IFS= read -r -d '' f; do
  if file -b "$f" | grep -q 'Mach-O'; then
    codesign "${codesign_args[@]}" "$f"
  else
    codesign "${asset_codesign_args[@]}" "$f"
  fi
done

echo "==> Signing $APP_NAME.app..."
codesign "${codesign_args[@]}" --entitlements "$ENTITLEMENTS" "$APP_BUNDLE"
codesign --verify --deep --strict --verbose=2 "$APP_BUNDLE"

# 8. Create compressed .dmg with /Applications symlink
DMG_PATH="$OUTPUT_DIR/$APP_NAME-$VERSION-$RID.dmg"
echo "==> Creating DMG: $DMG_PATH"
mkdir -p "$DMG_STAGE"
ditto "$APP_BUNDLE" "$DMG_STAGE/$APP_NAME.app"
ln -s /Applications "$DMG_STAGE/Applications"
rm -f "$DMG_PATH"
hdiutil create \
  -volname "$APP_NAME" \
  -srcfolder "$DMG_STAGE" \
  -ov \
  -format UDZO \
  "$DMG_PATH"

# 9. Also create a portable zip (ditto preserves executable bits and symlinks)
PORTABLE_ZIP="$OUTPUT_DIR/$APP_NAME-Portable-$RID.zip"
echo "==> Creating portable zip: $PORTABLE_ZIP"
rm -f "$PORTABLE_ZIP"
ditto -c -k --sequesterRsrc --keepParent "$APP_BUNDLE" "$PORTABLE_ZIP"

# 10. Write SHA-256 checksums
(
  cd "$OUTPUT_DIR"
  shasum -a 256 "$(basename "$DMG_PATH")" "$(basename "$PORTABLE_ZIP")" > SHA256SUMS.txt
)

echo ""
echo "Done! Artifacts written to $OUTPUT_DIR:"
ls -lh "$DMG_PATH" "$PORTABLE_ZIP" "$OUTPUT_DIR/SHA256SUMS.txt"
cat "$OUTPUT_DIR/SHA256SUMS.txt"
