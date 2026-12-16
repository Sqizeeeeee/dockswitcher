#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")"
if [[ $# -gt 1 || ( $# -eq 1 && "$1" != "--dmg" ) ]]; then
    echo "Usage: bash build-app.sh [--dmg]" >&2
    exit 2
fi
swift build -c release --product DockSwitcher
bin_dir="$(swift build -c release --show-bin-path)"
bundle="dist/DockSwitcher.app"
mkdir -p "$bundle/Contents/MacOS"
install -m 755 "$bin_dir/DockSwitcher" "$bundle/Contents/MacOS/DockSwitcher"
cat > "$bundle/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleExecutable</key><string>DockSwitcher</string>
  <key>CFBundleIdentifier</key><string>local.dockswitcher.app</string>
  <key>CFBundleName</key><string>DockSwitcher</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>0.2</string>
  <key>CFBundleVersion</key><string>2</string>
  <key>LSMinimumSystemVersion</key><string>27.0</string>
  <key>LSUIElement</key><true/>
</dict></plist>
PLIST
codesign --force --sign - "$bundle"
codesign --verify --strict "$bundle"
echo "$bundle"
if [[ $# -eq 0 ]]; then exit 0; fi

version=$(plutil -extract CFBundleShortVersionString raw "$bundle/Contents/Info.plist")
arch=$(lipo -archs "$bundle/Contents/MacOS/DockSwitcher")
output="dist/DockSwitcher-$version-beta-${arch// /-}.dmg"

work=$(mktemp -d "$PWD/.build/dmg.XXXXXXXX")
mounted=false
cleanup() {
    if $mounted; then
        diskutil eject "$work/volume" || return 1
    fi
    rm -rf "$work"
}
trap cleanup EXIT

mkdir "$work/source" "$work/volume"
ditto "$bundle" "$work/source/DockSwitcher.app"
ln -s /Applications "$work/source/Applications"
diskutil image create from --volumeName DockSwitcher --format UDZO "$work/source" "$work/image.dmg"
hdiutil verify "$work/image.dmg"

# Check the same copy a Finder installation would produce, outside /Applications.
diskutil image attach --readOnly --mountOptions nobrowse --mountPoint "$work/volume" "$work/image.dmg"
mounted=true
test "$(readlink "$work/volume/Applications")" = /Applications
ditto "$work/volume/DockSwitcher.app" "$work/DockSwitcher.app"
codesign --verify --strict --verbose "$work/DockSwitcher.app"
cmp "$bundle/Contents/MacOS/DockSwitcher" "$work/DockSwitcher.app/Contents/MacOS/DockSwitcher"
diskutil eject "$work/volume"
mounted=false
mv -f "$work/image.dmg" "$output"
printf 'Local build (ad hoc, not notarized)  %s\n' "$output"
