"""Package only the local build and check its extracted copies before running either launcher."""
from pathlib import Path
import os
import stat
import subprocess
import sys
import zipfile


BINARY = "CodexTeamPair"
SCRIPTS = {"双机验收.command": "run_pair.sh", "多人验收.command": "run_team.sh"}


def check_tree(folder, expected):
    if folder.is_symlink() or not folder.is_dir() or {p.name for p in folder.iterdir()} != set(expected):
        raise ValueError("验收包目录应只含验收程序和两个入口")
    for name, data in expected.items():
        path = folder / name
        mode = path.lstat().st_mode
        if not stat.S_ISREG(mode) or stat.S_IMODE(mode) != 0o755 or not os.access(path, os.X_OK):
            raise ValueError("验收包文件类型或执行权限异常 · " + name)
        if path.read_bytes() != data:
            raise ValueError("文件与本次构建或入口源码不符 · " + name)


def check_entries(package, root, expected):
    remaining = {root + "/": b""}
    remaining.update({root + "/" + name: data for name, data in expected.items()})
    for entry in package.infolist():
        name = entry.filename
        if name not in remaining or entry.orig_filename != name:
            raise ValueError("验收包包含多余或重复的文件")
        data = remaining.pop(name)
        kind = stat.S_IFDIR if name == root + "/" else stat.S_IFREG
        if entry.external_attr >> 16 != (kind | 0o755) or entry.flag_bits & 1:
            raise ValueError("验收包内文件类型或权限异常")
        if entry.file_size != len(data) or package.read(entry) != data:
            raise ValueError("验收包内容与本次构建不符")
    if remaining:
        raise ValueError("验收包缺少必要文件")


def check_binary(binary, version, build):
    arches = subprocess.check_output(["lipo", "-archs", binary], text=True).split()
    if sorted(arches) != ["arm64", "x86_64"]:
        raise ValueError("验收程序必须同时包含 Apple Silicon 和 Intel 两个架构")
    signed = subprocess.run(["codesign", "--verify", "--strict", "--all-architectures", binary],
                            capture_output=True, text=True)
    if signed.returncode:
        raise ValueError("验收程序签名校验失败 · " + signed.stderr.strip())
    # Only launch the byte-for-byte copy of our newly built executable.
    reported = subprocess.check_output([binary, "--version"], text=True, timeout=10)
    if reported.strip() != f"{BINARY} {version} {build}":
        raise ValueError("验收程序版本或构建号不匹配")


def package_kit(kit, archive, version, build, destination):
    root = "CodexTeam-Pair-" + build
    if kit.name != root or kit.is_symlink() or not stat.S_ISREG((kit / BINARY).lstat().st_mode):
        raise ValueError("验收包目录或程序不匹配")
    expected = {name: Path(__file__).with_name(script).read_bytes() for name, script in SCRIPTS.items()}
    expected[BINARY] = (kit / BINARY).read_bytes()
    check_tree(kit, expected)
    # zipfile marks the Chinese launcher names as UTF-8. Check with macOS ditto independently.
    with zipfile.ZipFile(archive, "x", compression=zipfile.ZIP_DEFLATED) as package:
        package.write(kit, root)
        for name in expected:
            package.write(kit / name, root + "/" + name)
    with zipfile.ZipFile(archive) as package:
        check_entries(package, root, expected)
    destination.mkdir(mode=0o700)
    subprocess.run(["ditto", "-x", "-k", archive, destination], check=True)
    unpacked = destination / root
    if list(destination.iterdir()) != [unpacked]:
        raise ValueError("验收包解压目录异常")
    check_tree(unpacked, expected)
    check_binary(unpacked / BINARY, version, build)
    print(f"PASS pair kit · {version} ({build}) · arm64 x86_64 · 解压后程序、入口、权限及签名通过", flush=True)


if __name__ == "__main__":
    try:
        package_kit(Path(sys.argv[1]), Path(sys.argv[2]), sys.argv[3], sys.argv[4], Path(sys.argv[5]))
    except (OSError, ValueError, zipfile.BadZipFile, subprocess.SubprocessError) as exc:
        sys.exit(f"验收包检查失败 · {exc}")
