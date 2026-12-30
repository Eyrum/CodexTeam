#!/bin/bash
# bash -c receives no arguments for B, or the team member count and slot.
# Stdin carries SHA-256, the key and the byte length on separate lines, followed
# by the binary. The controller keeps stdin open for cancellation.
set +x +v +a
exec 3>&2 2>/dev/null
umask 077
export LC_ALL=C

work=
child=
watchdog=
interrupted_status=21

fail() {
    case "$1" in
        21) printf '%s\n' '远端接收或准备失败' >&3 ;;
        22) printf '%s\n' '远端程序校验失败' >&3 ;;
        23) printf '%s\n' '远端加入失败' >&3 ;;
        24) printf '%s\n' '远端回执异常' >&3 ;;
        25) printf '%s\n' '远端加入超时' >&3 ;;
    esac
    exit "$1"
}

cleanup() {
    trap '' HUP INT TERM
    if [[ -n "$watchdog" ]]; then
        kill -KILL "$watchdog" || true
        wait "$watchdog" || true
    fi
    if [[ -n "$child" ]]; then
        kill -KILL "$child" || true
        wait "$child" || true
    fi
    if [[ -n "$work" ]]; then
        /bin/rm -rf "$work"
    fi
}

trap cleanup EXIT
trap 'fail "$interrupted_status"' HUP INT TERM

hash_pattern='^[0-9a-f]{64}$'
key_pattern='^[A-Za-z0-9+/]{42}[AEIMQUYcgkosw048]=$'
unset pair_key
IFS= read -r -n 65 expected_hash && [[ "$expected_hash" =~ $hash_pattern ]] || fail 21
IFS= read -r -n 45 pair_key && [[ "$pair_key" =~ $key_pattern ]] || fail 21
IFS= read -r -n 9 size && [[ "$size" =~ ^[1-9][0-9]{0,7}$ ]] || fail 21

role_args=(join)
inspect=inspect-pair
time_limit=360
if [[ $# != 0 ]]; then
    [[ $# == 2 && "$1" =~ ^[2-4]$ && "$2" =~ ^[1-4]$ && $2 -le $1 ]] || fail 21
    role_args=(member)
    inspect=inspect-team
    time_limit=480
fi

work=$(/usr/bin/mktemp -d /private/tmp/CodexTeam-PairJoin.XXXXXXXX) || fail 21
cd "$work" || fail 21
binary="$work/CodexTeamPair"
box="$work/box"
receipts="$work/receipts"
/bin/mkdir "$box" "$receipts" "$work/home" "$work/tmp" || fail 21
/usr/bin/head -c "$size" > "$binary" || fail 21
actual_size=$(/usr/bin/wc -c < "$binary") || fail 21
(( actual_size == size )) || fail 21
# sshd supplies EOF when the controller exits or its SSH session drops.
# Keep one reader for this channel, independent of the role's key stdin.
exec 4<&0
(
    IFS= read -r -n 1 _ <&4 || true
    kill -TERM "$$"
) >/dev/null 3>&- &
watchdog=$!
exec 4<&-
if [[ "$inspect" == inspect-team ]]; then
    role_args+=(lan "$box" "$1" "$2")
else
    role_args+=(lan "$box")
fi

isolated=(/usr/bin/env -i PATH=/usr/bin:/bin:/usr/sbin:/sbin LC_ALL=C
    HOME="$work/home" CFFIXED_USER_HOME="$work/home" TMPDIR="$work/tmp"
    CODEX_HOME="$work/home" TEAM_BOX="$box" PAIR_RECEIPTS="$receipts" TEAM_RECEIPTS="$receipts")
actual_hash=$("${isolated[@]}" /usr/bin/shasum -a 256 < "$binary") || fail 22
[[ "${actual_hash%% *}" == "$expected_hash" ]] || fail 22
"${isolated[@]}" /usr/bin/codesign --verify --strict --all-architectures "$binary" >/dev/null || fail 22
/bin/chmod 700 "$binary" || fail 21

export TMPDIR="$work/tmp"
interrupted_status=23
SECONDS=0
"${isolated[@]}" "$binary" "${role_args[@]}" <<< "$pair_key" >/dev/null 3>&- &
child=$!
unset pair_key
while kill -0 "$child"; do
    (( SECONDS < time_limit )) || fail 25
    /bin/sleep 1
done
wait "$child"
join_status=$?
child=
(( SECONDS < time_limit )) || fail 25
(( join_status == 0 )) || fail 23

interrupted_status=24
shopt -s nullglob dotglob
records=("$receipts"/*)
(( ${#records[@]} == 1 )) || fail 24
record=${records[0]}
[[ -f "$record" && ! -L "$record" ]] || fail 24
"${isolated[@]}" "$binary" "$inspect" "$record" >/dev/null 3>&- || fail 24
mode=$("${isolated[@]}" /usr/bin/plutil -extract mode raw -expect string -o - "$record") || fail 24
run=$("${isolated[@]}" /usr/bin/plutil -extract run raw -expect string -o - "$record") || fail 24
[[ "$mode" == lan ]] || fail 24
if [[ "$inspect" == inspect-team ]]; then
    count=$("${isolated[@]}" /usr/bin/plutil -extract count raw -expect integer -o - "$record") || fail 24
    slot=$("${isolated[@]}" /usr/bin/plutil -extract slot raw -expect integer -o - "$record") || fail 24
    [[ "$count" == "$1" && "$slot" == "$2" && "${record##*/}" == "team-$run-member-$slot.json" ]] || fail 24
else
    role=$("${isolated[@]}" /usr/bin/plutil -extract role raw -expect string -o - "$record") || fail 24
    [[ "$role" == B && "${record##*/}" == "pair-$run-B.json" ]] || fail 24
fi
/bin/cat "$record" || fail 24
