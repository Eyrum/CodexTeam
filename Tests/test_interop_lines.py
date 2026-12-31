import os
from types import SimpleNamespace
import tempfile
import threading
import time
import unittest

from Tests.progress_interop import expect, read_line


class InteropLineTests(unittest.TestCase):
    def test_partial_line_times_out_while_writer_is_open(self):
        reader, writer = os.pipe()
        with os.fdopen(reader, "rb", buffering=0) as source, os.fdopen(writer, "wb", buffering=0) as sink:
            sink.write(b"private")
            # Bound a regression even if the implementation blocks in readline.
            timer = threading.Timer(2, sink.close)
            timer.start()
            try:
                with self.assertRaisesRegex(RuntimeError, "^MCP 回执超时$"):
                    read_line(source, time.monotonic() + 0.05, "MCP 回执")
            finally:
                timer.cancel()
                timer.join()

    def test_multiple_lines_and_incomplete_final_marker(self):
        reader, writer = os.pipe()
        with os.fdopen(reader, "rb", buffering=0) as source:
            with os.fdopen(writer, "wb") as sink:
                sink.write("startup\nLISTEN 2345\n已配对\nLISTEN private".encode())
            proc = SimpleNamespace(stdout=source)
            self.assertEqual(expect(proc, "LISTEN "), "LISTEN 2345\n")
            self.assertEqual(expect(proc, "已配对"), "已配对\n")
            with self.assertRaisesRegex(RuntimeError, "未完整返回") as caught:
                expect(proc, "LISTEN ")
            self.assertNotIn("private", str(caught.exception))

    def test_line_limit_and_expired_deadline(self):
        with tempfile.TemporaryFile(buffering=0) as source:
            source.write(b"x" * 16383 + b"\n" + b"y" * 16384 + b"\n")
            source.seek(0)
            with self.assertRaisesRegex(RuntimeError, "超时"):
                read_line(source, time.monotonic() - 1, "fixture")
            self.assertEqual(len(read_line(source, time.monotonic() + 5, "fixture")), 16384)
            with self.assertRaisesRegex(RuntimeError, "超过"):
                read_line(source, time.monotonic() + 5, "fixture")
