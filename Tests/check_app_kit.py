"""Inspect only the fresh application archive made by build.sh, without launching it."""
from pathlib import Path
import os
import plistlib
import stat
import subprocess
import sys
import zipfile


APP = "Codex Team.app"
CONTENTS = APP + "/Contents"
BINARY = CONTENTS + "/MacOS/CodexTeam"
PLIST = CONTENTS + "/Info.plist"
FILES = {BINARY, PLIST, CONTENTS + "/_CodeSignature/CodeResources"}
DIRECTORIES = {APP + "/", CONTENTS + "/", CONTENTS + "/MacOS/", CONTENTS + "/_CodeSignature/"}


def check_entries(entries):
    remaining = FILES | DIRECTORIES
    for entry in entries:
        name = entry.filename
        mode = entry.external_attr >> 16
        valid_type = stat.S_ISDIR(mode) if name in DIRECTORIES else stat.S_ISREG(mode)
        if name not in remaining or not valid_type:
            raise ValueError("应用包包含多余、重复或类型异常的文件")
        remaining.remove(name)
    if remaining:
        raise ValueError("应用包缺少必要文件")


def check_version(info, version, build):
    expected = {
        "CFBundleIdentifier": "local.codexteam.mac",
        "CFBundlePackageType": "APPL",
        "CFBundleExecutable": "CodexTeam",
        "CFBundleShortVersionString": version.split("-")[0],
        "CFBundleVersion": build,
        "CodexTeamVersion": version,
        "LSMinimumSystemVersion": "14.0",
        "NSBonjourServices": ["_codexteam._tcp"],
    }
    if not isinstance(info, dict):
        raise ValueError("应用信息格式异常")
    description = info.get("NSLocalNetworkUsageDescription")
    if not isinstance(description, str) or not description.strip():
        raise ValueError("应用缺少局域网权限说明 · NSLocalNetworkUsageDescription")
    for key, value in expected.items():
        if info.get(key) != value:
            raise ValueError("应用信息不匹配 · " + key)


def check_extraction(package, destination):
    # Verify the actual ditto output before reading metadata or invoking tools.
    # Walk only known directories, without following links.
    remaining = FILES | DIRECTORIES
    folders = [destination]
    while folders:
        folder = folders.pop()
        for path in folder.iterdir():
            mode = path.lstat().st_mode
            name = path.relative_to(destination).as_posix()
            if stat.S_ISDIR(mode):
                name += "/"
                folders.append(path)
            elif not stat.S_ISREG(mode):
                raise ValueError("解压后出现非普通文件")
            if name not in remaining:
                raise ValueError("解压后存在多余文件或类型不符")
            remaining.remove(name)
    if remaining:
        raise ValueError("解压后缺少应用文件")
    for name in sorted(FILES):
        with package.open(name) as archived, (destination / name).open("rb") as extracted:
            while True:
                chunk = archived.read(128 * 1024)
                if extracted.read(128 * 1024) != chunk:
                    raise ValueError("解压后文件内容与 ZIP 不符")
                if not chunk:
                    break


def check_archive(archive, version, build, destination):
    with zipfile.ZipFile(archive) as package:
        check_entries(package.infolist())
        destination.mkdir(mode=0o700)
        subprocess.run(["ditto", "-x", "-k", archive, destination], check=True)
        check_extraction(package, destination)
    binary = destination / BINARY
    if not os.access(binary, os.X_OK):
        raise ValueError("应用缺少执行权限")
    check_version(plistlib.loads((destination / PLIST).read_bytes()), version, build)
    arches = subprocess.check_output(["lipo", "-archs", binary], text=True).split()
    if sorted(arches) != ["arm64", "x86_64"]:
        raise ValueError("应用必须同时包含 Apple Silicon 和 Intel 两个架构")
    signature = subprocess.run(
        ["codesign", "--verify", "--strict", "--all-architectures", destination / APP],
        capture_output=True, text=True)
    if signature.returncode:
        raise ValueError("应用签名校验失败 · " + signature.stderr.strip())
    print(f"PASS app kit · {version} ({build}) · arm64 x86_64 · 解压文件与 ZIP 一致，版本、局域网声明及签名通过", flush=True)


if __name__ == "__main__":
    try:
        check_archive(sys.argv[1], sys.argv[2], sys.argv[3], Path(sys.argv[4]))
    except (OSError, ValueError, zipfile.BadZipFile, plistlib.InvalidFileException,
            subprocess.CalledProcessError) as exc:
        sys.exit(f"应用包检查失败 · {exc}")
