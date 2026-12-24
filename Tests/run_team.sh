#!/bin/bash
# Launch one process per role. Pass temporary keys over stdin only.
set -eu
if [[ $# == 0 ]]; then
    binary="$(cd "$(dirname "$0")" && pwd)/CodexTeamPair"
    printf 'Codex Team · 多人分工自动验收\n仅使用临时数据。请在可信局域网内运行，勿分享验收码、终端截图或日志。\n'
    read -r -p '1 协调者  /  2 成员加入  /  3 本机自测  > ' choice
    case "$choice" in
        1) mode=host ;;
        2) mode=join ;;
        3) mode=local ;;
        *) echo '已取消'; exit 2 ;;
    esac
    if [[ "$mode" != join ]]; then
        read -r -p '成员人数（不含协调者，2–4，默认 2） > ' count
        count=${count:-2}
    fi
else
    binary=$1
    mode=$2
    count=${3:-2}
fi
TEAM_BOX=$(mktemp -d)
export TEAM_BOX
unset TEAM_TEST_TOPIC TEAM_PORT TEAM_TEST_KEY
pids=()
cleanup_team_test() {
    for pid in "${pids[@]-}"; do
        if [[ -n "$pid" ]]; then
            kill "$pid" 2>/dev/null || true
            wait "$pid" 2>/dev/null || true
        fi
    done
    rm -rf "$TEAM_BOX"
}
trap cleanup_team_test EXIT

if [[ "$mode" == join ]]; then
    read -rs -p '请输入协调者分给本机的完整验收码（输入隐藏）并回车：' code < /dev/tty
    printf '\n'
    if [[ ! "$code" =~ ^([2-4])-([1-4])-([a-zA-Z0-9+/]{43}=)$ ]]; then
        echo '验收码格式错误' >&2
        exit 2
    fi
    "$binary" member lan "$TEAM_BOX" "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}" <<< "${BASH_REMATCH[3]}"
    exit 0
fi
if [[ ! "$count" =~ ^[2-4]$ || ! "$mode" =~ ^(local|bonjour|host)$ ]]; then
    echo '用法：./build.sh --test-team [local|bonjour|host] [2|3|4] 或 ./build.sh --test-team join' >&2
    exit 2
fi
keys=""
for ((i=1; i<=count; i++)); do
    key=$(/usr/bin/openssl rand -base64 32)
    if [[ "$mode" == host ]]; then
        printf '仅通过私密渠道交给成员 %d 的验收码：%d-%d-%s\n' "$i" "$count" "$i" "$key" > /dev/tty
    else
        "$binary" member "$mode" "$TEAM_BOX" "$count" "$i" <<< "$key" &
        pids+=("$!")
    fi
    keys="$keys$key"$'\n'
done
if [[ "$mode" == host ]]; then mode=lan; fi
"$binary" coordinator "$mode" "$TEAM_BOX" "$count" 0 <<< "$keys"
for i in "${!pids[@]}"; do
    wait "${pids[$i]}"
    unset 'pids[i]'
done
