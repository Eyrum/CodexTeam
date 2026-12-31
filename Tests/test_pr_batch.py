import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

from check_pr_batch import check


class BatchTest(unittest.TestCase):
    def git(self, *args):
        return subprocess.check_output(["git", "-c", "user.name=Fixture", "-c", "user.email=test@example.org",
                                        "-c", "commit.gpgsign=false", "-c", "core.hooksPath=/dev/null",
                                        *args], cwd=self.root).decode().strip()

    def commit(self, **files):
        for name, value in files.items():
            (self.root / name).write_text(value)
        self.git("add", ".")
        self.git("commit", "-qm", "fixture")
        return self.git("rev-parse", "HEAD")

    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.git("init", "-q")
        self.base = self.commit(a="base", b="base")
        self.first = self.commit(a="first")

    def test_atomic_skip_and_dirty_checkout(self):
        self.git("checkout", "-q", self.base)
        other = self.commit(a="other", b="other")
        self.git("checkout", "-q", self.base)
        last = self.commit(b="last")
        (self.root / "a").write_text("staged")
        self.git("add", "a")
        (self.root / "a").write_text("working")
        index = self.root / ".git/index"
        before = index.read_bytes()
        self.assertEqual(check(self.base, [self.first, other, last], self.root),
                         (self.base, [self.first, last], {other: {"a": [self.first]}}))
        self.assertEqual(index.read_bytes(), before)
        self.assertEqual(self.git("rev-parse", "HEAD"), last)
        self.assertEqual((self.root / "a").read_text(), "working")

    def test_reject_stacked_duplicate_or_included(self):
        stacked = self.commit(b="second")
        for heads in ([stacked], [self.first, self.first], [self.base], []):
            with self.subTest(heads=heads), self.assertRaises(ValueError):
                check(self.base, heads, self.root)

    def test_cli_from_subdirectory_checks_whole_tree(self):
        self.git("checkout", "-q", self.base)
        conflict = self.commit(a="other", b="other")
        self.git("checkout", "-q", self.base)
        last = self.commit(b="last")
        nested = self.root / "nested"
        nested.mkdir()
        script = Path(__file__).resolve().with_name("check_pr_batch.py")
        index = self.root / ".git/index"
        before = index.read_bytes()
        for noprefix in ("false", "true"):
            self.git("config", "diff.noprefix", noprefix)
            result = subprocess.run([sys.executable, "-I", "-B", script, self.base,
                                     self.first, conflict, last], cwd=nested,
                                    capture_output=True, text=True, timeout=15)
            self.assertEqual(result.returncode, 1, result.stderr)
            self.assertEqual(result.stderr, "")
            self.assertIn("可顺序应用 2 · 跳过待核对 1", result.stdout)
            self.assertIn(conflict[:12] + " 无法直接应用", result.stdout)
            self.assertIn('"a" ' + self.first[:12], result.stdout)
            self.assertNotIn('"b"', result.stdout)
            self.assertEqual(index.read_bytes(), before)
            self.assertEqual(self.git("rev-parse", "HEAD"), last)
        # unittest writes progress dots without a newline to the same log.
        print("\nPASS batch CLI · nested invocation, overlap, clean continuation and original index", file=sys.stderr)
