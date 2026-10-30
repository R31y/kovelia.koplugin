"""Run the plugin's real Lua HTTP/session/download code against a loopback fixture."""
import importlib.util
import os
import pathlib
import subprocess
import sys
import time

root = pathlib.Path(__file__).resolve().parents[1]
runtime = pathlib.Path(os.environ.get("KOREADER_DIR", "/opt/esjzone-dev/koreader-v2026.07.1/lib/koreader"))
spec = importlib.util.spec_from_file_location("novelia_mock", root / "scripts/mock-server.py")
mock = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mock)
server = mock.start_server()
output = root / ".work" / f"contract-{time.time_ns()}"
output.mkdir(parents=True)
origin = f"http://127.0.0.1:{server.server_port}"
try:
    subprocess.run([str(runtime / "luajit"), str(root / "spec/contract/http.lua"), str(root), origin, str(output)], cwd=runtime, check=True, timeout=80)
    print("PASS actual loopback HTTP contracts and session coordination", flush=True)
    if "--native" in sys.argv:
        env = dict(os.environ, NOVELIA_TEST_MODE="1", NOVELIA_TEST_ORIGIN=origin, NOVELIA_TEST_AUTH_ORIGIN=origin)
        subprocess.run(["bash", str(root / "scripts/test-koreader.sh"), "flows"], env=env, check=True, timeout=100)
finally:
    server.shutdown()
    server.server_close()
