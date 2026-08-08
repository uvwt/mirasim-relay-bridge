#!/usr/bin/env python3
"""acp-smoke.py — 冒烟测试：把 claude-acp-mira 当 ACP server 拉起，跑一次
initialize → session/new → session/prompt，确认整条链（适配器 → 本地反代 → 上游）真的通。

用法：python3 tools/acp-smoke.py [/path/to/claude-acp-mira]

只看配置对不对是不够的 —— ACP 是 stdio 上的 JSON-RPC，能不能起来、env 有没有被适配器
认走，只有真跑一轮握手才知道。
"""
import json
import os
import subprocess
import sys
import threading
import time

CMD = [sys.argv[1] if len(sys.argv) > 1
       else os.path.expanduser("~/.local/bin/claude-acp-mira")]

proc = subprocess.Popen(CMD, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                        stderr=subprocess.PIPE, text=True, bufsize=1, cwd="/tmp")

inbox: list = []
text_chunks: list = []


def send(obj):
    proc.stdin.write(json.dumps(obj) + "\n")
    proc.stdin.flush()


def reader():
    for line in proc.stdout:
        line = line.strip()
        if not line:
            continue
        try:
            msg = json.loads(line)
        except ValueError:
            print("NONJSON:", line[:200])
            continue
        inbox.append(msg)
        method = msg.get("method")
        if method == "session/update":
            update = msg.get("params", {}).get("update", {})
            if update.get("sessionUpdate") == "agent_message_chunk":
                text_chunks.append(update.get("content", {}).get("text", ""))
        elif method == "session/request_permission":
            # 自动批准，别让冒烟测试卡在权限询问上
            options = msg["params"]["options"]
            send({"jsonrpc": "2.0", "id": msg["id"],
                  "result": {"outcome": {"outcome": "selected",
                                         "optionId": options[0]["optionId"]}}})


def rpc(method, params, rid, wait=90):
    start = len(inbox)
    send({"jsonrpc": "2.0", "id": rid, "method": method, "params": params})
    deadline = time.time() + wait
    while time.time() < deadline:
        for msg in inbox[start:]:
            if msg.get("id") == rid and ("result" in msg or "error" in msg):
                return msg
        time.sleep(0.2)
    return None


def bail(label, resp):
    print(f"{label}: {'TIMEOUT' if resp is None else json.dumps(resp)[:400]}")
    if resp is None or "error" in resp:
        proc.kill()
        print("STDERR:", proc.stderr.read()[:1500])
        sys.exit(1)


threading.Thread(target=reader, daemon=True).start()

resp = rpc("initialize", {
    "protocolVersion": 1,
    "clientCapabilities": {"fs": {"readTextFile": False, "writeTextFile": False}},
}, 1)
bail("initialize", resp)

resp = rpc("session/new", {"cwd": "/tmp", "mcpServers": []}, 2)
bail("session/new", resp)

session_id = resp["result"]["sessionId"]
resp = rpc("session/prompt", {
    "sessionId": session_id,
    "prompt": [{"type": "text", "text": "Reply with exactly: ACP RELAY OK"}],
}, 3, wait=120)
bail("session/prompt", resp)

answer = "".join(text_chunks).strip()
print("AGENT TEXT:", answer[:300])
proc.kill()
print("STDERR:", proc.stderr.read()[:600])
sys.exit(0 if "ACP RELAY OK" in answer else 2)
