"""Run the local acceptance stages with isolated processes and data."""

import os
from pathlib import Path
import plistlib
import signal
import subprocess
import sys
import tempfile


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
                        try:
                            os.killpg(process.pid, signal.SIGKILL)
                        except ProcessLookupError:
                            pass
            if markers:
                log.seek(0)
                missing = set(markers)
                for line in log:
                    value = line.decode("utf-8", errors="replace").rstrip("\r\n")
                    missing = {name for name in missing if value != name and not value.startswith(name + " · ")}
                    if not missing:
                        break
                if missing:
                    raise RuntimeError(f"{label}缺少验收标记（{'、'.join(sorted(missing))}）")
        except (OSError, RuntimeError, KeyboardInterrupt):
            end = log.seek(0, os.SEEK_END)
            if end:
                log.seek(max(0, end - 4096))
                print(f"E2E · {label} · 日志末尾", file=sys.stderr)
                print(log.read().decode("utf-8", errors="replace").rstrip(), file=sys.stderr)
            raise
    print(f"PASS E2E · {label}", flush=True)


def upgrade_markers(previous, current):
    # Bind both restored data sets to the actual builds, not just the phase names.
    if not all(isinstance(n, str) and n.isascii() and n.isdecimal() and not n.startswith("0")
               for n in (previous, current)) or int(previous) >= int(current):
        raise RuntimeError("升级验收构建号异常，请核对解压应用和旧版")
    markers = [f"PASS before · 构建 {previous}", "PASS backup lock", f"PASS upgrade · 构建 {current}",
               f"PASS rollback · 构建 {previous} · 开发单 1 · 待同步 1",
               f"PASS reopen · 构建 {current} · 开发单 2 · 待同步 1",
               "PASS restore lock", "PASS upgrade rehearsal"]
    if previous == "15":
        markers.append("PASS build 15 snapshot")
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
    restore = ["PASS U+E0101 · current · UTF-8 preserved"]
    if legacy.is_dir():
        verify.extend(["--compat-dir", legacy])
        checks.extend(["PASS legacy 0.1", "PASS legacy 0.2", "PASS legacy 0.4", "PASS legacy inbox"])
        restore.append("PASS U+E0101 · build-71 · UTF-8 preserved")
        env["TEAM_SNAPSHOT_71"] = str(legacy / "snapshot71.py")

    stages = [
        ("Swift 规则、搜索、唤醒前检查与设备隔离", [runner / "rules"], ["PASS inbox ownership"]),
        ("Python 备份、清单、交付与打包回归", [*python, "-m", "unittest", "discover", "-s", "Tests"], ["OK"]),
        ("系统 Python 历史库兼容", ["/usr/bin/python3", "-B", "-m", "unittest", "Tests.test_history_snapshot"], ["OK"]),
        ("GitHub PR 与 Codeup MR 离线命令", [*python, scripts / "platform_cli_e2e.py"], ["PASS platform CLI loopback"]),
        ("离线项目唤醒、分支与进度", [runner / "wake"], ["PASS E2E offline project wake"]),
        ("解压应用 MCP、收件箱接管与并发领取", verify, checks),
        ("双向文本、收件箱、权限与主题切换", [runner / "loopback", "--test-inbox-sync"],
         ["PASS E2E bidirectional text", "PASS E2E topic roundtrip"]),
        ("成员收件箱与批量清单", [runner / "loopback", "--test-member-inbox"], ["PASS member inbox isolation"]),
        ("分派、交接与归档拒绝", [runner / "loopback", "--test-plan-blocks"], ["PASS plan controls · enforce"]),
        ("权限、同步、备份恢复及模拟交付", [runner / "loopback", "--test"], restore),
        ("双端菜单与记录核对", [*python, scripts / "run_receipt_e2e.py", binary, "pair"], ["PASS E2E pair receipts"]),
        ("2 至 4 名成员的交接、记录及现场清单", [*python, scripts / "run_receipt_e2e.py", binary, "team"],
         ["PASS E2E team receipts"]),
    ]
    if legacy.is_dir():
        stages.extend([
            ("新旧双向进度与断线恢复", [*python, scripts / "progress_interop.py", legacy / "030"],
             ["PASS new -> new", "PASS new -> legacy", "PASS legacy -> new"]),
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
