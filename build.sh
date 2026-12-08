#!/bin/zsh
# Builds Portal Host from source and installs it to /Applications.
# Signs with your "Apple Development" certificate if you have one (so macOS
# remembers the Screen Recording and Accessibility permissions across builds),
# otherwise with a local signature.
set -e
cd "$(dirname "$0")"
APP="dist/Portal Host.app"
if [[ -n "$PORTAL_UNIVERSAL" ]]; then
  # Runs on both Apple-chip and Intel Macs.
  swift build -c release --product PortalHost --arch arm64 --arch x86_64
  BIN="$(swift build -c release --product PortalHost --arch arm64 --arch x86_64 --show-bin-path)/PortalHost"
else
  swift build -c release --product PortalHost
  BIN=.build/release/PortalHost
fi
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/Portal Host"
ICONSET="$(mktemp -d)/AppIcon.iconset"
mkdir -p "$ICONSET"
for s in 16 32 128 256 512; do
  sips -z $s $s Assets/AppIcon-mac.png --out "$ICONSET/icon_${s}x${s}.png" >/dev/null
  sips -z $((s*2)) $((s*2)) Assets/AppIcon-mac.png --out "$ICONSET/icon_${s}x${s}@2x.png" >/dev/null
done
iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns"
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>Portal Host</string>
  <key>CFBundleDisplayName</key><string>Portal Host</string>
  <key>CFBundleIdentifier</key><string>app.portal.host</string>
  <key>CFBundleExecutable</key><string>Portal Host</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>15.0</string>
  <key>LSUIElement</key><true/>
  <key>NSLocalNetworkUsageDescription</key><string>Portal Host accepts a secure connection from your paired iPhone.</string>
  <key>NSBonjourServices</key><array><string>_portal._tcp</string></array>
</dict></plist>
PLIST
IDENTITY="${PORTAL_SIGNING_IDENTITY:-Apple Development}"
security find-identity -v -p codesigning | grep -q "$IDENTITY" || IDENTITY="-"
xattr -cr "$APP"
EXTRA=()
[[ "$IDENTITY" == Developer\ ID* ]] && EXTRA=(--timestamp)
codesign --force --options runtime $EXTRA --sign "$IDENTITY" "$APP"
if [[ -n "$PORTAL_NO_INSTALL" ]]; then echo "Built $APP"; exit 0; fi
rm -rf "/Applications/Portal Host.app"
cp -R "$APP" /Applications/
echo "Installed /Applications/Portal Host.app"
