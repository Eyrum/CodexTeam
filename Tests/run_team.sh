#!/bin/bash
# Launch one process per role. Pass temporary keys over stdin only.
set -eu
unset CODEXTEAM_RECEIPT_DESTINATION
if [[ $# == 0 ]]; then
    binary="$(cd "$(dirname "$0")" && pwd)/CodexTeamPair"
    printf 'Codex Team · 多人分工自动验收\n仅使用临时数据。请在可信局域网内运行，勿分享验收码、终端截图或日志。\n'
    read -r -p '1 协调者  /  2 成员加入  /  3 本机自测  /  4 核对整轮  /  5 检查单份记录  /  6 现场核对清单  > ' choice
    case "$choice" in
        1) mode=host ;;
        2) mode=join ;;
        3) mode=local ;;
        4) read -r -p '本轮 JSON 所在文件夹的完整路径（无需引号） > ' folder
           exec "$binary" verify-team "$folder" ;;
        5) IFS= read -r -p '单份 JSON 文件的完整路径（无需引号） > ' file
           exec "$binary" inspect-team "$file" ;;
        6) IFS= read -r -p '多人记录目录完整路径（无需引号，回车查看空表） > ' folder
           exec "$binary" field-team ${folder:+"$folder"} ;;
        *) echo '已取消'; exit 2 ;;
    esac
    if [[ "$mode" != join ]]; then
        read -r -p '成员人数（不含协调者，2–4，默认 2） > ' count
        count=${count:-2}
    fi
    if IFS= read -r -p '可选：保存本轮 JSON 的本机新目录完整路径（无需引号，回车跳过） > ' destination && [[ -n "$destination" ]]; then
        export CODEXTEAM_RECEIPT_DESTINATION="$destination"
    fi
else
    binary=$1
    mode=$2
    if [[ "$mode" == field ]]; then exec "$binary" field-team ${3:+"$3"}; fi
    if [[ "$mode" == verify ]]; then exec "$binary" verify-team "${3:-}"; fi
    if [[ "$mode" == inspect ]]; then exec "$binary" inspect-team "${3:-}"; fi
    count=${3:-2}
fi
umask 077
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
    if [[ -n "$records" ]]; then rmdir "$records" 2>/dev/null || true; fi
}
records=""
trap cleanup_team_test EXIT
base=${TMPDIR:-/tmp}
records=$(mktemp -d "${base%/}/CodexTeam-Records.XXXXXXXX")
export TEAM_RECEIPTS="$records"
printf '本轮脱敏记录临时目录 %s\n如未另存，请及时备份 JSON。缺少任一端记录时仍待验。\n' "$records"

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
    echo '用法：./build.sh --test-team [local|bonjour|host] [2|3|4] 或 join 或 verify 目录 或 inspect 文件 或 field [目录]' >&2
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
if [[ "$mode" != lan ]]; then "$binary" verify-team "$records" ${CODEXTEAM_RECEIPT_DESTINATION:+--save}; fi
