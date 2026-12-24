#!/bin/bash
# Called by build.sh. Never put a session key in the command line, user defaults or test output.
set -eu
if [[ $# == 0 ]]; then
    binary="$(cd "$(dirname "$0")" && pwd)/CodexTeamPair"
    printf 'Codex Team · 自动验收\n使用临时数据和测试密钥，不读取现有任务，不会运行模型或发布代码。\n'
    printf '双机请在同一可信局域网内分别选择 1 和 2。请勿分享终端截图或验收码。\n'
    read -r -p '1 主持  /  2 加入  /  3 本机自测  > ' choice
    case "$choice" in
        1) mode=host ;;
        2) mode=join ;;
        3) mode=local ;;
        *) echo '已取消'; exit 2 ;;
    esac
else
    binary=$1
    mode=$2
fi
TEAM_BOX=$(mktemp -d)
export TEAM_BOX
unset TEAM_TEST_TOPIC TEAM_PORT TEAM_TEST_KEY
host_pid=""
cleanup_pair_test() {
    if [[ -n "$host_pid" ]]; then
        kill "$host_pid" 2>/dev/null || true
        wait "$host_pid" 2>/dev/null || true
    fi
    rm -rf "$TEAM_BOX"
}
trap cleanup_pair_test EXIT
case "$mode" in
    local|bonjour)
        key=$(/usr/bin/openssl rand -base64 32)
        "$binary" host "$mode" "$TEAM_BOX" <<< "$key" &
        host_pid=$!
        "$binary" join "$mode" "$TEAM_BOX" <<< "$key"
        wait "$host_pid"
        host_pid=""
        ;;
    host)
        key=$(/usr/bin/openssl rand -base64 32)
        printf '仅通过私密渠道将本次验收码交给加入端，请勿放入聊天或日志。\n%s\n' "$key" > /dev/tty
        "$binary" host lan "$TEAM_BOX" <<< "$key"
        ;;
    join)
        read -rs -p '请输入主持端本次验收码（输入隐藏）并回车：' key < /dev/tty
        printf '\n'
        "$binary" join lan "$TEAM_BOX" <<< "$key"
        ;;
    *)
        echo "用法：./build.sh --test-pair [local|bonjour|host|join]" >&2
        exit 2
        ;;
esac
