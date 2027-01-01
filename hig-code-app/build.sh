#!/bin/sh
# Builds "Hig Code Terminal.app" into hig-code-app/build/.
# Needs Xcode (for swiftc). Run:  sh hig-code-app/build.sh
set -e
cd "$(dirname "$0")"

APP="build/Hig Code Terminal.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

# Built for both kinds of Mac (Apple chip and Intel), from macOS 13 on, so the
# copy people download from the web link can open on theirs too.
for chip in arm64 x86_64; do
  swiftc -O -swift-version 5 -target "$chip-apple-macos13.0" main.swift skydive.swift -o "build/HigCode-$chip" -framework Cocoa -framework WebKit -framework AVFoundation &
  pids="$pids $!"
done
for pid in $pids; do wait "$pid"; done
lipo -create build/HigCode-arm64 build/HigCode-x86_64 -output "$APP/Contents/MacOS/HigCode"
rm -f build/HigCode-arm64 build/HigCode-x86_64
cp term.html "$APP/Contents/Resources/term.html"
# What Skydive tells Claude. HigSkydive below is a number the helper looks at,
# to see if this Hig Code has a Skydive that counts its tokens.
cp skydive.txt "$APP/Contents/Resources/skydive.txt"
# The program that does a job sent by Laptop Agent, and the helper that "Set
# up" puts on a Mac so Laptop Agent can send those jobs.
for file in job.py frame.html server.py install.sh; do
  cp "../laptop-helper/$file" "$APP/Contents/Resources/$file"
done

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

# The version is the time it was built, so a later build is always the newer
# one. The Update button compares it with ../download/version.json.
VERSION="$(date -u +%Y%m%d%H%M%S)"
SHORT="$(date -u +%Y.%-m.%-d)"
cat > "$APP/Contents/Info.plist" <<PLIST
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
  <key>CFBundleShortVersionString</key><string>$SHORT</string>
  <key>CFBundleVersion</key><string>$VERSION</string>
  <key>LSMinimumSystemVersion</key><string>13.0</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSAppTransportSecurity</key><dict><key>NSAllowsLocalNetworking</key><true/></dict>
  <key>NSCameraUsageDescription</key><string>Hig Code Terminal uses the camera when you press Take picture.</string>
  <key>HigSkydive</key><integer>2</integer>
  <key>NSPrincipalClass</key><string>NSApplication</string>
</dict>
</plist>
PLIST

# The same signature every time, so a Mac remembers what Hig Code may do after
# an update. It is not from a paid Apple developer account: a Mac that
# downloads the app asks its owner first.
sh sign.sh "$APP" 2>/dev/null
echo "Built $APP"

# The file the download page (../download/) gives out.
ZIP="../download/Hig-Code-Terminal.zip"
mkdir -p ../download
rm -f "$ZIP"
ditto -c -k --norsrc --noextattr --keepParent "$APP" "$ZIP"
echo "Packed $ZIP"

# What the Update button in an older Hig Code reads. The zip and this file
# belong together: always publish both.
SUM="$(shasum -a 256 "$ZIP" | cut -d' ' -f1)"
printf '{"version": %s, "sha256": "%s"}\n' "$VERSION" "$SUM" > ../download/version.json
echo "Version $VERSION"
