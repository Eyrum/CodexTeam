from pathlib import Path
from concurrent.futures import ThreadPoolExecutor
import argparse
import plistlib
import sqlite3
import subprocess as sp, tempfile, os, base64, json, time, sys, select, shutil
if not __debug__:
    sys.exit("本机验收需要启用 Python 断言")

offline_only = "--offline" in sys.argv[1:]
legacy_names = {"TEAM_LEGACY": "012", "TEAM_V020": "020", "TEAM_V041": "041", "TEAM_V070": "29"}
if offline_only or any(arg.split("=", 1)[0] == "--compat-dir" for arg in sys.argv[1:]):
    parser = argparse.ArgumentParser(description="在临时收件箱核对 MCP，不执行登录探针或模型", allow_abbrev=False)
    parser.add_argument("--offline", action="store_true", required=True)
    parser.add_argument("--compat-dir", type=Path, help="存放已核实测试可执行文件 012、020、041、29 的目录")
    args = parser.parse_args()
    legacy = {}
    if args.compat_dir is not None:
        for label, name in legacy_names.items():
            executable = args.compat_dir / name
            if not executable.is_file() or not os.access(executable, os.X_OK):
                parser.error(f"缺少可执行的兼容测试版本 {name}")
            legacy[label] = str(executable.resolve(strict=True))
else:
    legacy = {label: os.environ.get(label) for label in legacy_names}

app = str((Path(__file__).resolve().parent / "Codex Team.app/Contents/MacOS/CodexTeam").resolve())
key = base64.b64encode(os.urandom(32)).decode()
procs = []
def node(name, port=None, allow=True, secret=key, topic=None, executable=app):
    env = dict(os.environ, TEAM_BOX=str(root/name),TEAM_TEST_KEY=secret,TEAM_TEST_ALLOW=str(int(allow)))
    if port: env["TEAM_PORT"]=port
    if topic:
        env["TEAM_TEST_TOPIC"] = topic
    else:
        env.pop("TEAM_TEST_TOPIC", None)
    p=sp.Popen([executable,"--loopback"],env=env,stdout=sp.PIPE,bufsize=0,cwd=root)
    procs.append(p)
    return p
def expect(p, s, seconds=10):
    limit=time.time()+seconds
    while time.time()<limit and select.select([p.stdout],[],[],max(0,limit-time.time()))[0]:
        line=p.stdout.readline().decode().strip()
        if not line: break
        print(line,flush=True)
        if s in line: return line
    raise RuntimeError((s,p.poll()))
def call(name,tool,text=None,**fields):
    if text is not None:
        fields["text"]=text
    seq=[("initialize",{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"probe","version":"1"}}),("tools/list",{}),("tools/call",{"name":tool,"arguments":fields})]
    req=''.join(json.dumps(dict(jsonrpc='2.0',id=i+1,method=m,params=v))+'\n' for i,(m,v) in enumerate(seq))
    raw=sp.check_output([app,"--mcp"],input=req,text=True,cwd=root,env=dict(os.environ,TEAM_BOX=str(root/name)),timeout=145)
    handshake,tools,result=[json.loads(x)['result'] for x in raw.splitlines()]
    assert {x["name"] for x in tools["tools"]} == {"connection_status","team_ask","task_delegate","context_publish","conversation_history","receipt_recover","dev_submit","dev_list","dev_sync_status","dev_status","dev_claim","dev_progress","dev_report","dev_block","dev_clarify","dev_answer","dev_request_help","dev_request_changes","dev_respond_review"}
    if tool == "dev_sync_status":
        schema = next(x["inputSchema"] for x in tools["tools"] if x["name"] == tool)
        assert set(schema["required"]) == {"projectId","conversationId"}
        assert set(schema["properties"]) == {"projectId","conversationId","roundId"}
        assert schema["properties"]["roundId"]["format"] == "uuid"
        assert not schema["additionalProperties"]
    if tool in ("dev_clarify","dev_answer","dev_request_help"):
        schema = next(x["inputSchema"] for x in tools["tools"] if x["name"] == tool)
        assert set(schema["required"]) == set(schema["properties"]) == {"projectId","conversationId","taskId","questionId","text"}
        assert schema["properties"]["questionId"]["format"] == "uuid" and not schema["additionalProperties"]
    if tool in ("dev_request_changes","dev_respond_review"):
        schema = next(x["inputSchema"] for x in tools["tools"] if x["name"] == tool)
        required = {"projectId","conversationId","taskId","reviewId","reviewedSHA","text"}
        assert set(schema["required"]) == required and not schema["additionalProperties"]
        assert set(schema["properties"]) == required | ({"headSHA","tests"} if tool == "dev_respond_review" else set())
        assert schema["properties"]["reviewId"]["format"] == "uuid"
    if tool == "dev_list":
        schema = next(x["inputSchema"] for x in tools["tools"] if x["name"] == tool)
        assert schema["required"] == ["projectId", "conversationId"]
        assert set(schema["properties"]["filter"]["enum"]) == {"all", "attention", "sync", "closed"}
    print(name,tool,result,flush=True)
    return result
