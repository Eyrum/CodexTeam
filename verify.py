from pathlib import Path
from concurrent.futures import ThreadPoolExecutor
import sqlite3
import subprocess as sp, tempfile, os, base64, json, time, sys, select, shutil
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
    assert {x["name"] for x in tools["tools"]} == {"team_ask","task_delegate","context_publish","conversation_history","receipt_recover"}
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
with tempfile.TemporaryDirectory() as temp:
    root=Path(temp)
    try:
        print(sp.check_output([app,"--probe"],text=True),flush=True)
        a=node("a")
        port=expect(a,"LISTEN ").split()[-1]
        bad=node("bad",port,False,base64.b64encode(os.urandom(32)).decode())
        time.sleep(1.5)
        assert not select.select([a.stdout],[],[],0)[0]
        bad.terminate(); bad.wait()
        print('wrong key not paired',flush=True)
        b=node("b",port,False)
        expect(a,"已配对"); expect(b,"已配对")
        assert call('a','team_ask','TEST')['isError']
        b.terminate(); b.wait(); time.sleep(.7)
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
        if os.environ.get("TEAM_LEGACY"):
            close_pair()
            a,b=connect(None,legacy=str(Path(os.environ["TEAM_LEGACY"]).resolve()))
            assert scoped("a","context_publish","不能降级")["isError"]
            if "--real" in sys.argv:
                assert result(call("a","team_ask","仅返回 LEGACY-OK。"))=="LEGACY-OK"
        print("PASS",flush=True)
    finally:
        for p in procs:
            if p.poll() is None: p.terminate()
            p.wait()
