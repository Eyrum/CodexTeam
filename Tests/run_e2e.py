"""Run the local acceptance stages with isolated processes and data."""

import os
from pathlib import Path
import plistlib
import signal
import subprocess
import sys
import tempfile
import time


def stop_stage(process):
    # The SSH controller owns separate process groups. Give it time to reap
    # its children and remove its temporary data before forcing the stage out.
    try:
        os.killpg(process.pid, signal.SIGTERM)
        deadline = time.monotonic() + 5
        while time.monotonic() < deadline:
            process.poll()
            os.killpg(process.pid, 0)
            time.sleep(0.05)
        os.killpg(process.pid, signal.SIGKILL)
    except ProcessLookupError:
        pass


def run_stage(label, command, runner, env, markers=()):
    print(f"E2E · {label}", flush=True)
    with tempfile.TemporaryFile(dir=runner / "tmp") as log:
        try:
            with subprocess.Popen(
                command, cwd=runner, env=env, stdin=subprocess.DEVNULL,
                stdout=log, stderr=subprocess.STDOUT, start_new_session=True,
            ) as process:
                try:
                    status = process.wait(timeout=300)
                    if status:
                        raise RuntimeError(f"{label}失败（退出码 {status}）")
                except subprocess.TimeoutExpired:
                    raise RuntimeError(f"{label}超时（300 秒）") from None
                finally:
                    if process.returncode != 0:
                        stop_stage(process)
            if markers:
                log.seek(0)
                # Only the migration rehearsal promises a single ordered sequence.
                # Read to EOF so an appended stale retry cannot pass unnoticed.
                ordered = "PASS upgrade rehearsal" in markers
                phases = []
                missing = set(markers)
                for line in log:
                    value = line.decode("utf-8", errors="replace").rstrip("\r\n")
                    missing = {name for name in missing if value != name and not value.startswith(name + " · ")}
                    if ordered:
                        phase = value.partition(" · ")[0]
                        if phase in UPGRADE_PHASES:
                            phases.append(phase)
                    elif not missing:
                        break
                if missing:
                    raise RuntimeError(f"{label}缺少验收标记（{'、'.join(sorted(missing))}）")
                if ordered and phases != [marker.partition(" · ")[0] for marker in markers]:
                    raise RuntimeError(f"{label}升级演练阶段重复、顺序错误或混入其他构建记录")
        except (OSError, RuntimeError, KeyboardInterrupt):
            end = log.seek(0, os.SEEK_END)
            if end:
                log.seek(max(0, end - 4096))
                print(f"E2E · {label} · 日志末尾", file=sys.stderr)
                print(log.read().decode("utf-8", errors="replace").rstrip(), file=sys.stderr)
            raise
    print(f"PASS E2E · {label}", flush=True)


UPGRADE_PHASES = {"PASS before", "PASS build 15 snapshot", "PASS backup lock", "PASS upgrade",
                  "PASS rollback diff", "PASS rollback digest", "PASS rollback", "PASS reopen",
                  "PASS restore lock", "PASS upgrade rehearsal"}


def upgrade_markers(previous, current):
    # Bind both restored data sets to the actual builds, not just the phase names.
    if not all(isinstance(n, str) and n.isascii() and n.isdecimal() and not n.startswith("0")
               for n in (previous, current)) or int(previous) >= int(current):
        raise RuntimeError("升级验收构建号异常，请核对解压应用和旧版")
    markers = [f"PASS before · 构建 {previous}", "PASS backup lock", f"PASS upgrade · 构建 {current}",
               "PASS rollback diff", "PASS rollback digest",
               f"PASS rollback · 构建 {previous} · 开发单 1 · 待同步 1",
               f"PASS reopen · 构建 {current} · 开发单 2 · 待同步 1",
               "PASS restore lock", "PASS upgrade rehearsal"]
    if previous == "15":
        markers.insert(1, "PASS build 15 snapshot")
    return markers


def interrupted(signum, _frame):
    raise InterruptedError(f"测试中断（信号 {signum}）")