def sender(name,tool,problem,expected):
    env=dict(os.environ,TEAM_BOX=str(root/name))
    for k in ("OPENAI_API_KEY","CODEX_API_KEY","OPENAI_BASE_URL"): env.pop(k,None)
    args=[shutil.which("codex"),"--no-daemon","-a","never","exec","--ignore-user-config","--ephemeral","--skip-git-repo-check","-s","read-only","--disable","shell_tool","--disable","computer_use","--disable","apps","--disable","plugins","--disable","multi_agent","-c",'web_search="disabled"',"-c",'model_reasoning_effort="low"',"-c",'mcp_servers.team={command='+json.dumps(app,ensure_ascii=False)+',args=["--mcp"],env_vars=["TEAM_BOX"],tool_timeout_sec=140,tools={'+tool+'={approval_mode="approve"}},enabled_tools=["'+tool+'"],required=true}',"--json","-"]
    q='这是本机自测。仅调用 team 的 '+tool+' 一次，text 为「'+problem+'」。必须实际调用工具，不能自己计算。将工具返回的结果原样作为最终答复。'
    res=sp.run(args,input=q,text=True,env=env,cwd=root,capture_output=True,timeout=180)
    items = [event["item"] for event in map(json.loads,res.stdout.splitlines()) if event["type"]=="item.completed"]
    assert any(item.get("tool")==tool and item.get("status")=="completed" for item in items), "MCP 未完成"
    print(name, tool, "completed", expected,flush=True)
    assert res.returncode==0 and tool in res.stdout and expected in res.stdout
    assert any(item.get("text","").strip()==expected for item in items)

