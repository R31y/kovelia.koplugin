"""Read-only real account checks; credentials travel only through an anonymous stdin pipe."""
import getpass
import json
import os
import pathlib
import subprocess

root = pathlib.Path(__file__).resolve().parents[1]
runtime = pathlib.Path(os.environ.get("KOREADER_DIR", "/opt/esjzone-dev/koreader-v2026.07.1/lib/koreader"))
username = input("Novelia username: ")
password = getpass.getpass("Novelia password (hidden): ")
request = json.dumps({"username": username, "password": password})
result = subprocess.run([str(runtime / "luajit"), str(root / "scripts/account-probe.lua"), str(root)], cwd=runtime, input=request, text=True, check=False)
password = request = None
raise SystemExit(result.returncode)
