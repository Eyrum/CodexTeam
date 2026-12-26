#!/bin/bash
# Called by build.sh. Never put a session key in the command line, user defaults or test output.
set -eu
unset CODEXTEAM_RECEIPT_DESTINATION
if [[ $# == 0 ]]; then
    binary="$(cd "$(dirname "$0")" && pwd)/CodexTeamPair"
    printf 'Codex Team · 自动验收\n使用临时数据和测试密钥，不读取现有任务，不会运行模型或发布代码。\n'
    printf '双机请在同一可信局域网内分别选择 1 和 2。请勿分享终端截图或验收码。\n'
    read -r -p '1 主持  /  2 加入  /  3 本机自测  /  4 核对整轮  /  5 检查单份记录  > ' choice
    case "$choice" in
        1) mode=host ;;
        2) mode=join ;;
        3) mode=local ;;
        4) read -r -p '本轮 A、B 两份 JSON 所在文件夹的完整路径（无需引号） > ' folder
           exec "$binary" verify-pair "$folder" ;;
        5) IFS= read -r -p '单份 JSON 文件的完整路径（无需引号） > ' file
           exec "$binary" inspect-pair "$file" ;;
        *) echo '已取消'; exit 2 ;;
    esac
    if IFS= read -r -p '可选：保存本轮 JSON 的本机新目录完整路径（无需引号，回车跳过） > ' destination && [[ -n "$destination" ]]; then
        export CODEXTEAM_RECEIPT_DESTINATION="$destination"
    fi
else
    binary=$1
    mode=$2
    if [[ "$mode" == verify ]]; then exec "$binary" verify-pair "${3:-}"; fi
    if [[ "$mode" == inspect ]]; then exec "$binary" inspect-pair "${3:-}"; fi
fi
umask 077
TEAM_BOX=$(mktemp -d)
export TEAM_BOX
unset TEAM_TEST_TOPIC TEAM_PORT TEAM_TEST_KEY
host_pid=""
records=""
cleanup_pair_test() {
    if [[ -n "$host_pid" ]]; then
        kill "$host_pid" 2>/dev/null || true
        wait "$host_pid" 2>/dev/null || true
    fi
    rm -rf "$TEAM_BOX"
    if [[ -n "$records" ]]; then rmdir "$records" 2>/dev/null || true; fi
}
trap cleanup_pair_test EXIT
base=${TMPDIR:-/tmp}
records=$(mktemp -d "${base%/}/CodexTeam-PairRecords.XXXXXXXX")
export PAIR_RECEIPTS="$records"
printf '本轮脱敏记录临时目录 %s\n如未另存，请及时备份 JSON。缺少任一端记录时仍待验。\n' "$records"
case "$mode" in
    local|bonjour)
        key=$(/usr/bin/openssl rand -base64 32)
        "$binary" host "$mode" "$TEAM_BOX" <<< "$key" &
        host_pid=$!
        "$binary" join "$mode" "$TEAM_BOX" <<< "$key"
        wait "$host_pid"
        host_pid=""
        "$binary" verify-pair "$records" ${CODEXTEAM_RECEIPT_DESTINATION:+--save}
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
        echo "用法：./build.sh --test-pair [local|bonjour|host|join] 或 verify 目录 或 inspect 文件" >&2
        exit 2
        ;;
esac
