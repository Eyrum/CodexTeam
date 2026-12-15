#!/bin/bash
set -eu
cd "$(dirname "$0")"
app="Codex Team.app"
temp=$(mktemp -d)
trap 'rm -f "$temp/overlay.json" "$temp/blank" "$temp/check"; rmdir "$temp"' EXIT
maps=/Library/Developer/CommandLineTools/usr/include/swift
flags=(-swift-version 6)
if grep -qs "module SwiftBridging" "$maps/module.modulemap" && grep -qs "module SwiftBridging" "$maps/bridging.modulemap"; then
    touch "$temp/blank"
    printf '{"version":0,"roots":[{"name":"%s/bridging.modulemap","type":"file","external-contents":"%s/blank"}]}' "$maps" "$temp" > "$temp/overlay.json"
    flags+=(-vfsoverlay "$temp/overlay.json")
fi
flags+=(-target "$(uname -m)-apple-macos14.0" -module-cache-path "${SWIFT_MODULE_CACHE:-$HOME/Library/Caches/CodexTeam/Modules}")
if [[ "${1:-}" == "--test" ]]; then
    swiftc "${flags[@]}" Codex.swift Development.swift SharedEvent.swift HistoryStore.swift Tests/DevelopmentTests.swift Tests/ContextTests.swift Tests/HistoryTests.swift Tests/main.swift -o "$temp/check"
    "$temp/check"
    exit 0
fi
mkdir -p "$app/Contents/MacOS"
swiftc "${flags[@]}" Codex.swift Development.swift SharedEvent.swift HistoryStore.swift Peer.swift Bridge.swift DevelopmentPanel.swift Team.swift -o "$app/Contents/MacOS/CodexTeam"
cat > "$app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>CodexTeam</string>
<key>CFBundleIdentifier</key><string>local.codexteam.mac</string>
<key>CFBundleName</key><string>Codex Team</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleVersion</key><string>5</string>
<key>CFBundleShortVersionString</key><string>0.3.0</string>
<key>LSMinimumSystemVersion</key><string>14.0</string>
<key>NSLocalNetworkUsageDescription</key><string>在局域网中连接配对的另一台 Mac，交换协作任务和回执。</string>
</dict></plist>
PLIST
codesign --force --sign - "$app"
codesign --verify --strict "$app"