def project_check(tid):
    repo=root/"demo"
    repo.mkdir()
    sp.run(["git","init","-q"],cwd=repo,check=True)
    for name,owner in [("origin","fixture-bob"),("upstream","fixture-org")]:
        sp.run(["git","remote","add",name,"https://github.com/"+owner+"/demo.git"],cwd=repo,check=True)
    (repo/"labels.py").write_text("def normalize(name):\n    return name\n")
    (repo/"test_labels.py").write_text('from labels import normalize\nassert normalize("  abc  ") == "abc"\nassert normalize("a b") == "a b"\nprint("LABEL-CHECK-PASS")\n')
    original_test=(repo/"test_labels.py").read_bytes()
    assert sp.run(["python3","-B","test_labels.py"],cwd=repo,stderr=sp.DEVNULL).returncode!=0
    env=dict(os.environ,TEAM_BOX=str(root/"b"))
    for k in ("OPENAI_API_KEY","CODEX_API_KEY","OPENAI_BASE_URL","GITHUB_TOKEN","GH_TOKEN"): env.pop(k,None)
    config='mcp_servers.team={command='+json.dumps(app,ensure_ascii=False)+',args=["--mcp"],env_vars=["TEAM_BOX"],tool_timeout_sec=30,tools={dev_claim={approval_mode="approve"},dev_block={approval_mode="approve"}},enabled_tools=["dev_claim","dev_block"],required=true}'
    args=[shutil.which("codex"),"--no-daemon","-a","never","exec","--ignore-user-config","--ephemeral","-s","workspace-write","--disable","computer_use","--disable","apps","--disable","plugins","--disable","multi_agent","-c",'web_search="disabled"',"-c",'model_reasoning_effort="low"',"-c",config,"--json","-"]
    prompt=f"""仅做临时目录内合成项目的集成测试。使用 git remote -v 核对模拟上游 fixture-org/demo、模拟 fork fixture-bob/demo，不能联网访问 git、不能推送或发布 PR。调用 team.dev_claim 一次，参数 projectId=fixture conversationId=login repository=fixture-org/demo taskId={tid}。获该开发单后只在当前目录阅读 labels.py、test_labels.py，按开发单要求修改 labels.py 并执行 python3 -B test_labels.py，不要读其他文件。最后调用 team.dev_block，带同一 projectId conversationId taskId，text 为实际测试结果和合成项目禁止发布的原因。"""
    run=sp.run(args,env=env,cwd=repo,input=prompt,capture_output=True,text=True,timeout=165)
    items=[e["item"] for e in map(json.loads,run.stdout.splitlines()) if e["type"]=="item.completed"]
    for item in items: print(item["type"],item.get("tool",""),item.get("status",""),flush=True)
    assert run.returncode==0
    assert [x.get("tool") for x in items if x.get("type")=="mcp_tool_call" and x.get("status")=="completed"]==["dev_claim","dev_block"]
    assert any("LABEL-CHECK-PASS" in x.get("aggregated_output","") for x in items)
    assert (repo/"test_labels.py").read_bytes()==original_test
    sp.run(["python3","-B","test_labels.py"],cwd=repo,check=True)

def check_inbox_owner(status, offline):
    # Race two copies on a fresh directory. A third copy uses a different
    # inbox and must stay available throughout the failed launches.
    def launched(proc):
        if not select.select([proc.stdout], [], [], 12)[0]:
            raise RuntimeError("收件箱启动检查超时")
        line = proc.stdout.readline().decode()
        if line.startswith("LISTEN "):
            return True
        assert "另一份 Codex Team 或历史备份与还原工具" in line and str(root) not in line
        assert proc.wait(timeout=5) == 1
        return False

    box = root / "contest"
    contenders = [node("contest"), node("contest")]
    owners = [proc for proc in contenders if launched(proc)]
    assert len(owners) == 1
    first = owners[0]
    (root / "alias").symlink_to(box, target_is_directory=True)
    marker = box / "untouched"
    marker.write_bytes(b"fixture")
    assert not launched(node("alias"))
    with ThreadPoolExecutor(max_workers=4) as pool:
        results = list(pool.map(status, ["contest", "alias", "a"] * 6))
    assert results == [offline] * 18 and first.poll() is None
    assert marker.read_bytes() == b"fixture"
    print("PASS inbox race · one owner, alias refused, independent inbox, 18 concurrent client queries", flush=True)

    first.kill()
    first.wait(timeout=5)
    successor = node("contest")
    assert launched(successor) and status("contest") == offline
    assert marker.read_bytes() == b"fixture"
    successor.terminate()
    successor.wait(timeout=5)
    last = node("contest")
    assert launched(last) and status("contest") == offline
    box.rename(root / "moved")
    box.mkdir()
    expect(last, "收件箱目录已变化")
    assert not launched(node("moved"))
    stopped = call("moved", "connection_status")
    assert stopped["isError"] and "本机应用未响应" in stopped["content"][0]["text"]
    replacement = node("contest")
    assert launched(replacement) and status("contest") == offline
    assert status("a") == offline and (root / "moved/untouched").read_bytes() == b"fixture"
    for proc in (last, replacement):
        proc.terminate()
        proc.wait(timeout=5)
    print("PASS inbox takeover · SIGKILL, SIGTERM, moved directory and replacement", flush=True)


