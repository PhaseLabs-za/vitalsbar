#!/bin/zsh
# build.sh — compile VitalsBar and produce build/VitalsBar.app
set -euo pipefail
cd "$(dirname "$0")"

APP=VitalsBar
BUILD=build
mkdir -p "$BUILD/$APP.app/Contents/MacOS"

# sources (single translation unit set — globals live in Theme.swift only)
# -target pins the deployment target: without it the toolchain stamps
# minos = host OS into the Mach-O, which LaunchServices enforces over
# Info.plist's LSMinimumSystemVersion and rejects the app on older hosts
swiftc -O -target arm64-apple-macos12.0 \
  Sources/Theme.swift \
  Sources/VitalsSettings.swift \
  Sources/DiskMonitor.swift \
  Sources/NetMonitor.swift \
  Sources/CreditMonitor.swift \
  Sources/UsageLedger.swift \
  Sources/BatteryMonitor.swift \
  Sources/MemoryMonitor.swift \
  Sources/CostMonitor.swift \
  Sources/CompactBar.swift \
  Sources/main.swift \
  -o "$BUILD/$APP.app/Contents/MacOS/$APP"

# Info.plist (menu-bar app: LSUIElement, no Dock icon)
cat > "$BUILD/$APP.app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>$APP</string>
  <key>CFBundleDisplayName</key><string>$APP</string>
  <key>CFBundleIdentifier</key><string>local.raven.vitalsbar</string>
  <key>CFBundleExecutable</key><string>$APP</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
  <key>CFBundleShortVersionString</key><string>2.0</string>
  <key>CFBundleVersion</key><string>2</string>
  <key>LSUIElement</key><true/>
  <key>LSMinimumSystemVersion</key><string>12.0</string>
  <key>NSHighResolutionCapable</key><true/>
</dict></plist>
PLIST

# ad-hoc codesign so the menu-bar item is trusted
codesign --force --sign - "$BUILD/$APP.app"

# runtime support: sweep script deployed where the binary expects it
mkdir -p "$HOME/Library/Application Support/VitalsBar"
cp support/cleansweep.sh "$HOME/Library/Application Support/VitalsBar/"
chmod +x "$HOME/Library/Application Support/VitalsBar/cleansweep.sh"

# credits config: deploy example once, never clobber user edits/keys
if [ ! -f "$HOME/Library/Application Support/VitalsBar/credits.json" ]; then
  cp support/credits.example.json "$HOME/Library/Application Support/VitalsBar/credits.json"
  chmod 600 "$HOME/Library/Application Support/VitalsBar/credits.json"
fi

# costs config: deploy example once, never clobber user edits/secrets
if [ ! -f "$HOME/Library/Application Support/VitalsBar/costs.json" ]; then
  cp support/costs.example.json "$HOME/Library/Application Support/VitalsBar/costs.json"
  chmod 600 "$HOME/Library/Application Support/VitalsBar/costs.json"
fi

echo "built → $(pwd)/$BUILD/$APP.app"

# ---------------------------------------------------------------- starter --
# companion launcher: immortal menu-bar icon that can revive the main app
# (the main app is LSUIElement — once dead it has no UI to resurrect itself)
STARTER=Starter
mkdir -p "$BUILD/$STARTER.app/Contents/MacOS" "$BUILD/starter-src"
cp Sources/Theme.swift "$BUILD/starter-src/Theme.swift"
cp Sources/VitalsSettings.swift "$BUILD/starter-src/VitalsSettings.swift"
cp Sources/starter.swift "$BUILD/starter-src/main.swift"   # top-level code needs the name
swiftc -O -target arm64-apple-macos12.0 \
  "$BUILD/starter-src/Theme.swift" \
  "$BUILD/starter-src/VitalsSettings.swift" \
  "$BUILD/starter-src/main.swift" \
  -o "$BUILD/$STARTER.app/Contents/MacOS/$STARTER"

cat > "$BUILD/$STARTER.app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>$STARTER</string>
  <key>CFBundleDisplayName</key><string>$STARTER</string>
  <key>CFBundleIdentifier</key><string>local.raven.vitalsbar.starter</string>
  <key>CFBundleExecutable</key><string>$STARTER</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
  <key>CFBundleShortVersionString</key><string>2.0</string>
  <key>CFBundleVersion</key><string>2</string>
  <key>LSUIElement</key><true/>
  <key>LSMinimumSystemVersion</key><string>12.0</string>
  <key>NSHighResolutionCapable</key><true/>
</dict></plist>
PLIST

codesign --force --sign - "$BUILD/$STARTER.app"
ditto "$BUILD/$STARTER.app" "/Applications/$STARTER.app"

# own KeepAlive agent: the starter must outlive crashes — it's the revival UI
PLIST_STarter="$HOME/Library/LaunchAgents/local.raven.vitalsbar.starter.plist"
if [ ! -f "$PLIST_STarter" ]; then
  cat > "$PLIST_STarter" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>local.raven.vitalsbar.starter</string>
  <key>ProgramArguments</key>
  <array><string>/Applications/Starter.app/Contents/MacOS/Starter</string></array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>ProcessType</key><string>Interactive</string>
</dict></plist>
PLIST
  launchctl load "$PLIST_STarter"
  echo "starter agent loaded → $PLIST_STarter"
else
  launchctl kickstart -k "gui/$(id -u)/local.raven.vitalsbar.starter" 2>/dev/null || true
fi

echo "built → $BUILD/$STARTER.app (+ /Applications)"
