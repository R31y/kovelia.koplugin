"""Compile Lua sources without executing them or writing bytecode into the package."""
import pathlib
import subprocess
import tempfile

root = pathlib.Path(__file__).resolve().parents[1]
files = sorted(p for p in root.rglob("*.lua") if ".work" not in p.parts)
with tempfile.TemporaryDirectory(prefix="novelia-lua-") as output:
    for source in files:
        subprocess.run(["luajit", "-b", str(source), str(pathlib.Path(output) / "check.luac")], check=True)
print(f"PASS syntax: {len(files)} Lua files")