with tempfile.TemporaryDirectory() as temp:
    root=Path(temp)
    try:
        if not offline_only:
            print(sp.check_output([app,"--probe"],text=True),flush=True)
        a=node("a")
        port=expect(a,"LISTEN ").split()[-1]
        def status(side):
            info = call(side, "connection_status")
            assert not info["isError"]
            return json.loads(info["content"][0]["text"])
        offline = status("a")
        assert set(offline) == {"local", "online", "trusted", "mcp"} and not offline["online"] and not offline["trusted"]
        bundle = plistlib.loads((Path(app).parents[1]/"Info.plist").read_bytes())
        assert offline["local"]["version"].split("-")[0] == bundle["CFBundleShortVersionString"]
        assert offline["local"]["build"] == bundle["CFBundleVersion"]
        assert offline["local"]["version"] == bundle["CodexTeamVersion"]
        assert offline["mcp"] == dict(version=bundle["CodexTeamVersion"], build=bundle["CFBundleVersion"], state="matched")
        print("PASS running app", bundle["CodexTeamVersion"], bundle["CFBundleVersion"], flush=True)
        check_inbox_owner(status, offline)
        assert call("a", "connection_status", text="invalid")["isError"]
        assert call("a", "dev_sync_status", projectId="fixture", conversationId="login")["isError"]
        bad=node("bad",port,False,base64.b64encode(os.urandom(32)).decode())
        time.sleep(1.5)
        assert not select.select([a.stdout],[],[],0)[0]
        bad.terminate(); bad.wait()
        print('wrong key not paired',flush=True)
        b=node("b",port,False)
        expect(a,"已配对"); expect(b,"已配对")
        for side in ("a", "b"):
            info = status(side)
            assert info["online"] and not info["trusted"] and info["remote"] == info["local"] == offline["local"]
            assert info["mcp"] == offline["mcp"]
        assert call('a','team_ask','TEST')['isError']
        b.terminate(); b.wait(); time.sleep(.7)
        assert status("a") == offline
        a.terminate(); a.wait()
        a=node("a")
        port=expect(a,"LISTEN ").split()[-1]
        b=node("b",port)
        expect(a,'已配对');expect(b,'已配对')
        if '--real' in sys.argv:
            sender("a","team_ask","只返回 AX- 后接 23 乘 17 的十进制结果。","AX-391")
            expect(b,"接单 · ask");expect(b,"本机结果 · AX-391")
            sender("b","task_delegate","请计算 37 × 19，只返回 TEAM- 加上计算结果。","TEAM-703")
            expect(a,"接单 · delegate");expect(a,"本机结果 · TEAM-703")
        def close_pair():
            for proc in [a,b]:
                proc.terminate()
                proc.wait()

        def connect(topic,secret=key,legacy=None,guest_topic=None):
            host=node("a",secret=secret,topic=topic)
            port=expect(host,"LISTEN ").split()[-1]
            guest=node("b",port,secret=secret,topic=guest_topic or topic,executable=legacy or app)
            expect(host,"已配对")
            expect(guest,"已配对")
            return host, guest

        def scoped(name, tool, text=None, topic="login", **refs):
            return call(name,tool,text,projectId="fixture",conversationId=topic,**refs)

        def result(response):
            assert not response["isError"], response
            return response["content"][0]["text"]

        close_pair()
        a,b=connect("login", guest_topic="pay")
        assert scoped("a","context_publish","不能跨主题")["isError"]
        assert result(scoped("b","conversation_history",topic="pay"))=="[]"
        close_pair()
        a,b=connect("login")
        assert call("a","dev_sync_status")["isError"]
        assert scoped("a","dev_sync_status",topic="other")["isError"]
        assert scoped("a","dev_sync_status",filter="all")["isError"]
        snapshot = json.loads(result(scoped("a","dev_sync_status")))
        assert scoped("a","dev_sync_status",roundId="bad")["isError"]
        assert json.loads(result(scoped("a","dev_sync_status",roundId="12345678-1234-4567-8000-123456789ABC"))) == snapshot
        assert snapshot == dict(state="invitation",pending=0,conflicts=0,overlap=0,revision=snapshot["revision"])
        assert json.loads(result(scoped("a","dev_sync_status"))) == snapshot
        refused = scoped("a","dev_submit","普通邀请不应发送 MR",repository="codeup:demo/group/project")
        assert refused["isError"] and "codeupMRV1" in refused["content"][0]["text"]
        assert json.loads(result(scoped("a","dev_list")))==json.loads(result(scoped("b","dev_list")))==[]
        assert call("a","task_delegate","缺少主题")["isError"]
        assert scoped("a","context_publish","不应发送",topic="other")["isError"]
        assert scoped("a","team_ask","不应执行",reviewId="00000000-0000-4000-8000-000000000000")["isError"]
        original = "有条件通过，标记 " + os.urandom(5).hex()
        review=result(scoped("a","context_publish",original)).split("=",1)[1].splitlines()[0]
        with ThreadPoolExecutor(max_workers=2) as pool:
            sent=[pool.submit(scoped,side,"context_publish","修订-"+side) for side in ["a","b"]]
            assert len({result(job.result()) for job in sent})==2
        close_pair()
        with sqlite3.connect(root/"a"/"History"/"events.sqlite") as db:
            db.execute("UPDATE e SET p=1 WHERE i=?", (review,))
        a,b=connect("login")
        assert scoped("a","conversation_history",reviewId=review)["isError"]
        assert result(scoped("a","receipt_recover",parentTaskId=review)).startswith("reviewId="+review)
        close_pair()
        a,b=connect("pay")
        assert scoped("b","conversation_history",topic="pay",reviewId=review)["isError"]
        close_pair()
        a,b=connect("login",base64.b64encode(os.urandom(32)).decode())
        assert scoped("b","conversation_history",reviewId=review)["isError"]
        close_pair()
        a,b=connect("login")
        for side in ["a","b"]:
            entries=json.loads(result(scoped(side,"conversation_history",reviewId=review)))
            assert entries[0]["text"]==original
            assert {x["text"] for x in entries}=={original,"修订-a","修订-b"}
        if "--real" in sys.argv:
            reply=result(scoped("b","task_delegate","逐字返回所引用的原评审全文，禁止添加解释或引号。",reviewId=review))
            assert reply.splitlines()[1:]==[original], reply
            task=reply.split("=",1)[1].splitlines()[0]
            for side in ["a","b"]:
                rows=json.loads(result(scoped(side,"conversation_history",parentTaskId=task)))
                assert rows[0]["id"]==task and rows[1]["text"]==original
            close_pair()
            with sqlite3.connect(root/"b"/"History"/"events.sqlite") as db:
                db.execute("DELETE FROM e WHERE i=?", (task+":result",))
                db.execute("UPDATE e SET p=1 WHERE i=?", (task,))
            a,b=connect("login")
            recovered=result(scoped("b","receipt_recover",parentTaskId=task))
            assert recovered==reply
            assert scoped("b","receipt_recover",parentTaskId=task)["isError"]
        repo="org/CodexTeam"
        spec=dict(text="完善绑定按钮",repository=repo)
        def job(name,tool,**kwargs):
            return json.loads(result(scoped(name,tool,**kwargs)))
        def decide(side,task,state):
            with sqlite3.connect(root/side/"History"/"events.sqlite") as db:
                raw=db.execute("SELECT j FROM development WHERE i=?", (task,)).fetchone()[0]
                saved=json.loads(raw)
                assert saved["incoming"] and saved["state"]=="pending"
                saved["state"]=state
                db.execute("UPDATE development SET j=? WHERE i=?", (json.dumps(saved),task))
        assert scoped("a","dev_submit",**spec,command="pwd")["isError"]
        assert scoped("a","dev_submit",**spec,topic="wrong")["isError"]
        request=job("a","dev_submit",**spec)
        tid=request["taskId"]
        assert request["state"]=="pending" and not request["incoming"]
        assert job("a","dev_submit",**spec,taskId=tid)==request
        assert scoped("a","dev_submit","changed",repository=repo,taskId=tid)["isError"]
        inbox=job("b","dev_list")
        assert inbox == [dict(taskId=tid,repository=repo,direction="incoming",state="pending",attention="review_request")]
        assert job("b","dev_list",filter="all")==job("b","dev_list",filter="attention")==inbox
        assert job("a","dev_list",filter="attention")==[]
        assert job("b","dev_list",filter="sync")==job("b","dev_list",filter="closed")==[]
        assert scoped("b","dev_list",filter="typo")["isError"]
        assert scoped("b","dev_list",filter="attention",topic="wrong")["isError"]
        assert scoped("b","dev_status",taskId=tid,filter="all")["isError"]
        assert scoped("b","dev_claim",taskId=tid,repository=repo)["isError"]
        assert scoped("a","dev_claim",taskId=tid,repository=repo)["isError"]
        cross=job("b","dev_submit",**spec)["taskId"]
        close_pair()
        decide("b",tid,"approved")
        decide("a",cross,"rejected")
        a,b=connect("pay")
        assert job("b","dev_list",topic="pay")==[]
        assert scoped("b","dev_status",taskId=tid,topic="pay")["isError"]
        close_pair()
        a,b=connect("login")
        assert job("b","dev_status",taskId=cross)["state"]=="rejected"
        assert job("a","dev_status",taskId=tid)["state"]=="approved"
        assert job("b","dev_list",filter="attention")==[
            dict(taskId=tid,repository=repo,direction="incoming",state="approved",attention="claim")]
        checker = Path(__file__).resolve().parent / "Tests/check_inbox.py"
        audit = sp.check_output([sys.executable,"-B",checker,"fixture","login"],text=True,
                                cwd=root,env=dict(os.environ,TEAM_BOX=str(root/"b")),timeout=45)
        assert "全部 2 · 待我处理 1 · 待同步 0 · 已关闭 0" in audit and "PASS" in audit
        assert "本次脚本 MCP" in audit and "与本机应用一致" in audit
        assert "普通邀请，未启用可信补发" in audit and "双机仍需独立核对" in audit
        assert job("b","dev_sync_status")["revision"] not in audit
        assert tid[:8] in audit and tid not in audit and spec["text"] not in audit
        with ThreadPoolExecutor(max_workers=2) as pool:
            claims=[pool.submit(scoped,"b","dev_claim",taskId=tid,repository=repo) for _ in range(2)]
            answers=[c.result() for c in claims]
            assert sum(not c["isError"] for c in answers)==1
        assert job("b","dev_status",taskId=tid)["state"]=="claimed"
        assert job("b","dev_list",filter="attention")==[]
        assert scoped("b","dev_claim",taskId=tid,repository=repo)["isError"]
        print("PASS concurrent claim · two MCP clients, one successful claim",flush=True)
        for side, tool in [("b","dev_clarify"),("a","dev_answer"),("b","dev_request_help")]:
            assert scoped(side,tool,"fixture",taskId=tid)["isError"]
            refused = scoped(side,tool,"fixture",taskId=tid,questionId=tid)
            assert refused["isError"] and "可信主题" in refused["content"][0]["text"]
        assert "questions" not in job("b","dev_status",taskId=tid)
        report=dict(taskId=tid,prURL="https://github.com/org/CodexTeam/pull/1",headSHA="a"*40,tests="fixture only")
        assert scoped("a","dev_report",**report)["isError"]
        assert job("b","dev_report",**report)["state"]=="submitted"
        assert job("a","dev_status",taskId=tid)["prURL"]==report["prURL"]
        for side, tool in [("a","dev_request_changes"),("b","dev_respond_review")]:
            assert scoped(side,tool,"review",taskId=tid,reviewId=tid)["isError"]
            denied = scoped(side,tool,"review",taskId=tid,reviewId=tid,reviewedSHA=report["headSHA"])
            assert denied["isError"] and "可信主题" in denied["content"][0]["text"]
        assert "prReviews" not in job("b","dev_status",taskId=tid)
        assert "完善绑定按钮" not in result(scoped("a","conversation_history"))
        close_pair()
        a,b=connect("login")
        assert job("a","dev_status",taskId=tid)["headSHA"]==report["headSHA"]
        if "--project" in sys.argv:
            example=job("a","dev_submit",repository="fixture-org/demo",
                        text="修复 labels.py 中 normalize 函数忽略字符串两端空白的缺陷，只改 labels.py，运行 python3 -B test_labels.py。测试环境不发布 PR。")
            task=example["taskId"]
            close_pair()
            decide("b",task,"approved")
            a,b=connect("login")
            project_check(task)
            assert job("a","dev_status",taskId=task)["state"]=="blocked"
        if legacy.get("TEAM_V070"):
            close_pair()
            previous = str(Path(legacy["TEAM_V070"]).resolve())
            a,b=connect("compat",legacy=previous)
            capabilities = status("a")["remote"]["capabilities"]
            assert "codeupMRV1" not in capabilities and "receiptMatchV1" not in capabilities
            reviews = {side: result(scoped(side, "context_publish", "混合版本评审", topic="compat"))
                       for side in ("a", "b")}
            close_pair()
            # Simulate a lost reply on each sender, only in stopped test inboxes.
            for side, reply in reviews.items():
                identifier = reply.splitlines()[0].split("=")[1]
                with sqlite3.connect(root/side/"History"/"events.sqlite") as db:
                    change = db.execute("UPDATE e SET p=1 WHERE i=? AND p=0", (identifier,))
                    assert change.rowcount == 1
            a,b=connect("compat",legacy=previous)
            for side, reply in reviews.items():
                identifier = reply.splitlines()[0].split("=")[1]
                assert result(scoped(side, "receipt_recover", topic="compat", parentTaskId=identifier)) == reply
            print("PASS legacy receipts · recovery in both directions with build 29", flush=True)
            assert status("a")["mcp"] == offline["mcp"]  # Only the remote Mac differs.
            assert status("b")["mcp"]["state"] == "different"
            assert scoped("a","dev_submit","禁止降级",topic="compat",repository="codeup:demo/group/project")["isError"]
            assert job("a","dev_list",topic="compat")==job("b","dev_list",topic="compat")==[]
            legacy_job = job("a","dev_submit",text="兼容检查",topic="compat",repository="org/project")
            assert job("b","dev_list",topic="compat")[0]["taskId"] == legacy_job["taskId"]
            audit = sp.check_output([sys.executable,"-B",checker,"fixture","compat"],text=True,
                                    cwd=root,env=dict(os.environ,TEAM_BOX=str(root/"b")),timeout=45)
            assert "旧版仅核对本机清单" in audit and "双机仍需独立核对" in audit
            assert "与本机应用不同" in audit and "MCP 路径" in audit
            assert "双方已绑定" not in audit and legacy_job["taskId"][:8] in audit
            print("PASS legacy inbox · local filters only",flush=True)
            print("PASS legacy 0.7: no Codeup downgrade, GitHub order delivered", flush=True)
        if legacy.get("TEAM_V020"):
            close_pair()
            a,b=connect("login",legacy=str(Path(legacy["TEAM_V020"]).resolve()))
            assert scoped("a","dev_submit",**spec)["isError"]
            assert result(scoped("a","context_publish","共享历史兼容")).startswith("reviewId=")
            print("PASS legacy 0.2 · scoped review, development refused",flush=True)
        if legacy.get("TEAM_LEGACY"):
            close_pair()
            a,b=connect(None,legacy=str(Path(legacy["TEAM_LEGACY"]).resolve()))
            assert scoped("a","context_publish","不能降级")["isError"]
            if "--real" in sys.argv:
                assert result(call("a","team_ask","仅返回 LEGACY-OK。"))=="LEGACY-OK"
            print("PASS legacy 0.1 · scoped review downgrade refused",flush=True)
        if legacy.get("TEAM_V041"):
            previous = str(Path(legacy["TEAM_V041"]).resolve())
            for current in ("a","b"):
                close_pair()
                a=node("a", executable=app if current=="a" else previous)
                port=expect(a,"LISTEN ").split()[-1]
                b=node("b",port, executable=app if current=="b" else previous)
                expect(a,"已配对"); expect(b,"已配对")
                info = status(current)
                assert info["online"] and not info["trusted"] and info["local"] == offline["local"]
                assert info["remote"] == {"capabilities":["sharedHistoryV1","topicInviteV1","developmentV1","progress_v1"]}
            print("PASS legacy 0.4 · versionless remote in both roles",flush=True)
        if offline_only:
            print("PASS offline MCP",flush=True)
        print("PASS",flush=True)
    finally:
        for p in procs:
            if p.poll() is None: p.terminate()
            p.wait()
