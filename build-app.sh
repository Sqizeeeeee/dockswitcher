#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")"
swift build -c release --product DockSwitcher
bin_dir="$(swift build -c release --show-bin-path)"
bundle=".build/DockSwitcher.app"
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
  <key>CFBundleShortVersionString</key><string>0.1</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>27.0</string>
  <key>LSUIElement</key><true/>
</dict></plist>
PLIST
codesign --force --sign - "$bundle"
codesign --verify --strict "$bundle"
