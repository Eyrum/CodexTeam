import io
import os
from pathlib import Path
import stat
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch
from zipfile import BadZipFile, ZipFile, ZipInfo

from Tests import check_pair_kit as kit


ROOT = "CodexTeam-Pair-57"
VERSION = "0.9.0-alpha.25"
BUILD = "57"


class PairKitTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.base = Path(tmp.name)
        self.folder = self.base / ROOT
        self.folder.mkdir()
        self.folder.chmod(0o755)
        self.expected = {name: Path(kit.__file__).with_name(script).read_bytes()
                         for name, script in kit.SCRIPTS.items()}
        self.expected[kit.BINARY] = b"unsigned fixture"
        for name, data in self.expected.items():
            path = self.folder / name
            path.write_bytes(data)
            path.chmod(0o755)

    def test_archive_requires_exact_names_types_permissions_and_contents(self):
        def check(entries):
            stream = io.BytesIO()
            with ZipFile(stream, "w") as archive:
                for name, mode, data in entries:
                    item = ZipInfo(name)
                    item.external_attr = mode << 16
                    archive.writestr(item, data)
            with ZipFile(stream) as archive:
                kit.check_entries(archive, ROOT, self.expected)

        regular = stat.S_IFREG | 0o755
        valid = [(ROOT + "/", stat.S_IFDIR | 0o755, b"")]
        valid.extend((ROOT + "/" + name, regular, data) for name, data in self.expected.items())
        check(valid)
        for index, (name, _, data) in enumerate(valid):
            rest = valid[:index] + valid[index + 1:]
            with self.subTest(missing=name), self.assertRaises(ValueError):
                check(rest)
            for mode in (stat.S_IFLNK | 0o755, stat.S_IFREG | 0o644, stat.S_IFREG | 0o777):
                with self.subTest(name=name, mode=mode), self.assertRaises(ValueError):
                    check(rest + [(name, mode, data)])
            if data:
                with self.subTest(altered=name), self.assertRaises(ValueError):
                    check(rest + [(name, regular, b"!" + data[1:])])
        for extra in ("../test", ROOT + "/.DS_Store", ROOT + "/History/events.sqlite"):
            with self.subTest(extra=extra), self.assertRaises(ValueError):
                check(valid + [(extra, regular, b"")])
        with self.assertWarns(UserWarning), self.assertRaisesRegex(ValueError, "重复"):
            check(valid + [valid[-1]])

    def test_corrupt_payload_fails_zip_integrity_check(self):
        stream = io.BytesIO()
        with ZipFile(stream, "w") as archive:
            for name, data in [(ROOT + "/", b"")] + [(ROOT + "/" + k, v) for k, v in self.expected.items()]:
                item = ZipInfo(name)
                item.external_attr = ((stat.S_IFDIR if item.is_dir() else stat.S_IFREG) | 0o755) << 16
                archive.writestr(item, data)
        damaged = stream.getvalue().replace(b"unsigned fixture", b"modified fixture")
        with ZipFile(io.BytesIO(damaged)) as archive, self.assertRaises(BadZipFile):
            kit.check_entries(archive, ROOT, self.expected)

    def test_non_regular_program_rejected_before_read(self):
        binary = self.folder / kit.BINARY
        binary.unlink()
        os.mkfifo(binary)
        with patch.object(Path, "read_bytes", side_effect=AssertionError("unexpected read")):
            with self.assertRaisesRegex(ValueError, "程序不匹配"):
                kit.package_kit(self.folder, self.base / "bad.zip", VERSION, BUILD, self.base / "out")
        self.assertFalse((self.base / "bad.zip").exists())

    def test_reject_changed_launchers_symlinks_and_missing_permissions(self):
        kit.check_tree(self.folder, self.expected)
        for name, data in self.expected.items():
            path = self.folder / name
            path.chmod(0o644)
            with self.assertRaisesRegex(ValueError, "权限"):
                kit.check_tree(self.folder, self.expected)
            path.chmod(0o755)
            path.write_bytes(b"other")
            with self.assertRaisesRegex(ValueError, "不符"):
                kit.check_tree(self.folder, self.expected)
            original = self.base / name
            path.rename(original)
            original.write_bytes(data)
            path.symlink_to(original)
            with self.assertRaisesRegex(ValueError, "类型"):
                kit.check_tree(self.folder, self.expected)
            path.unlink()
            original.rename(path)
        (self.folder / "extra").touch()
        with self.assertRaisesRegex(ValueError, "只含"):
            kit.check_tree(self.folder, self.expected)

    def test_wrong_architecture_stops_launch_and_stale_versions_are_rejected(self):
        binary = self.folder / kit.BINARY
        for arches in ("arm64", "x86_64", "arm64 x86_64 other"):
            with patch.object(subprocess, "check_output", return_value=arches) as command:
                with self.assertRaisesRegex(ValueError, "架构"):
                    kit.check_binary(binary, VERSION, BUILD)
                command.assert_called_once_with(["lipo", "-archs", binary], text=True)
        for reported in ("CodexTeamPair 0.9.0-alpha.24 57", "CodexTeamPair 0.9.0-alpha.25 56", ""):
            with patch.object(subprocess, "check_output", side_effect=["arm64 x86_64", reported]), \
                    patch.object(subprocess, "run", return_value=subprocess.CompletedProcess([], 0)):
                with self.assertRaisesRegex(ValueError, "构建号"):
                    kit.check_binary(binary, VERSION, BUILD)

    @unittest.skipUnless(sys.platform == "darwin", "requires macOS ditto and codesign")
    def test_real_extraction_preserves_utf8_names_and_rejects_unsigned_program(self):
        archive = self.base / "pair.zip"
        out = self.base / "解压 目录"
        with patch.object(subprocess, "check_output", return_value="arm64 x86_64") as command:
            with self.assertRaisesRegex(ValueError, "签名"):
                kit.package_kit(self.folder, archive, VERSION, BUILD, out)
            command.assert_called_once_with(["lipo", "-archs", out / ROOT / kit.BINARY], text=True)
        with ZipFile(archive) as package:
            for name in kit.SCRIPTS:
                self.assertTrue(package.getinfo(ROOT + "/" + name).flag_bits & 0x800)
        kit.check_tree(out / ROOT, self.expected)
