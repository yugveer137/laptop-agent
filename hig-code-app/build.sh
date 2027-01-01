#!/bin/sh
# Builds "Hig Code Terminal.app" into hig-code-app/build/.
# Needs Xcode (for swiftc). Run:  sh hig-code-app/build.sh
set -e
cd "$(dirname "$0")"

APP="build/Hig Code Terminal.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

swiftc -O -swift-version 5 main.swift -o "$APP/Contents/MacOS/HigCode" -framework Cocoa -framework WebKit -framework AVFoundation
cp term.html "$APP/Contents/Resources/term.html"
# The program that does a job sent by Laptop Agent.
cp ../laptop-helper/job.py "$APP/Contents/Resources/job.py"

# The app icon, in the sizes macOS wants, made from the one big picture.
ICONS="build/AppIcon.iconset"
rm -rf "$ICONS"
mkdir -p "$ICONS"
for size in 16 32 128 256 512; do
  sips -z "$size" "$size" icon-1024.png --out "$ICONS/icon_${size}x${size}.png" >/dev/null
  double=$((size * 2))
  sips -z "$double" "$double" icon-1024.png --out "$ICONS/icon_${size}x${size}@2x.png" >/dev/null
done
iconutil -c icns "$ICONS" -o "$APP/Contents/Resources/AppIcon.icns"
rm -rf "$ICONS"

cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>Hig Code Terminal</string>
  <key>CFBundleDisplayName</key><string>Hig Code Terminal</string>
  <key>CFBundleIdentifier</key><string>local.higcode.terminal</string>
  <key>CFBundleExecutable</key><string>HigCode</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>13.0</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSAppTransportSecurity</key><dict><key>NSAllowsLocalNetworking</key><true/></dict>
  <key>NSCameraUsageDescription</key><string>Hig Code Terminal uses the camera when you press Take picture.</string>
  <key>NSPrincipalClass</key><string>NSApplication</string>
</dict>
</plist>
PLIST

# Signed for this Mac only, so macOS will open it.
codesign --force --sign - "$APP" >/dev/null 2>&1
echo "Built $APP"
