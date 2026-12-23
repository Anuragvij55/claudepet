#!/bin/zsh
# Builds ClaudePet.app, installs it to ~/Applications and (re)starts it.
set -e
cd "$(dirname "$0")"
APP=build/ClaudePet.app
mkdir -p "$APP/Contents/MacOS"
# Some Command Line Tools installs ship a stale duplicate SwiftBridging modulemap that breaks every build;
# hide it with a VFS overlay instead of needing sudo to delete it.
CLT=/Library/Developer/CommandLineTools/usr/include/swift
FIX=()
if [[ -f $CLT/module.modulemap && -f $CLT/bridging.modulemap ]]; then
  : > build/empty.modulemap
  print -r -- "{\"version\":0,\"roots\":[{\"name\":\"$CLT\",\"type\":\"directory\",\"contents\":[{\"name\":\"module.modulemap\",\"type\":\"file\",\"external-contents\":\"$PWD/build/empty.modulemap\"}]}]}" > build/clt-fix.yaml
  FIX=(-vfsoverlay build/clt-fix.yaml)
fi
swiftc -O -parse-as-library -swift-version 5 -target arm64-apple-macos14.0 $FIX ClaudePet.swift -o "$APP/Contents/MacOS/ClaudePet"
"$APP/Contents/MacOS/ClaudePet" --check
cat > "$APP/Contents/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>dev.claudepet.app</string>
  <key>CFBundleName</key><string>ClaudePet</string>
  <key>CFBundleExecutable</key><string>ClaudePet</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSUIElement</key><true/>
</dict></plist>
EOF
# Hardened runtime: no injecting code into the app that answers permission prompts.
codesign --force --options runtime --sign - "$APP"
mkdir -p ~/Applications
pkill -x ClaudePet || true
ditto "$APP" ~/Applications/ClaudePet.app
open ~/Applications/ClaudePet.app
echo "ClaudePet running from ~/Applications/ClaudePet.app"
