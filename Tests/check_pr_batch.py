"""Replay independent single-commit changes in a disposable Git index only."""
import argparse
import json
import os
from pathlib import Path
import subprocess
import tempfile


def check(base, revisions, cwd="."):
    env = dict(os.environ, GIT_ALLOW_PROTOCOL="", GIT_NO_REPLACE_OBJECTS="1",
               GIT_OPTIONAL_LOCKS="0", GIT_NO_LAZY_FETCH="1")

    def git(*args, data=None, optional=False):
        proc = subprocess.run(["git", *args], input=data, cwd=cwd, env=env,
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        if proc.returncode and not (optional and proc.returncode == 1):
            raise ValueError("Git 操作失败，请核对本地仓库和提交：" + args[0])
        return proc

    def resolve(ref):
        return git("rev-parse", "--verify", "--end-of-options", ref + "^{commit}").stdout.decode().strip()

    # git apply silently skips files outside the current subdirectory, even
    # with --cached. Keep every diff, literal pathspec and apply at the root.
    if git("rev-parse", "--show-prefix").stdout != b"\n":
        cwd = os.fsdecode(git("rev-parse", "--show-toplevel").stdout[:-1])
    base = resolve(base)
    heads = [resolve(ref) for ref in revisions]
    if not heads or len(set(heads)) != len(heads):
        raise ValueError("需要提供非空且不重复的提交列表")
    objects = git("rev-parse", "--git-path", "objects").stdout.decode().rstrip("\n")
    original = str((Path(cwd) / objects).resolve())
    if os.pathsep in original:
        raise ValueError("仓库对象路径含分隔符")
    with tempfile.TemporaryDirectory() as folder:
        scratch = Path(folder) / "objects"
        scratch.mkdir()
        env.update(GIT_INDEX_FILE=str(Path(folder) / "index"), GIT_OBJECT_DIRECTORY=str(scratch),
                   GIT_ALTERNATE_OBJECT_DIRECTORIES=original)
        git("read-tree", base)
        applied = {}
        blocked = {}
        for head in heads:
            parents = git("rev-list", "--parents", "-1", head).stdout.decode().split()[1:]
            if (len(parents) != 1 or git("merge-base", "--is-ancestor", parents[0], base, optional=True).returncode
                    or not git("merge-base", "--is-ancestor", head, base, optional=True).returncode):
                raise ValueError(f"{head[:12]} 不是基线之外的独立单提交")
            diff = ("diff", "--no-ext-diff", "--no-textconv", "--no-renames", "--no-color",
                    "--src-prefix=a/", "--dst-prefix=b/", "--ignore-submodules=none", "--submodule=short")
            patch = git(*diff, "--binary", parents[0], head).stdout
            if not patch:
                raise ValueError(f"{head[:12]} 没有文件变化")
            paths = set(git(*diff, "--name-only", "-z", parents[0], head).stdout.decode().split("\0")[:-1])
            # git apply is atomic without --reject. Keep testing later independent patches.
            if git("apply", "--cached", "--whitespace=nowarn", "-", data=patch, optional=True).returncode:
                blocked[head] = {}
                for path in sorted(paths):
                    single = git(*diff, "--binary", parents[0], head, "--", ":(literal)" + path).stdout
                    if git("apply", "--cached", "--check", "--whitespace=nowarn", "-",
                           data=single, optional=True).returncode:
                        blocked[head][path] = [prev for prev, files in applied.items() if path in files]
            else:
                applied[head] = paths
        return base, list(applied), blocked


def main():
    parser = argparse.ArgumentParser(description="按给定顺序在临时索引中预检独立单提交，不合并或执行补丁代码")
    parser.add_argument("base")
    parser.add_argument("commits", nargs="+")
    args = parser.parse_args()
    try:
        base, applied, blocked = check(args.base, args.commits)
    except (ValueError, OSError) as error:
        parser.error(str(error))
    print(f"基线 {base[:12]} · 可顺序应用 {len(applied)} · 跳过待核对 {len(blocked)}")
    for head, overlaps in blocked.items():
        print(f"{head[:12]} 无法直接应用 · 此前涉及相同文件的提交（仅供定位）")
        for path, previous in overlaps.items():
            print(" ", json.dumps(path, ensure_ascii=False), *(sha[:12] for sha in previous))
    return int(bool(blocked))


if __name__ == "__main__":
    raise SystemExit(main())
