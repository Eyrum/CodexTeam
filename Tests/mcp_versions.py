"""Hold an MCP process open across two builds and an application restart."""
import argparse
import base64
from contextlib import contextmanager
import json
import os
from pathlib import Path
import time
import subprocess
import tempfile

from progress_interop import APP, expect, read_line


@contextmanager
def process(binary, mode, folder):
    env = dict(PATH="/usr/bin:/bin", HOME=str(folder), CODEX_HOME=str(folder),
               TEAM_BOX=str(folder / "inbox"))
    if mode == "--loopback":
        env["TEAM_TEST_KEY"] = base64.b64encode(os.urandom(32)).decode()
    with subprocess.Popen([binary, mode], cwd=folder, env=env, bufsize=0,
                          stdin=subprocess.PIPE, stdout=subprocess.PIPE) as proc:
        try:
            if mode == "--loopback":
                expect(proc, "LISTEN ")
            yield proc
        finally:
            if proc.poll() is None:
                proc.terminate()
                try:
                    proc.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    proc.kill()


@contextmanager
def client(binary, folder):
    with process(binary, "--mcp", folder) as tool:
        request_id = 0

        def send(method, params):
            nonlocal request_id
            request_id += 1
            request = dict(jsonrpc="2.0", id=request_id, method=method, params=params)
            tool.stdin.write((json.dumps(request) + "\n").encode())
            raw = read_line(tool.stdout, time.monotonic() + 15, "MCP 回执")
            return decode_reply(raw, request_id)

        server = send("initialize", dict(protocolVersion="2025-06-18")).get("serverInfo")
        version = server.get("version") if isinstance(server, dict) else None
        if not isinstance(version, str) or not version.strip():
            raise ValueError("MCP 初始化回执缺少版本")

        def status(stopped=False):
            result = send("tools/call", dict(name="connection_status", arguments={}))
            text = status_text(result, stopped)
            assert str(folder) not in text
            if stopped:
                assert "请启动 Codex Team" in text and version in text
                assert not list((folder / "inbox").glob("*.request"))
                return
            return decode_status(text, version)

        yield status


def status_text(result, stopped):
    content = result.get("content") if isinstance(result, dict) else None
    if (not isinstance(content, list) or len(content) != 1 or not isinstance(content[0], dict)
            or content[0].get("type") != "text" or result.get("isError") is not stopped
            or not isinstance(content[0].get("text"), str) or not content[0]["text"].strip()):
        raise ValueError("MCP 状态回执格式异常")
    return content[0]["text"]


def decode_json(raw, label):
    def unique(pairs):
        fields = dict(pairs)
        if len(fields) != len(pairs):
            raise ValueError("重复字段")
        return fields

    def invalid_constant(value):
        raise ValueError("JSON 常量无效")

    try:
        return json.loads(raw, object_pairs_hook=unique, parse_constant=invalid_constant)
    except (ValueError, RecursionError):
        raise ValueError(f"{label} JSON 无效或有重复字段") from None


def decode_reply(raw, request_id):
    reply = decode_json(raw, "MCP 回执")
    if (not isinstance(reply, dict) or reply.get("jsonrpc") != "2.0"
            or type(reply.get("id")) is not int or reply["id"] != request_id
            or "error" in reply or not isinstance(reply.get("result"), dict)):
        raise ValueError("MCP JSON-RPC 回执格式或编号异常")
    return reply["result"]


def decode_status(text, version):
    info = decode_json(text, "MCP 状态")
    if (not isinstance(info, dict) or info.get("online") is not False
            or info.get("trusted") is not False or "remote" in info):
        raise ValueError("MCP 未确认应用离线且未配对")
    for key in ("local", "mcp"):
        if key == "mcp" and key not in info:  # Older tools omit their own version.
            continue
        node = info.get(key)
        build = node.get("build") if isinstance(node, dict) else None
        if (not isinstance(build, str) or not build.isascii() or not build.isdecimal()
                or build.startswith("0") or len(build) > 19 or not isinstance(node.get("version"), str)
                or not node["version"].strip() or (key == "mcp" and node["version"] != version)):
            raise ValueError(f"MCP 状态中的 {key} 版本或构建号异常")
    return info


def check(previous):
    with tempfile.TemporaryDirectory() as directory:
        folder = Path(directory)
        with client(APP, folder) as current:
            with process(previous, "--loopback", folder):
                first = current()
                old = first["local"]
                assert first["mcp"]["state"] == "different" and "MCP 路径" in first["mcp"]["hint"]
                print("PASS new MCP · older app", old["version"], old["build"])
            current(stopped=True)
            with process(APP, "--loopback", folder):
                second = current()
                new = second["local"]
                assert int(new["build"]) > int(old["build"])
                assert second["mcp"] == dict(state="matched", version=new["version"], build=new["build"])
                assert first["mcp"]["build"] == new["build"]
                with client(previous, folder) as legacy:
                    reply = legacy()
                    assert reply["local"] == new
                    if int(old["build"]) < 53:
                        assert "mcp" not in reply
                    else:
                        assert reply["mcp"]["state"] == "different" and reply["mcp"]["build"] == old["build"]
                assert current() == second
                print("PASS older MCP · new app", new["version"], new["build"])
            with process(previous, "--loopback", folder):
                assert current() == first
                print("PASS persistent MCP · different → stopped → matched → different")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description="用已核实的旧版应用与本版进行隔离的 MCP 版本检查")
    parser.add_argument("previous", type=Path)
    args = parser.parse_args()
    previous = args.previous.resolve()
    if previous.is_dir():
        previous = previous / "Contents/MacOS/CodexTeam"
    if not __debug__ or not previous.is_file() or previous.samefile(APP):
        parser.error("请提供另一份旧应用，并启用 Python 断言")
    check(previous)
