#!/bin/bash
set -eu
cd "$(dirname "$0")"
app="Codex Team.app"
temp=$(mktemp -d)
trap 'rm -f "$temp/AppVersion.swift" "$temp/overlay.json" "$temp/blank" "$temp/check"; rm -rf "$temp/History" "$temp/inbox" "$temp/demo" "$temp/sender"; rmdir "$temp"' EXIT
version=0.5.0
suffix=-alpha.6
build=14
cat > "$temp/AppVersion.swift" <<SWIFT
enum AppVersion {
    static let version = "$version$suffix"
    static let build = "$build"
}
SWIFT
maps=/Library/Developer/CommandLineTools/usr/include/swift
flags=(-swift-version 6)
if swiftc --version | grep -q "Swift version 5\."; then flags=(-swift-version 5); fi
if grep -qs "module SwiftBridging" "$maps/module.modulemap" && grep -qs "module SwiftBridging" "$maps/bridging.modulemap"; then
    touch "$temp/blank"
    printf '{"version":0,"roots":[{"name":"%s/bridging.modulemap","type":"file","external-contents":"%s/blank"}]}' "$maps" "$temp" > "$temp/overlay.json"
    flags+=(-vfsoverlay "$temp/overlay.json")
fi
flags+=(-target "$(uname -m)-apple-macos14.0" -module-cache-path "${SWIFT_MODULE_CACHE:-$HOME/Library/Caches/CodexTeam/Modules}")
flags+=("$temp/AppVersion.swift" DeviceTrust.swift Reconnect.swift TrustedDiscovery.swift DevSync.swift DevLifecycle.swift)
if [[ "${1:-}" == "--test-wake" ]]; then
    swiftc "${flags[@]}" Codex.swift ProjectWake.swift Development.swift SharedEvent.swift HistoryStore.swift Peer.swift Bridge.swift TopicInvite.swift Tests/WakeLoopback.swift -o "$temp/check"
    TEAM_BOX="$temp/inbox" "$temp/check"
    exit 0
fi
if [[ "${1:-}" == "--test" ]]; then
    swiftc "${flags[@]}" Codex.swift ProjectWake.swift Development.swift SharedEvent.swift HistoryStore.swift Peer.swift Bridge.swift TopicInvite.swift Tests/WakeTests.swift Tests/DevelopmentTests.swift Tests/TopicInviteTests.swift Tests/ContextTests.swift Tests/HistoryTests.swift Tests/ReconnectTests.swift Tests/TrustedDiscoveryTests.swift Tests/DevSyncTests.swift Tests/DevLifecycleTests.swift Tests/main.swift -o "$temp/check"
    "$temp/check"
fi
if [[ "${1:-}" == "--test" || "${1:-}" == "--test-discovery" ]]; then
    swiftc "${flags[@]}" Codex.swift ProjectWake.swift Development.swift SharedEvent.swift HistoryStore.swift Peer.swift Bridge.swift TopicInvite.swift Tests/InviteLoopback.swift Tests/SyncLoopback.swift Tests/LifecycleLoopback.swift -o "$temp/check"
    TEAM_BOX="$temp/inbox" "$temp/check" "$1"
    exit 0
fi
mkdir -p "$app/Contents/MacOS"
swiftc "${flags[@]}" Codex.swift ProjectWake.swift Development.swift SharedEvent.swift HistoryStore.swift Peer.swift Bridge.swift TopicInvite.swift DevelopmentPanel.swift Team.swift -o "$app/Contents/MacOS/CodexTeam"
cat > "$app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>CodexTeam</string>
<key>CFBundleIdentifier</key><string>local.codexteam.mac</string>
<key>CFBundleName</key><string>Codex Team</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleVersion</key><string>$build</string>
<key>CFBundleShortVersionString</key><string>$version</string>
<key>LSMinimumSystemVersion</key><string>14.0</string>
<key>NSBonjourServices</key><array><string>_codexteam._tcp</string></array>
<key>NSLocalNetworkUsageDescription</key><string>在局域网发现和连接已配对的 Mac，交换协作任务和回执。</string>
</dict></plist>
PLIST
codesign --force --sign - "$app"
codesign --verify --strict "$app"
