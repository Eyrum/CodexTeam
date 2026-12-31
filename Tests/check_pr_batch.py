"""Replay independent single-commit changes in a disposable Git index only."""
import argparse
import json
import os
from pathlib import Path
import subprocess
import tempfile


def text_overlap(git, folder, path, parent, head):
    """Compare three ordinary text blobs without checking out or applying the result."""
    manual = "需人工核对"
    spec = ":(literal)" + path
    mode = None
    for label, revision in (("current", None), ("parent", parent), ("candidate", head)):
        if revision is None:
            entry = git("ls-files", "--stage", "-z", "--", spec).stdout
        else:
            entry = git("ls-tree", "-z", revision, "--", spec).stdout
        metadata, _, name = entry.partition(b"\t")
        # Exclude directory/file replacements, additions, deletions, symlinks,
        # submodules and mode changes. Only compare exact, single entries.
        if name != path.encode() + b"\0":
            return manual
        file_mode, middle, last = metadata.split()
        if file_mode not in (b"100644", b"100755") or mode not in (None, file_mode):
            return manual
        mode = file_mode
        blob = (middle if revision is None else last).decode("ascii")
        if int(git("cat-file", "-s", blob).stdout) > 2 * 1024 * 1024:
            return manual
        data = git("cat-file", "blob", blob).stdout
        if b"\0" in data:
            return manual
        (folder / label).write_bytes(data)
    # Never run user-defined merge drivers or emit merged text. A positive
    # conflict count is capped at 127. Other failures are inconclusive.
    result = subprocess.run(["git", "merge-file", "-p", "-q", "current", "parent", "candidate"],
                            cwd=folder, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    if result.returncode == 0:
        return "文本无冲突"
    return "文本有冲突" if 1 <= result.returncode <= 127 else manual


def check(base, revisions, cwd=".", *, diagnostics=None):
    env = dict(os.environ, GIT_ALLOW_PROTOCOL="", GIT_NO_REPLACE_OBJECTS="1",
               GIT_OPTIONAL_LOCKS="0", GIT_NO_LAZY_FETCH="1")

    def git(*args, data=None, optional=False, index=None):
        proc = subprocess.run(["git", *args], input=data, cwd=cwd,
                              env=env if index is None else dict(env, GIT_INDEX_FILE=str(index)),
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
        pristine = Path(folder) / "base-index"
        if diagnostics is not None:
            git("read-tree", base, index=pristine)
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
                if diagnostics is not None:
                    solo = git("apply", "--cached", "--check", "--whitespace=nowarn", "-",
                               data=patch, optional=True, index=pristine)
                    diagnostics[head] = (solo.returncode == 0, {})
                for path in sorted(paths):
                    single = git(*diff, "--binary", parents[0], head, "--", ":(literal)" + path).stdout
                    if git("apply", "--cached", "--check", "--whitespace=nowarn", "-",
                           data=single, optional=True).returncode:
                        blocked[head][path] = [prev for prev, files in applied.items() if path in files]
                        if diagnostics is not None:
                            diagnostics[head][1][path] = text_overlap(git, Path(folder), path, parents[0], head)
            else:
                applied[head] = paths
        return base, list(applied), blocked


def main():
    parser = argparse.ArgumentParser(description="按给定顺序在临时索引中预检独立单提交，不合并或执行补丁代码")
    parser.add_argument("--diagnose", action="store_true", help="对跳过的提交检查原始基线，并定位累计索引中的文本冲突")
    parser.add_argument("base")
    parser.add_argument("commits", nargs="+")
    args = parser.parse_args()
    try:
        details = {} if args.diagnose else None
        base, applied, blocked = check(args.base, args.commits, diagnostics=details)
    except (ValueError, OSError) as error:
        parser.error(str(error))
    print(f"基线 {base[:12]} · 可顺序应用 {len(applied)} · 跳过待核对 {len(blocked)}")
    for head, overlaps in blocked.items():
        print(f"{head[:12]} 无法直接应用 · 此前涉及相同文件的提交（仅供定位）")
        if args.diagnose:
            solo, paths = details[head]
            print("  基线单独可应用" if solo else "  基线单独检查失败")
        for path, previous in overlaps.items():
            suffix = ["·", paths[path]] if args.diagnose else []
            print(" ", json.dumps(path, ensure_ascii=False), *(sha[:12] for sha in previous), *suffix)
    if args.diagnose and blocked:
        print("文本对照只用于定位，跳过的提交均未应用。请复核模式、文件变动和实际集成测试。")
    return int(bool(blocked))


if __name__ == "__main__":
    raise SystemExit(main())
