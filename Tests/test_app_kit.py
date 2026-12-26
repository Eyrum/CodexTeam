from pathlib import Path
import plistlib
import stat
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch
from zipfile import ZipFile, ZipInfo

from Tests import check_app_kit as kit


VERSION = "0.9.0-alpha.20"
BUILD = "52"
INFO = dict(CFBundleIdentifier="local.codexteam.mac", CFBundlePackageType="APPL",
            CFBundleExecutable="CodexTeam", CFBundleShortVersionString="0.9.0",
            CFBundleVersion=BUILD, CodexTeamVersion=VERSION, LSMinimumSystemVersion="14.0")


def entry(name, kind=None):
    item = ZipInfo(name)
    item.external_attr = (kind or (stat.S_IFDIR if name.endswith("/") else stat.S_IFREG)) << 16
    return item


class AppKitTests(unittest.TestCase):
    def test_archive_contents(self):
        entries = [entry(name) for name in sorted(kit.FILES | kit.DIRECTORIES)]
        kit.check_entries(entries)
        for extra in ("History/events.sqlite", "../other", kit.BINARY, kit.CONTENTS + "/.DS_Store"):
            with self.subTest(extra=extra), self.assertRaises(ValueError):
                kit.check_entries(entries + [entry(extra)])
        for index, item in enumerate(entries):
            rest = entries[:index] + entries[index + 1:]
            with self.subTest(missing=item.filename), self.assertRaises(ValueError):
                kit.check_entries(rest)
            with self.subTest(link=item.filename), self.assertRaises(ValueError):
                kit.check_entries(rest + [entry(item.filename, stat.S_IFLNK)])

    def test_bundle_fields(self):
        kit.check_version(INFO, VERSION, BUILD)
        for key in INFO:
            with self.subTest(field=key), self.assertRaisesRegex(ValueError, key):
                kit.check_version(dict(INFO, **{key: "different"}), VERSION, BUILD)
        with self.assertRaisesRegex(ValueError, "CodexTeamVersion"):
            kit.check_version(INFO, "0.9.0-alpha.19", BUILD)

    def test_reject_unexpected_files_before_unpack(self):
        with tempfile.TemporaryDirectory() as root:
            archive, folder = Path(root) / "bad.zip", Path(root) / "output"
            with ZipFile(archive, "w") as package:
                package.writestr(entry("../other"), b"")
            with self.assertRaises(ValueError):
                kit.check_archive(archive, VERSION, BUILD, folder)
            self.assertFalse(folder.exists())

    @unittest.skipUnless(sys.platform == "darwin", "requires macOS ditto and codesign")
    def test_unpacked_binary(self):
        # Exercise the actual macOS extraction step with harmless stand-ins.
        with tempfile.TemporaryDirectory() as root:
            archive = Path(root) / "mock.zip"
            with ZipFile(archive, "w") as package:
                for name in sorted(kit.FILES | kit.DIRECTORIES):
                    item = entry(name)
                    item.external_attr |= 0o755 << 16
                    data = b"" if item.is_dir() else b"fixture"
                    package.writestr(item, plistlib.dumps(INFO) if name == kit.PLIST else data)
            for arches in ("arm64", "x86_64", "arm64 x86_64 other"):
                with self.subTest(arches=arches), patch.object(subprocess, "check_output", return_value=arches):
                    with self.assertRaisesRegex(ValueError, "架构"):
                        kit.check_archive(archive, VERSION, BUILD, Path(root) / arches)
            with patch.object(subprocess, "check_output", return_value="arm64 x86_64"):
                with self.assertRaisesRegex(ValueError, "签名"):
                    kit.check_archive(archive, VERSION, BUILD, Path(root) / "unsigned")
