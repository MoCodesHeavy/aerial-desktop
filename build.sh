#!/bin/bash
# Builds Aerial Desktop into ~/Applications and (optionally) sets it to start at login.
#   ./build.sh            build + install
#   ./build.sh --login    also add a LaunchAgent so it starts at login
set -euo pipefail
cd "$(dirname "$0")"

FW=/System/Library/PrivateFrameworks/Wallpaper.framework/Wallpaper
SHIM=WallpaperShim
APP="$HOME/Applications/Aerial Desktop.app"

# Regenerate the link stub from this Mac's Wallpaper.framework, so the symbols match
# the installed macOS version.
SYMS=$(dyld_info -exports "$FW" | awk '{print $NF}' \
  | grep -E "PresentationModeAssertionC|SettingsManagerC|0A12UserSettingsO" \
  | sed "s/.*/'&'/" | paste -sd, -)
mkdir -p "$SHIM/Wallpaper.framework"
cat > "$SHIM/Wallpaper.framework/Wallpaper.tbd" <<EOF
--- !tapi-tbd
tbd-version: 4
targets: [ arm64e-macos, arm64-macos ]
install-name: '/System/Library/PrivateFrameworks/Wallpaper.framework/Versions/A/Wallpaper'
exports:
  - targets: [ arm64e-macos, arm64-macos ]
    symbols: [ $SYMS ]
...
EOF

mkdir -p "$APP/Contents/MacOS"
# Linked weakly: if a macOS update drops a call the app uses, it still opens and says so.
swiftc -O main.swift -I "$SHIM" -F "$SHIM" -Xlinker -weak_framework -Xlinker Wallpaper -o "$APP/Contents/MacOS/AerialDesktop"
cat > "$APP/Contents/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>AerialDesktop</string>
<key>CFBundleIdentifier</key><string>local.aerialdesktop</string>
<key>CFBundleName</key><string>Aerial Desktop</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>2.0</string>
<key>LSUIElement</key><true/>
</dict></plist>
EOF
codesign --force -s - "$APP"
echo "Installed: $APP"

if [[ "${1:-}" == "--login" ]]; then
  P="$HOME/Library/LaunchAgents/local.aerialdesktop.plist"
  cat > "$P" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>Label</key><string>local.aerialdesktop</string>
<key>ProgramArguments</key><array><string>/usr/bin/open</string><string>-a</string><string>$APP</string></array>
<key>RunAtLoad</key><true/>
</dict></plist>
EOF
  echo "Starts at login: $P"
fi
