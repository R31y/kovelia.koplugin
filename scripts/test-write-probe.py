"""Runs scripts/write-probe.lua against the loopback Novelia: a full pass restores the account, a paused
account aborts before any write, and a failure in the middle still restores everything."""
import json
import os
import subprocess
import sys
import tempfile
import time
import urllib.request

repo = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
work = tempfile.mkdtemp(prefix="kovelia-probe-")
port_file = os.path.join(work, "port")
server = subprocess.Popen([sys.executable, os.path.join(repo, "spec/helpers/novelia_server.py"), port_file])
try:
    for _ in range(100):
        if os.path.exists(port_file):
            break
        time.sleep(0.05)
    base = "http://127.0.0.1:" + open(port_file).read()

    def ctl(**op):
        req = urllib.request.Request(base + "/__ctl", json.dumps(op).encode(), {"Content-Type": "application/json"})
        urllib.request.urlopen(req).read()

    def state():
        return json.loads(urllib.request.urlopen(base + "/__ctl/state").read())

    def probe(name):
        out = os.path.join(work, name + ".json")
        env = dict(os.environ, KOVELIA_PROBE_ORIGIN=base, KOVELIA_PROBE_USER="alice", KOVELIA_PROBE_PASSWORD="pw-a",
                   KOVELIA_PROBE_YES="1", KOVELIA_PROBE_OUT=out)
        p = subprocess.run(["bash", os.path.join(repo, "scripts/write-probe.sh"), "hameln/100",
                            "64a0000000000000000000a1", "default", "fb"], env=env, capture_output=True, text=True)
        report = json.load(open(out)) if os.path.exists(out) else None
        return p.returncode, report, p.stdout + p.stderr

    def writes():
        return [r for r in state()["log"] if r["method"] in ("PUT", "DELETE", "POST") and not r["path"].startswith("/api/v1/auth")]

    # 1. Full pass from a state with history and a favorite: both verified, everything restored.
    ctl(op="set_history", user="alice", key="hameln/100", chapter="3")
    urllib.request.urlopen(urllib.request.Request(base + "/__ctl", json.dumps({"op": "clear_log"}).encode()))
    alice = state()["users"]["alice"]
    alice_fav = dict(alice["fav_web"])
    code, report, log = probe("full")
    assert code == 0, log
    assert report["progress_write"] == "verified" and report["favorite_write"] == "verified", report
    after = state()["users"]["alice"]
    assert after["history"].get("hameln/100") == "3" and after["paused"] is False, after
    assert after["fav_web"] == alice_fav and after["fav_wenku"] == {}, after
    assert "pw-a" not in json.dumps(report)
    assert any(r["path"] == "/api/user/read-history/paused" and r["method"] == "PUT" for r in writes())
    print("PASS write-probe: full pass verified both capabilities and restored history, paused and favorites")

    # 2. A paused account aborts before any write.
    ctl(op="set_paused", user="alice", value=True)
    ctl(op="clear_log")
    code, report, log = probe("paused")
    assert code == 3 and report is None and writes() == [], (code, log)
    ctl(op="set_paused", user="alice", value=False)
    print("PASS write-probe: paused account aborts with no write")

    # 3. A failure in the middle (moving to folder B) still restores; the work had no history.
    ctl(op="set_history", user="alice", key="hameln/100", chapter=None)
    ctl(op="status", method="PUT", prefix="/api/user/favored-web/fb/", status=500)
    code, report, log = probe("failure")
    assert code == 1 and report["favorite_write"] == "unverified" and report["progress_write"] == "unverified", log
    assert report["restored"] is True, report
    after = state()["users"]["alice"]
    assert "hameln/100" not in after["history"] and after["fav_web"] == alice_fav and after["paused"] is False, after
    print("PASS write-probe: failure in the middle restores the account and leaves capabilities unverified")
finally:
    server.terminate()
