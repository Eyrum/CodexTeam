import json
import unittest

from mcp_versions import decode_reply, decode_status, status_text


class VersionStatusTests(unittest.TestCase):
    def setUp(self):
        self.info = dict(online=False, trusted=False, local=dict(version="old", build="69"))

    def test_legacy_and_current(self):
        self.assertEqual(decode_status(json.dumps(self.info), "old"), self.info)
        self.info["mcp"] = dict(version="new", build="72", state="different")
        self.assertEqual(decode_status(json.dumps(self.info), "new"), self.info)
        with self.assertRaises(ValueError):
            decode_status(json.dumps(self.info), "old")

    def test_ambiguous_or_mistyped_status(self):
        raw = json.dumps(self.info)
        for text in (raw.replace('"69"', '"70", "build":"69"'),
                     raw.replace('"online"', '"online":true,"online"'),
                     raw.replace("false", "0"), raw.replace("false", "null")):
            with self.subTest(text=text), self.assertRaises(ValueError):
                decode_status(text, "old")
        for build in (69, True, "٦٩", "+69", "69 ", "0", "069", "9" * 20):
            self.info["local"]["build"] = build
            with self.subTest(build=build), self.assertRaises(ValueError):
                decode_status(json.dumps(self.info), "old")

    def test_json_rpc_reply_is_bound_to_request(self):
        result = dict(serverInfo=dict(version="private"))
        valid = dict(jsonrpc="2.0", id=1, result=result)
        raw = json.dumps(valid)
        self.assertEqual(decode_reply(raw.encode(), 1), result)
        invalid = [json.dumps(dict(valid, **change)) for change in (
            dict(jsonrpc="1.0"), dict(id=True), dict(id=1.0), dict(id=2),
            dict(error=None), dict(result=[]),
        )]
        invalid.extend((raw.replace('"id": 1', '"id": 2, "id": 1'),
                        raw.replace('"version":', '"version": NaN, "version":')))
        for reply in invalid:
            with self.subTest(reply=reply), self.assertRaises(ValueError) as error:
                decode_reply(reply, 1)
            self.assertNotIn("private", str(error.exception))

    def test_single_text_only(self):
        item = dict(type="text", text="private")
        self.assertEqual(status_text(dict(content=[item], isError=True), True), "private")
        for content in ([], [item, item], [dict(item, type="image")], [None]):
            with self.assertRaises(ValueError) as error:
                status_text(dict(content=content, isError=False), False)
            self.assertNotIn("private", str(error.exception))
