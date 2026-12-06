#!/bin/zsh
# Build "Thermo Log.app" (Apple silicon + Intel, macOS 14+) and install it to ~/Applications.
# Needs the Xcode Command Line Tools: xcode-select --install
#   ./app/build.sh               build and install to ~/Applications
#   ./app/build.sh --no-install  only build app/build/Thermo Log.app
#   ARCHS=arm64 ./app/build.sh   build for one architecture only
set -euo pipefail
VERSION=1.0.0
ARCHS=(${=ARCHS:-arm64 x86_64})
cd "$(dirname "$0")"
APP="build/Thermo Log.app"
rm -rf build && mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
for arch in $ARCHS; do
  swiftc -O -swift-version 5 -target $arch-apple-macos14 main.swift -o build/ThermoLog-$arch
done
lipo -create build/ThermoLog-*(N) -output "$APP/Contents/MacOS/ThermoLog"
rm build/ThermoLog-*(N)
cp dashboard_template.html AppIcon.icns "$APP/Contents/Resources/"
cat > "$APP/Contents/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
 <key>CFBundleName</key><string>Thermo Log</string>
 <key>CFBundleDisplayName</key><string>Thermo Log</string>
 <key>CFBundleIdentifier</key><string>io.github.timu.thermolog</string>
 <key>CFBundleExecutable</key><string>ThermoLog</string>
 <key>CFBundleIconFile</key><string>AppIcon</string>
 <key>CFBundlePackageType</key><string>APPL</string>
 <key>CFBundleShortVersionString</key><string>VERSION</string>
 <key>CFBundleVersion</key><string>1</string>
 <key>LSMinimumSystemVersion</key><string>14.0</string>
 <key>LSUIElement</key><true/>
 <key>NSBluetoothAlwaysUsageDescription</key>
 <string>Thermo Log connects to your Xiaomi thermometer to read its temperature and humidity.</string>
</dict></plist>
EOF
sed -i '' "s/>VERSION</>$VERSION</" "$APP/Contents/Info.plist"
codesign --force --sign - "$APP"
[[ "${1:-}" == "--no-install" ]] && { echo "built app/$APP"; exit 0 }
mkdir -p ~/Applications
rm -rf ~/Applications/"Thermo Log.app"
cp -R "$APP" ~/Applications/
echo "installed ~/Applications/Thermo Log.app"
