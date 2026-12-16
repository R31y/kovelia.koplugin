"""Static gate: LuaJIT syntax, luacheck, layer dependencies and Kovelia-only shared names.

Layers (ARCHITECTURE 1): ui -> services -> ports <- adapters; services and adapters use core and
domain; core depends on nothing above it. Only main.lua and kovelia/worker_bootstrap.lua may
require kovelia.adapters.*. ESJReader and v0.1 namespaces never appear, and every FFI struct the
plugin defines carries the kvl_ prefix so it cannot collide with another plugin in ffi.C.
"""
import pathlib
import re
import shutil
import subprocess
import sys
import tempfile

root = pathlib.Path(__file__).resolve().parents[1]
SKIP = {".work", "dist", ".git"}
files = sorted(p for p in root.rglob("*.lua") if not SKIP.intersection(p.relative_to(root).parts))
runtime = sorted(p for p in files if p.relative_to(root).parts[0] == "kovelia" or p.name in {"main.lua", "_meta.lua"})

# layer -> layers it may require
ALLOWED = {
    "core": {"core"},
    "domain": {"core", "domain"},
    "ports": {"core", "domain", "ports"},
    "adapters": {"core", "domain", "ports", "adapters"},
    "services": {"core", "domain", "ports", "services"},
    "ui": {"core", "domain", "services", "ui"},
}
COMPOSITION_ROOTS = {"main.lua", "kovelia/worker_bootstrap.lua"}
STANDARD_STRUCTS = {"pollfd"}
REQUIRE = re.compile(r"""require\s*\(?\s*["']([\w./-]+)["']|pcall\s*\(\s*require\s*,\s*["']([\w./-]+)["']""")
STRUCT_DEF = re.compile(r"\bstruct\s+(\w+)\s*\{")
FORBIDDEN = re.compile(r"\besj_\w*|\bESJ_\w*|\besjzone\.|\bnovelia\.(?:infra|services|adapters|ui|domain|koreader)\b")


def code_only(text):
    """Drop Lua comments (line and block) while keeping string literals intact enough for these checks."""
    text = re.sub(r"--\[(=*)\[.*?\]\1\]", "", text, flags=re.S)
    return "\n".join(re.sub(r"--(?!\[\[).*$", "", line) for line in text.splitlines())


def layer_of(relative):
    parts = relative.split("/")
    if parts[0] != "kovelia" or len(parts) < 3:
        return None
    return parts[1]


problems = []
for path in runtime:
    relative = path.relative_to(root).as_posix()
    source = code_only(path.read_text(encoding="utf-8"))
    for match in FORBIDDEN.finditer(source):
        problems.append(f"{relative}: forbidden name {match.group(0)}")
    for name in STRUCT_DEF.findall(source):
        if not name.startswith("kvl_") and name not in STANDARD_STRUCTS:
            problems.append(f"{relative}: FFI struct {name} lacks the kvl_ prefix")
    layer = layer_of(relative)
    for groups in REQUIRE.findall(source):
        module = groups[0] or groups[1]
        if not module.startswith("kovelia."):
            continue
        target = module.split(".")[1]
        if target == "adapters" and relative not in COMPOSITION_ROOTS and layer != "adapters":
            problems.append(f"{relative}: only composition roots may require {module}")
        elif layer and target not in ALLOWED[layer]:
            problems.append(f"{relative}: layer {layer} may not require {module}")

with tempfile.TemporaryDirectory(prefix="kovelia-lua-") as output:
    for source in files:
        subprocess.run(["luajit", "-b", str(source), str(pathlib.Path(output) / "check.luac")], check=True)
print(f"PASS syntax: {len(files)} Lua files")

if problems:
    print("\n".join(problems))
    sys.exit(f"FAIL dependency/name checks: {len(problems)} problem(s)")
print(f"PASS dependencies and shared names: {len(runtime)} runtime files")

if shutil.which("luacheck") is None:
    sys.exit("FAIL luacheck is not installed")
# Explicit file list: .work holds test profiles whose plugin symlinks point back at the repository.
result = subprocess.run(["luacheck", "--codes", "--formatter", "plain", *[p.relative_to(root).as_posix() for p in files]],
                        cwd=root, text=True, capture_output=True, timeout=300)
if result.returncode != 0:
    print(result.stdout + result.stderr)
    sys.exit("FAIL luacheck")
print(f"PASS luacheck: 0 warnings ({len(files)} files)")
