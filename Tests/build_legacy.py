"""Build only the pinned local compatibility fixtures. Never run historical build scripts."""
from pathlib import Path
import os
import re
import subprocess
import sys

# v0.1.2, v0.2, v0.3, v0.4.1 and the four migration baselines from 验收方案.md.
BUILDS = {
    "012": "bf112914722ed6daf50fe7f3b215cb585ceef17a",
    "020": "1aa0cdc103cc3b56edcb236046b976aa97c499c4",
    "030": "4d4d2747082764f2f71db5f40cf1d6f0f3996e8f",
    "041": "31f4d4acad21851ec29300e95b4ef4037ec55622",
    "14": "33dbd838306955316c186db2b05316bcd6515d98",
    "15": "dedfcd654e2ed200c63d3fd835df5a0c44dfd966",
    "29": "432448b8faed488b4ce37a5ae01b70c18b9d7f74",
    "69": "3577cb18343d255b4696922ddae6910e0f6bb353",
}
SNAPSHOT = "d659afa984a2cf3bdd2d9558e84cca6ee7bea1c5"


def git(*args, **options):
    return subprocess.run(["git", "--no-replace-objects", *args], stdout=subprocess.PIPE,
                          env=dict(os.environ, GIT_NO_LAZY_FETCH="1", GIT_ALLOW_PROTOCOL=""),
                          **options)


def blob(commit, name):
    return git("cat-file", "blob", f"{commit}:{name}", check=True).stdout


def build(directory, flags):
    missing = [rev[:7] for rev in [*BUILDS.values(), SNAPSHOT]
               if git("cat-file", "-e", rev + "^{commit}", stderr=subprocess.DEVNULL).returncode]
    if missing:
        print("SKIP E2E · 本机缺少旧版提交，仅运行当前版 · " + ", ".join(missing))
        return
    directory.mkdir()
    # The Swift regression checks the old script's SHA-256 before running it.
    (directory / "snapshot71.py").write_bytes(blob(SNAPSHOT, "history_snapshot.py"))
    for label, rev in BUILDS.items():
        print(f"E2E · 编译兼容样本 {label}（{rev[:7]}）", flush=True)
        src = directory / (label + "-src")
        src.mkdir()
        names = git("ls-tree", "--name-only", rev, check=True).stdout.decode().splitlines()
        for name in names:
            if re.fullmatch(r"[A-Za-z0-9_]+\.swift", name):
                (src / name).write_bytes(blob(rev, name))
        if not label.startswith("0"):
            script = blob(rev, "build.sh").decode()
            version = dict(re.findall(r"^(version|suffix|build)=([.0-9a-z-]+)$", script, re.M))
            if version["build"] != label:
                raise ValueError("历史构建号与固定样本不符")
            (src / "AppVersion.swift").write_text(
                'enum AppVersion {{ static let version = "{version}{suffix}"\n'
                'static let build = "{build}" }}\n'.format(**version))
        subprocess.run(["swiftc", *flags, *sorted(src.glob("*.swift")), "-o", directory / label], check=True)


if __name__ == "__main__":
    build(Path(sys.argv[1]), sys.argv[2:])
