#!/bin/bash
set -eu
cd "$(dirname "$0")"
app="Codex Team.app"
if [[ "${1:-}" == "--test-pair-auto" && ( $# == 1 || "${2:-}" == "--help" || "${2:-}" == "-h" ) ]]; then
    exec python3 -I -B Tests/run_pair_auto.py "${@:2}"
fi
if [[ "${1:-}" == "--test-e2e" && $# != 1 ]]; then
    echo "端到端测试不接受额外参数" >&2
    exit 2
fi
temp=$(mktemp -d)
trap 'rm -f "$temp/AppVersion.swift" "$temp/overlay.json" "$temp/blank" "$temp/check"; rm -rf "$temp/History" "$temp/inbox" "$temp/demo" "$temp/sender"; rmdir "$temp"' EXIT
version=0.9.0
suffix=-alpha.40
build=72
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
if [[ "${1:-}" == "--test-e2e" || "${1:-}" == "--test-pair-auto" ]]; then
    flags+=(-module-cache-path "$temp/inbox/modules" -j 4)
    legacy_flags=("${flags[@]}" -target "$(uname -m)-apple-macos14.0")
else
    flags+=(-module-cache-path "${SWIFT_MODULE_CACHE:-$HOME/Library/Caches/CodexTeam/Modules}")
fi
flags+=("$temp/AppVersion.swift" DeviceTrust.swift Reconnect.swift TrustedDiscovery.swift DevSync.swift DevLifecycle.swift DevInbox.swift PrivateExport.swift InboxExport.swift InboxComparison.swift DevPlan.swift GitHubCI.swift GitHubPR.swift ModelQuota.swift IntakeHistory.swift)
compile_app() {
    swiftc "${flags[@]}" -target "$1-apple-macos14.0" Codex.swift ProjectWake.swift Development.swift SharedEvent.swift HistoryStore.swift Peer.swift Bridge.swift TopicInvite.swift PRReviewPanel.swift PRAcceptancePanel.swift DevelopmentPanel.swift PlanPanel.swift Team.swift -o "$2"
}
compile_pair_test() {
    swiftc "${flags[@]}" -target "$1-apple-macos14.0" -D PAIR_ACCEPTANCE Codex.swift ProjectWake.swift Development.swift SharedEvent.swift HistoryStore.swift Peer.swift Bridge.swift TopicInvite.swift Tests/TestKeyStore.swift Tests/PairAcceptance.swift Tests/TeamAcceptance.swift Tests/AcceptanceReceipt.swift Tests/TeamSession.swift Tests/TeamReceipt.swift Tests/PairReceipt.swift -o "$2"
}
compile_loopback_test() {
    swiftc "${flags[@]}" Codex.swift ProjectWake.swift Development.swift SharedEvent.swift HistoryStore.swift Peer.swift Bridge.swift TopicInvite.swift Tests/TestKeyStore.swift -D LOOPBACK_TEST Tests/InviteLoopback.swift Tests/IntakeLoopback.swift Tests/QuotaLoopback.swift Tests/CodeupLoopback.swift Tests/PlanLoopback.swift Tests/SyncLoopback.swift Tests/RestoreLoopback.swift Tests/DecisionLoopback.swift Tests/ReviewRestoreLoopback.swift Tests/StoredReviewLoopback.swift Tests/LifecycleLoopback.swift Tests/GitHubPRLoopback.swift Tests/GitHubCITests.swift Tests/GitHubCIReplay.swift Tests/GitHubCIObservation.swift -o "$1"
}
compile_wake_test() {
    swiftc "${flags[@]}" "${@:2}" Codex.swift ProjectWake.swift Development.swift SharedEvent.swift HistoryStore.swift Peer.swift Bridge.swift TopicInvite.swift Tests/WakeLoopback.swift -o "$1"
}
compile_rule_tests() {
    swiftc "${flags[@]}" Codex.swift ProjectWake.swift Development.swift SharedEvent.swift HistoryStore.swift Peer.swift Bridge.swift TopicInvite.swift Tests/WakeTests.swift Tests/DevelopmentTests.swift Tests/TopicInviteTests.swift Tests/ContextTests.swift Tests/HistoryTests.swift Tests/ReconnectTests.swift Tests/TrustedDiscoveryTests.swift Tests/DevSyncTests.swift Tests/DevLifecycleTests.swift Tests/DevInboxTests.swift Tests/InboxComparisonTests.swift Tests/PRReviewTests.swift Tests/AcceptanceReceipt.swift Tests/TeamSession.swift Tests/TeamReceipt.swift Tests/PairReceipt.swift Tests/TeamReceiptTests.swift Tests/PairReceiptTests.swift Tests/main.swift -o "$1"
}
build_pair_kit() {
    local base=$1 name=$2 kit arch archive unpacked
    kit="$base/$name"
    mkdir -m 755 "$kit"
    for arch in arm64 x86_64; do compile_pair_test "$arch" "$base/$arch"; done
    lipo -create "$base/arm64" "$base/x86_64" -output "$kit/CodexTeamPair"
    chmod 755 "$kit/CodexTeamPair"
    codesign --force --sign - "$kit/CodexTeamPair"
    codesign --verify --strict --all-architectures "$kit/CodexTeamPair"
    install -m 755 Tests/run_pair.sh "$kit/双机验收.command"
    install -m 755 Tests/run_team.sh "$kit/多人验收.command"
    archive="$base/$name.zip"
    unpacked="$base/unpacked"
    python3 -I -B Tests/check_pair_kit.py "$kit" "$archive" "$version$suffix" "$build" "$unpacked"
}
build_app_bundle() {
    local app=$1 mode=$2 base=$3 binary arch
    mkdir -p "$app/Contents/MacOS"
    binary="$app/Contents/MacOS/CodexTeam"
    if [[ "$mode" == native ]]; then
        compile_app "$(uname -m)" "$binary"
    else
        for arch in arm64 x86_64; do compile_app "$arch" "$base/$arch"; done
        lipo -create "$base/arm64" "$base/x86_64" -output "$binary"
    fi
    cat > "$app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>CodexTeam</string>
<key>CFBundleIdentifier</key><string>local.codexteam.mac</string>
<key>CFBundleName</key><string>Codex Team</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleVersion</key><string>$build</string>
<key>CFBundleShortVersionString</key><string>$version</string>
<key>CodexTeamVersion</key><string>$version$suffix</string>
<key>LSMinimumSystemVersion</key><string>14.0</string>
<key>NSBonjourServices</key><array><string>_codexteam._tcp</string></array>
<key>NSLocalNetworkUsageDescription</key><string>在局域网发现和连接已配对的 Mac，交换协作任务和回执。</string>
</dict></plist>
PLIST
    codesign --force --sign - "$app"
    codesign --verify --strict --all-architectures "$app"
}
check_app_archive() {
    ditto -c -k --norsrc --keepParent "$1" "$2"
    python3 -I -B Tests/check_app_kit.py "$2" "$version$suffix" "$build" "$3"
}
if [[ "${1:-}" == "--test-pair-auto" ]]; then
    base="$temp/inbox"
    name="CodexTeam-Pair-$build"
    mkdir -m 700 "$base" "$base/auto"
    build_pair_kit "$base" "$name"
    install -m 755 "$base/unpacked/$name/CodexTeamPair" "$base/auto/CodexTeamPair"
    cp Tests/run_pair_auto.py Tests/pair_auto_join.sh "$base/auto/"
    python3 -I -B "$base/auto/run_pair_auto.py" "${@:2}" &
    controller=$!
    trap 'kill -TERM "$controller" 2>/dev/null || true; wait "$controller" || true; exit 1' HUP INT TERM
    wait "$controller"
    trap - HUP INT TERM
    exit 0
fi
if [[ "${1:-}" == "--test-e2e" ]]; then
    base="$temp/inbox"
    runner="$base/unpacked"
    mkdir -p "$base/tmp" "$base/pair"
    export TMPDIR="$base/tmp"
    echo "E2E · 构建、签名并检查通用应用包"
    build_app_bundle "$base/$app" universal "$base"
    check_app_archive "$base/$app" "$base/app.zip" "$runner"
    echo "E2E · 构建并检查通用双端及多人验收包"
    name="CodexTeam-Pair-$build"
    build_pair_kit "$base/pair" "$name"
    # Scripts look up the MCP executable relative to their own location.
    mkdir "$runner/Tests" "$runner/tmp"
    cp Tests/*.py Tests/TeamReceipt.swift Tests/run_pair.sh Tests/run_team.sh Tests/pair_auto_join.sh "$runner/Tests/"
    cp history_snapshot.py rollback_diff.py verify.py verify_upgrade.py verify_pr.py verify_mr.py "$runner/"
    echo "E2E · 构建规则与本机回环测试"
    flags+=(-target "$(uname -m)-apple-macos14.0")
    compile_rule_tests "$runner/rules"
    chmod 700 "$runner/Tests/wake_fixture.py"
    compile_wake_test "$runner/wake" -D OFFLINE_WAKE
    compile_loopback_test "$runner/loopback"
    python3 -I -B Tests/build_legacy.py "$runner/legacy" "${legacy_flags[@]}"
    python3 -I -B Tests/run_e2e.py "$runner" "$base/pair/unpacked/$name/CodexTeamPair"
    exit 0
fi
if [[ "${1:-}" == "--test-pair" || "${1:-}" == "--test-team" || "${1:-}" == "--pair-kit" || "${1:-}" == "--test-pair-kit" ]]; then
    if [[ "$1" == "--test-pair" || "$1" == "--test-team" ]]; then
        if [[ "$1" == "--test-team" && "${2:-}" == field && $# -gt 3 ]]; then
            echo "现场清单只接受一份多人记录目录" >&2
            exit 2
        fi
        compile_pair_test "$(uname -m)" "$temp/check"
        if [[ "$1" == "--test-team" ]]; then
            bash Tests/run_team.sh "$temp/check" "${2:-local}" "${3:-}"
        else
            bash Tests/run_pair.sh "$temp/check" "${2:-local}" "${3:-}"
        fi
        exit 0
    fi
    if [[ $# -gt 1 ]]; then echo "验收包打包不接受额外参数" >&2; exit 2; fi
    name="CodexTeam-Pair-$build"
    mkdir -m 700 "$temp/inbox"
    build_pair_kit "$temp/inbox" "$name"
    archive="$temp/inbox/$name.zip"
    unpacked="$temp/inbox/unpacked"
    if [[ "$1" == "--test-pair-kit" ]]; then
        # Run the actual Finder entry points and keep all local receipts in this build's temp tree.
        (
            cd "$unpacked/$name"
            export TMPDIR="$temp/inbox"
            check_kit_receipts() {
                local launcher=$1 kind=$2 report run file single
                shift 2
                if [[ $# != 1 || ! -d "$1" ]]; then
                    echo "验收包自测未生成唯一的记录目录" >&2
                    return 1
                fi
                report=$(printf '4\n%s\n' "$1" | "./$launcher")
                if [[ "$report" != *"本机回环记录一致 · ${kind}待验 · 构建 $build · "* ]]; then
                    echo "验收包自测未能离线核对本轮${kind}记录" >&2
                    return 1
                fi
                run=${report##* · 轮次 }
                run=${run%% *}
                for file in "$1"/*.json; do
                    single=$(printf '5\n%s\n' "$file" | "./$launcher")
                    # The interactive launcher prints its safety notice before the result.
                    single=${single##*$'\n'}
                    if [[ "$single" != "单份记录 · 整轮待验 · 构建 $build · 轮次 $run · "*" · 本机回环" ]]; then
                        echo "验收包自测未能检查本轮${kind}单份记录" >&2
                        return 1
                    fi
                done
            }
            printf '3\n%s\n' "$TMPDIR/pair-copy" | ./双机验收.command
            check_kit_receipts 双机验收.command 双机 "$TMPDIR"/CodexTeam-PairRecords.*
            diff -rq "$TMPDIR"/CodexTeam-PairRecords.* "$TMPDIR/pair-copy"
            check_kit_receipts 双机验收.command 双机 "$TMPDIR/pair-copy"
            printf '3\n4\n%s\n' "$TMPDIR/team-copy" | ./多人验收.command
            check_kit_receipts 多人验收.command 多机 "$TMPDIR"/CodexTeam-Records.*
            diff -rq "$TMPDIR"/CodexTeam-Records.* "$TMPDIR/team-copy"
            check_kit_receipts 多人验收.command 多机 "$TMPDIR/team-copy"
            sheet=$(printf '6\n%s\n' "$TMPDIR/team-copy" | ./多人验收.command)
            if [[ "$sheet" != *"本机回环 · 5 份角色记录一致 · 启动会话 1"* || "$sheet" != *"仍需跨机演练"* ]]; then
                echo "现场清单未正确区分本机演练" >&2
                exit 1
            fi
            echo "PASS team field checklist · 本机演练、现场待验"
        )
        echo "PASS pair kit loopback · 双机、多人入口本机演练、另存、单份检查及整轮核对通过 · 物理多机待验"
    fi
    mkdir -p dist
    mv -f "$archive" "dist/$name.zip"
    LC_ALL=C shasum -a 256 "dist/$name.zip"
    exit 0
fi
if [[ $# == 0 || "${1:-}" == "--app-kit" || "${1:-}" == "--test-app-kit" ]]; then
    if [[ $# -gt 1 ]]; then echo "应用打包不接受额外参数" >&2; exit 2; fi
    if [[ $# -gt 0 ]]; then
        # Build from scratch. Never package files from an existing installation.
        mkdir -m 700 "$temp/inbox"
        app="$temp/inbox/$app"
    fi
    if [[ $# == 0 ]]; then
        build_app_bundle "$app" native "$temp"
    else
        build_app_bundle "$app" universal "$temp/inbox"
        name="CodexTeam-App-$build.zip"
        archive="$temp/inbox/$name"
        unpacked="$temp/inbox/unpacked"
        check_app_archive "$app" "$archive" "$unpacked"
        if [[ "$1" == "--test-app-kit" ]]; then
            # Both scripts resolve their executable relative to their own paths.
            mkdir "$unpacked/Tests"
            cp verify.py "$unpacked/"
            cp Tests/check_inbox.py "$unpacked/Tests/"
            python3 -I -B "$unpacked/verify.py"
        fi
        mkdir -p dist
        mv -f "$archive" "dist/$name"
        LC_ALL=C shasum -a 256 "dist/$name"
    fi
    exit 0
fi
if [[ "${1:-}" == "--test-wake-offline" ]]; then
    if [[ $# != 1 ]]; then echo "离线项目唤醒测试不接受额外参数" >&2; exit 2; fi
    runner="$temp/inbox"
    mkdir -m 700 "$runner" "$runner/Tests" "$runner/box" "$runner/home" "$runner/tmp"
    build_app_bundle "$runner/$app" native "$runner"
    install -m 700 Tests/wake_fixture.py "$runner/Tests/wake_fixture.py"
    compile_wake_test "$runner/wake" -target "$(uname -m)-apple-macos14.0" -D OFFLINE_WAKE
    (
        cd "$runner"
        env -i PATH=/usr/bin:/bin LANG=en_US.UTF-8 TMPDIR="$PWD/tmp" HOME="$PWD/home" \
            CODEX_HOME="$PWD/home" TEAM_BOX="$PWD/box" ./wake
    )
    exit 0
fi
flags+=(-target "$(uname -m)-apple-macos14.0")
if [[ "${1:-}" == "--test-wake" ]]; then
    compile_wake_test "$temp/check"
    TEAM_BOX="$temp/inbox" "$temp/check"
    exit 0
fi
if [[ "${1:-}" == "--test" ]]; then
    compile_rule_tests "$temp/check"
    "$temp/check"
fi
if [[ "${1:-}" == "--test" || "${1:-}" == "--test-restore" || "${1:-}" == "--test-decision-replay" || "${1:-}" == "--test-inbox-sync" || "${1:-}" == "--test-member-inbox" || "${1:-}" == "--test-review-restore" || "${1:-}" == "--test-stored-reviews" || "${1:-}" == "--test-plan-blocks" || "${1:-}" == "--test-plan-restore" || "${1:-}" == "--test-discovery" || "${1:-}" == "--test-pr" || "${1:-}" == "--test-ci-recovery" || "${1:-}" == "--observe-pr-ci" ]]; then
    compile_loopback_test "$temp/check"
    TEAM_BOX="$temp/inbox" "$temp/check" "$@"
    exit 0
fi
echo "未知构建参数 $1" >&2
exit 2
