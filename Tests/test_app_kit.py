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
            CFBundleVersion=BUILD, CodexTeamVersion=VERSION, LSMinimumSystemVersion="14.0",
            NSBonjourServices=["_codexteam._tcp"], NSLocalNetworkUsageDescription="查找可信设备")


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
        for key in INFO.keys() - {"NSLocalNetworkUsageDescription"}:
            with self.subTest(field=key), self.assertRaisesRegex(ValueError, key):
                kit.check_version(dict(INFO, **{key: "different"}), VERSION, BUILD)
        with self.assertRaisesRegex(ValueError, "CodexTeamVersion"):
            kit.check_version(INFO, "0.9.0-alpha.19", BUILD)

    def test_discovery_declarations(self):
        for key, values in [
            ("NSBonjourServices", [None, [], "_codexteam._tcp", ["_codexteam._tcp", "_other._tcp"]]),
            ("NSLocalNetworkUsageDescription", [None, False, "", "  \n", ["description"]]),
        ]:
            for value in values:
                info = INFO.copy()
                if value is None:
                    del info[key]
                else:
                    info[key] = value
                with self.subTest(key=key, value=value), self.assertRaisesRegex(ValueError, key):
                    kit.check_version(info, VERSION, BUILD)

    def test_extracted_tree_matches_archive(self):
        with tempfile.TemporaryDirectory() as root:
            folder = Path(root) / "output"
            data = b"x" * (128 * 1024) + b"y"
            with ZipFile(Path(root) / "mock.zip", "w") as package:
                for name in kit.FILES:
                    path = folder / name
                    path.parent.mkdir(parents=True, exist_ok=True)
                    path.write_bytes(data)
                    package.writestr(name, data)
                kit.check_extraction(package, folder)
                binary = folder / kit.BINARY
                for changed in [data[:-1], data + b"z", data[:-1] + b"z"]:
                    binary.write_bytes(changed)
                    with self.assertRaisesRegex(ValueError, "内容"):
                        kit.check_extraction(package, folder)
                binary.unlink()
                with self.assertRaisesRegex(ValueError, "缺少"):
                    kit.check_extraction(package, folder)
                binary.symlink_to(folder / kit.PLIST)
                with self.assertRaisesRegex(ValueError, "非普通"):
                    kit.check_extraction(package, folder)
                binary.unlink()
                binary.write_bytes(data)
                (folder / "private-name").touch()
                with self.assertRaisesRegex(ValueError, "多余") as error:
                    kit.check_extraction(package, folder)
                self.assertNotIn("private-name", str(error.exception))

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
