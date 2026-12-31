from contextlib import redirect_stderr, redirect_stdout
from io import StringIO
from pathlib import Path
import tempfile
import unittest

from Tests import check_field


class FieldChecklistTests(unittest.TestCase):
    def setUp(self):
        # Read the actual table so a template change cannot silently drop a check.
        source = Path(__file__).with_name("TeamReceipt.swift").read_text()
        table = source[source.index("| 现场项目"):].split('"""', 1)[0]
        self.blank = ("# Codex Team 现场核对清单\n验收程序 test（构建 72） · 日期 ____ · "
                      "项目代号 ____ · 复核人代号 ____\n" + table)
        self.complete = self.blank.replace("____", "private-1").replace("| 待验 | |", "| 通过 | private-2 |")

    def test_blank_complete_and_failure(self):
        issues = check_field.audit(self.blank)
        self.assertEqual(len(issues), 14)
        self.assertEqual(check_field.audit(self.complete), [])
        failed = self.complete.replace("| 通过 | private-2 |", "| 失败 | ____ |", 1)
        self.assertEqual(check_field.audit(failed), ["物理设备 · 失败", "物理设备缺记录号"])

    def test_requirements_stay_with_their_original_items(self):
        for name, original in check_field.ITEMS.items():
            with self.subTest(item=name):
                for replacement in ("private-note", original.split("、")[0], check_field.ITEMS["升级"]
                                    if name != "升级" else check_field.ITEMS["回退"]):
                    sheet = self.complete.replace(original, replacement)
                    self.assertEqual(check_field.audit(sheet), [name + " · 核对内容与模板不符"])
                self.assertEqual(check_field.audit(self.complete.replace(original, "")), [name + "缺核对内容"])
                self.assertEqual(check_field.audit(self.complete.replace(original, "  " + original + "  ")), [])

    def test_missing_duplicate_and_unknown(self):
        row = next(line for line in self.complete.splitlines() if "| 回退 |" in line)
        self.assertEqual(check_field.audit(self.complete.replace(row + "\n", "")), ["回退缺行"])
        self.assertEqual(check_field.audit(self.complete.replace(row, row + "\n" + row)), ["回退重复"])
        for text in (self.complete * 2, self.complete.replace("回退", "private"),
                     self.complete.replace("记录号", "private"), self.complete + "\n回退 | 失败 | private |", self.complete + "\n| private |"):
            with self.assertRaises(ValueError):
                check_field.audit(text)

    def test_private_input_and_read_only(self):
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder) / "private.md"
            link = path.with_name("private-link")
            link.symlink_to(path)
            for data, code in [(self.complete.encode("utf-8-sig"), 0),
                               (self.complete.replace("撤销后拒绝新请求", "private-note").encode(), 1),
                               (self.complete.replace("通过", "private-result").encode(), 1),
                               (self.complete.replace("private-2", "").encode(), 1),
                               (b"private-invalid", 2), (b"\xff", 2), (b"x" * (check_field.LIMIT + 1), 2)]:
                path.write_bytes(data)
                stamp = path.stat().st_mtime_ns
                with redirect_stdout(StringIO()) as out, redirect_stderr(StringIO()) as err:
                    self.assertEqual(check_field.main([str(path)]), code)
                    self.assertEqual(check_field.main([str(link)]), 2)
                self.assertNotIn("private", out.getvalue() + err.getvalue())
                self.assertEqual(path.read_bytes(), data)
                self.assertEqual(path.stat().st_mtime_ns, stamp)

    def lan_sheet(self, roles, responders, code=None):
        n = roles - 1
        summary = (f"多机局域网 · {roles} 份角色记录一致 · 启动会话 {roles} · 请当面核实设备与各端结果\n"
                   f"模拟单回执前后 {n-1}/{n} → {n}/{n} · 成员 {n} 退出后保留 {n-1} 条连接\n"
                   f"验收回执中断期间 · 成员 {responders} 的响应记录与协调者一致\n")
        if code:
            summary += f"演练核对码 {code}\n"
        return self.complete.replace("| 现场项目", summary + "| 现场项目")

    def check_lan_cli(self, text, expected, *args):
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder) / "private.md"
            path.write_text(text, encoding="utf-8")
            with redirect_stdout(StringIO()) as out, redirect_stderr(StringIO()) as err:
                if expected == 2:
                    with self.assertRaises(SystemExit) as error:
                        check_field.main([str(path), *args])
                    self.assertEqual(error.exception.code, 2)
                else:
                    self.assertEqual(check_field.main([str(path), *args]), expected)
            output = out.getvalue() + err.getvalue()
            self.assertNotIn("private", output)
            self.assertNotIn(folder, output)
            self.assertNotRegex(output, r"[a-fA-F0-9]{32}")
            for value in args:
                if value.startswith("lan1-"):
                    self.assertNotIn(value, output)
            self.assertEqual(path.read_text(encoding="utf-8"), text)

    def test_lan_code_checks_build_and_whole_summary(self):
        for roles, responders in [(3, "2"), (4, "1、2"), (5, "1、2、4")]:
            with self.subTest(roles=roles):
                code = f"lan1-72-{roles}-" + "ab09" * 8
                sheet = self.lan_sheet(roles, responders, code)
                args = ("--expect-lan-code", code)
                self.check_lan_cli(sheet, 0, *args)
                self.check_lan_cli(sheet, 0, *args, "--expect-build", "72", "--expect-lan-roles", str(roles))
                wrong_roles = self.lan_sheet(4, "1、2", code) if roles == 3 else self.lan_sheet(3, "2", code)
                self.check_lan_cli(wrong_roles, 1, *args)
                self.check_lan_cli(sheet.replace("构建 72", "构建 71"), 1, *args)
                for part in ("多机局域网", "模拟单回执前后", "响应记录"):
                    self.check_lan_cli(sheet.replace(part, "private"), 1, *args)

    def test_lan_code_rejects_wrong_round_or_misplaced_copy(self):
        code = "lan1-72-3-" + "a" * 32
        other = "lan1-72-3-" + "b" * 32
        legacy = self.lan_sheet(3, "2")
        sheet = self.lan_sheet(3, "2", code)
        line = f"演练核对码 {code}"
        self.check_lan_cli(legacy, 0, "--expect-lan-roles", "3", "--expect-build", "72")
        for index, text in enumerate((legacy, sheet.replace(code, other), sheet + "\n" + line,
                                      f"演练核对码 {other}\n" + sheet, legacy + "\n" + line,
                                      sheet.replace(line, "private\n" + line),
                                      sheet.replace("通过", "待验", 1))):
            with self.subTest(index=index):
                self.check_lan_cli(text, 1, "--expect-lan-code", code)

    def test_lan_code_invalid_or_conflicting_args(self):
        code = "lan1-72-3-" + "a" * 32
        sheet = self.lan_sheet(3, "2", code)
        for value in ("private-code", code[:-1], code + "0", code.replace("a" * 32, "A" * 32),
                      code.replace("-3-", "-6-"), code.replace("72", "072"), code.replace("72", "７２")):
            self.check_lan_cli(sheet, 2, "--expect-lan-code", value)
        for extra in (("--expect-lan-code", code), ("--expect-build", "73"), ("--expect-lan-roles", "4")):
            self.check_lan_cli(sheet, 2, "--expect-lan-code", code, *extra)

    def test_lan_roles_and_recovery(self):
        for roles, responders in [(3, "2"), (4, "1、2"), (5, "1、2、4")]:
            sheet = self.lan_sheet(roles, responders)
            self.assertEqual(check_field.audit(sheet, lan_roles=roles), [])
            self.assertTrue(check_field.audit(sheet, lan_roles=4 if roles == 3 else 3))
            mixed = sheet.replace("| 现场项目", "模拟单回执前后 private\n| 现场项目")
            self.assertTrue(check_field.audit(mixed, lan_roles=roles))
            for part in ("启动会话", "退出后保留", "回执前后", "响应记录"):
                self.assertTrue(check_field.audit(sheet.replace(part, "private"), lan_roles=roles))

    def test_lan_summary_is_unique_in_entire_sheet(self):
        sheet = self.lan_sheet(3, "2")
        for extra in ("本机回环", "多机局域网", "同机 Bonjour", "模拟单回执前后", "验收回执中断期间"):
            for mixed in (extra + "\n" + sheet, sheet + "\n" + extra):
                with self.subTest(extra=extra):
                    self.assertTrue(check_field.audit(mixed, lan_roles=3))
        summary = sheet.splitlines()[2:5]
        self.assertTrue(check_field.audit(self.complete + "\n" + "\n".join(summary), lan_roles=3))

    def test_build_and_role_baselines(self):
        sheet = self.lan_sheet(3, "2")
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder) / "private.md"
            path.write_text(sheet)
            args = [str(path), "--expect-lan-roles", "3", "--expect-build"]
            for value, code in [("72", 0), ("7", 1), ("720", 1)]:
                with redirect_stdout(StringIO()) as out:
                    self.assertEqual(check_field.main(args + [value]), code)
                self.assertNotIn("private", out.getvalue())
                self.assertEqual("构建号与预期不符" in out.getvalue(), code == 1)
                self.assertEqual("11 项均填写通过" in out.getvalue(), code == 0)
            for values in [["72", "--expect-build", "72"], ["072"], ["0"], ["７２"], ["private"]]:
                with redirect_stderr(StringIO()) as err, self.assertRaises(SystemExit) as error:
                    check_field.main(args + values)
                self.assertEqual(error.exception.code, 2)
                self.assertNotIn("private", err.getvalue())
        with self.assertRaises(ValueError):
            check_field.audit(sheet.replace("test", "test（构建 71）"), expected_build="72")

    def test_lan_roles_cannot_be_overridden(self):
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder) / "sheet.md"
            path.write_text(self.lan_sheet(3, "2"))
            with redirect_stderr(StringIO()), redirect_stdout(StringIO()), self.assertRaises(SystemExit) as error:
                check_field.main([str(path), "--expect-lan-roles", "4", "--expect-lan-roles", "3"])
            self.assertEqual(error.exception.code, 2)

    def test_lan_cli_rejects_local_or_mixed_summaries(self):
        sheet = self.lan_sheet(3, "2")
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder) / "private.md"
            for text, expected in [(sheet, 0), (self.complete, 1),
                                   (sheet.replace("多机局域网", "本机回环"), 1),
                                   (sheet.replace("多机局域网", "同机 Bonjour"), 1),
                                   (sheet.replace("多机局域网", "未载入多人记录\n多机局域网"), 1)]:
                path.write_text(text)
                with redirect_stdout(StringIO()) as out:
                    self.assertEqual(check_field.main([str(path), "--expect-lan-roles", "3"]), expected)
                self.assertNotIn("private", out.getvalue())
                self.assertIn("未读取原始角色记录", out.getvalue())
                self.assertEqual("11 项均填写通过" in out.getvalue(), expected == 0)