def main():
    runner = Path(sys.argv[1]).resolve(strict=True)
    binary = Path(sys.argv[2]).resolve(strict=True)
    scripts = runner / "Tests"
    legacy = runner / "legacy"
    # Never inherit the desktop's inbox, login directory, proxy, CLI tokens or old binaries.
    env = {key: os.environ[key] for key in ("PATH", "LANG", "LC_CTYPE") if key in os.environ}
    env.update(TMPDIR=str(runner / "tmp"), GIT_CONFIG_NOSYSTEM="1", GIT_TERMINAL_PROMPT="0")
    python = [sys.executable, "-B"]
    verify = [*python, runner / "verify.py", "--offline"]
    checks = ["PASS inbox race", "PASS inbox takeover", "PASS concurrent claim", "PASS offline MCP"]
    rules = ["PASS inbox ownership", "PASS remembered NFC", "PASS import events", "PASS archive preflight", "PASS plan filters",
             "PASS sync rebind", "PASS inbox search", "PASS submission draft", "PASS recovery overview",
             "PASS offline inbox counts", "PASS reply locations", "PASS wake branch preflight",
             "PASS invitation deadlines", "PASS connection heartbeat", "PASS offline recovery counts",
             "PASS invitation recovery", "PASS crossed invitation deadline", "PASS sync diagnostics",
             "PASS recovery counters", "PASS recovery missing replies", "PASS atomic single inbox",
             "PASS pending receipt search", "PASS receipt storage", "PASS receipt scope",
             "PASS batch invalid positions", "PASS reply member diagnostics",
             "PASS pair checkpoint diagnostics", "PASS team receipt diagnostics", "PASS plan list reload",
             "PASS archive restore guard", "PASS archive member groups", "PASS wake unfinished merge",
             "PASS wake submodule"]
    restore = ["PASS U+E0101 · current · UTF-8 preserved", "PASS delayed trust load", "PASS discovery restart",
               "PASS import consent", "PASS receipt list", "PASS receipt match", "PASS removal events", "PASS wake confirmation",
               "PASS intake audit", "PASS intake history", "PASS quota menu revision", "PASS quota detail",
               "PASS model quota", "PASS sync markers", "PASS sync diagnostics", "PASS trusted restore",
               "PASS E2E recovery review counts", "PASS inbox unanswered reviews", "PASS plan review filters",
               "PASS CI page diagnostics", "PASS CI binding preflight", "PASS import timeout", "PASS handshake deadline",
               "PASS sync refill", "PASS sync capability hint", "PASS intake closure filter",
               "PASS quota topic history", "PASS help draft conflict", "PASS invitation intake revision",
               "PASS bound claim", "Encrypted recovery, migration and endpoint switch passed"]
    if legacy.is_dir():
        verify.extend(["--compat-dir", legacy])
        checks.extend(["PASS legacy 0.1", "PASS legacy 0.2", "PASS legacy 0.4", "PASS legacy inbox",
                       "PASS legacy receipts"])
        restore.append("PASS U+E0101 · build-71 · UTF-8 preserved")
        env["TEAM_SNAPSHOT_71"] = str(legacy / "snapshot71.py")

    stages = [
        ("Swift 规则、搜索、唤醒前检查与设备隔离", [runner / "rules"], rules),
        ("Python 备份、清单、交付与打包回归", [*python, "-m", "unittest", "discover", "-s", "Tests"],
         ["OK", "PASS batch CLI", "PASS team rollback CLI"]),
        ("系统 Python 历史库兼容", ["/usr/bin/python3", "-B", "-m", "unittest", "Tests.test_history_snapshot"], ["OK"]),
        ("GitHub PR 与 Codeup MR 离线命令", [*python, scripts / "platform_cli_e2e.py"],
         ["PASS platform CLI loopback", "PASS platform CLI · GitHub recheck", "PASS platform CLI · GitHub CI recheck",
          "PASS platform CLI · GitHub source branch", "PASS platform CLI · Codeup duplicate fields",
          "PASS platform CLI · Codeup Check Run pagination", "PASS platform CLI · Codeup CI recheck"]),
        ("离线项目唤醒、分支与进度", [runner / "wake"],
         ["PASS E2E wake branch collision", "PASS E2E wake launch failure", "PASS E2E wake interruption",
          "PASS E2E wake MCP scope", "PASS E2E offline project wake"]),
        ("解压应用 MCP、收件箱接管与并发领取", verify, checks),
        ("邀请到期、心跳重连、双向文本、权限与主题恢复", [runner / "loopback", "--test-inbox-sync"],
         ["PASS E2E bidirectional text", "PASS E2E draft retry", "PASS E2E recovery overview", "PASS E2E topic roundtrip",
          "PASS E2E wake rebind",
          "PASS E2E invitation timeout", "PASS E2E heartbeat reconnect", "PASS E2E refusal scope", "PASS E2E recovery filters",
          "PASS reconnect sleep", "PASS recovery sync overlap", "PASS removal impact", "PASS inbox conflict comparison",
          "PASS inbox build baseline", "PASS inbox round baselines", "PASS inbox unanswered questions",
          "PASS inbox readiness and counts", "PASS inbox recovery details · GitHub", "PASS inbox recovery details · Codeup"]),
        ("成员收件箱与批量清单", [runner / "loopback", "--test-member-inbox"],
         ["PASS member inbox isolation", "PASS batch inbox positions", "PASS batch selection", "PASS offline inbox baseline",
          "PASS E2E batch recovery counts", "PASS batch invalid files", "PASS batch reply diagnostics"]),
        ("分派、交接与归档拒绝", [runner / "loopback", "--test-plan-blocks"], ["PASS plan controls · enforce"]),
        ("权限、同步、备份恢复及模拟交付", [runner / "loopback", "--test"], restore),
        ("双端菜单与记录核对", [*python, scripts / "run_receipt_e2e.py", binary, "pair"],
         ["PASS E2E pair receipts", "PASS E2E pair transport", "PASS E2E pair auto"]),
        ("2 至 4 名成员的交接、记录及现场清单", [*python, scripts / "run_receipt_e2e.py", binary, "team"],
         ["PASS E2E team receipts", *(f"PASS E2E field CLI · {n} 名成员" for n in (2, 3, 4)),
          *(f"PASS E2E field roles · {n} 份角色" for n in (3, 4, 5)),
          *(f"PASS E2E team auto · {n} 名成员" for n in (2, 3, 4))]),
    ]
    if legacy.is_dir():
        stages.extend([
            ("新旧双向进度与断线恢复", [*python, scripts / "progress_interop.py", legacy / "030"],
             ["PASS new -> new", "PASS new -> legacy", "PASS legacy -> new", "PASS delivery push before status"]),
            ("MCP 持续进程与版本切换", [*python, scripts / "mcp_versions.py", legacy / "69"], ["PASS persistent MCP"]),
        ])
        with (runner / "Codex Team.app" / "Contents" / "Info.plist").open("rb") as info:
            current = plistlib.load(info).get("CFBundleVersion")
        for number in ("14", "15", "29", "69"):
            markers = upgrade_markers(number, current)
            stages.append((f"构建 {number} 升级、回退与双版本重开",
                           [*python, runner / "verify_upgrade.py", legacy / number], markers))

    for index, (label, command, markers) in enumerate(stages, 1):
        inbox = runner / f"stage-{index}"
        inbox.mkdir(mode=0o700)
        home = runner / "tmp" / f"home-{index}"
        home.mkdir(mode=0o700)
        run_stage(label, command, runner, dict(env, TEAM_BOX=str(inbox), HOME=str(home), CODEX_HOME=str(home)), markers)
    if legacy.is_dir():
        print(f"PASS E2E · {len(stages)} 个本机验收阶段通过", flush=True)
    else:
        print(f"PARTIAL E2E · {len(stages)} 个本机阶段通过，旧版兼容、升级和回退未验证", flush=True)
        sys.exit(2)


if __name__ == "__main__":
    signal.signal(signal.SIGTERM, interrupted)
    signal.signal(signal.SIGHUP, interrupted)
    try:
        main()
    except (OSError, RuntimeError, KeyboardInterrupt) as error:
        print(f"FAIL E2E · {error or '测试中断'}", file=sys.stderr)
        sys.exit(1)
