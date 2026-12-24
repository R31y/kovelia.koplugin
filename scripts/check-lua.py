"""Static gate: LuaJIT syntax, luacheck, layer dependencies and Kovelia-only shared names.

Layers (ARCHITECTURE 1): ui -> services -> ports <- adapters; services and adapters use core and
domain; core depends on nothing above it. Only main.lua and kovelia/worker_bootstrap.lua may
require kovelia.adapters.*. ESJLeaf (formerly ESJReader) and v0.1 namespaces never appear, and every FFI struct the
plugin defines carries the kvl_ prefix so it cannot collide with another plugin in ffi.C.
"""
import os
import pathlib
import re
import shutil
import subprocess
import sys
import tempfile

root = pathlib.Path(__file__).resolve().parents[1]
SKIP = {".work", "dist", ".git"}
files = []
for folder, folders, names in os.walk(root):
    # Prune instead of filtering afterwards: .work holds hundreds of test profiles.
    folders[:] = [name for name in folders if name not in SKIP]
    files += [pathlib.Path(folder) / name for name in names if name.endswith(".lua")]
files.sort()
runtime = sorted(p for p in files if p.relative_to(root).parts[0] == "kovelia" or p.name in {"main.lua", "_meta.lua"})

# layer -> layers it may require
ALLOWED = {
    "core": {"core"},
    "domain": {"core", "domain"},
    "ports": {"core", "domain", "ports"},
    "adapters": {"core", "domain", "ports"},
    "services": {"core", "domain", "ports", "services"},
    "ui": {"core", "domain", "services", "ui"},
}
COMPOSITION_ROOTS = {"main.lua", "kovelia/worker_bootstrap.lua"}
STANDARD_STRUCTS = {"pollfd"}
STRUCT_DEF = re.compile(r"\bstruct\s+(\w+)\s*\{")
FORBIDDEN = re.compile(r"\b(?:esj|ESJ)_\w*|esj(?:zone|leaf)[./]|\bnovelia[./](?:infra|services|adapters|ui|domain|koreader)\b")
LONG_OPEN = re.compile(r"\[(=*)\[")


def tokens(text):
    """Minimal Lua lexer: yields ("name", v), ("str", v) and ("op", v); comments are dropped."""
    i, n = 0, len(text)
    while i < n:
        c = text[i]
        if c.isspace():
            i += 1
        elif text.startswith("--", i):
            m = LONG_OPEN.match(text, i + 2)
            if m:
                close = "]" + m.group(1) + "]"
                j = text.find(close, m.end())
                i = n if j < 0 else j + len(close)
            else:
                j = text.find("\n", i)
                i = n if j < 0 else j
        elif c == "[" and LONG_OPEN.match(text, i):
            m = LONG_OPEN.match(text, i)
            close = "]" + m.group(1) + "]"
            j = text.find(close, m.end())
            j = n if j < 0 else j
            yield "str", text[m.end():j]
            i = j + len(close)
        elif c in "\"'":
            j, out = i + 1, []
            while j < n and text[j] != c:
                if text[j] == "\\" and j + 1 < n:
                    out.append(text[j:j + 2]); j += 2
                else:
                    out.append(text[j]); j += 1
            yield "str", "".join(out)
            i = j + 1
        elif c.isalpha() or c == "_":
            j = i
            while j < n and (text[j].isalnum() or text[j] == "_"):
                j += 1
            yield "name", text[i:j]
            i = j
        else:
            yield "op", c
            i += 1


def required_modules(toks):
    """Literal module names passed to require(...), require "..." or pcall(require, ...)."""
    for k in range(len(toks)):
        if toks[k] == ("name", "require"):
            nxt = toks[k + 1:k + 3]
            if nxt and nxt[0][0] == "str":
                yield nxt[0][1]
            elif len(nxt) == 2 and nxt[0] == ("op", "(") and nxt[1][0] == "str":
                yield nxt[1][1]
            elif k >= 2 and toks[k - 1] == ("op", "(") and toks[k - 2] == ("name", "pcall") and k + 2 < len(toks) \
                    and toks[k + 1] == ("op", ",") and toks[k + 2][0] == "str":
                yield toks[k + 2][1]


def where(relative):
    """(layer, adapter name) for a runtime file under kovelia/."""
    parts = relative.split("/")
    if parts[0] != "kovelia" or len(parts) < 3:
        return None, None
    return parts[1], parts[2] if parts[1] == "adapters" and len(parts) > 3 else None


problems = []
for path in runtime:
    relative = path.relative_to(root).as_posix()
    toks = list(tokens(path.read_text(encoding="utf-8")))
    for kind, value in toks:
        if kind in ("name", "str") and FORBIDDEN.search(value):
            problems.append(f"{relative}: forbidden name {value[:60]!r}")
        if kind == "str":
            for name in STRUCT_DEF.findall(value):
                if not name.startswith("kvl_") and name not in STANDARD_STRUCTS:
                    problems.append(f"{relative}: FFI struct {name} lacks the kvl_ prefix")
    layer, adapter = where(relative)
    for raw in required_modules(toks):
        module = raw.replace("/", ".")
        if not module.startswith("kovelia."):
            continue
        parts = module.split(".")
        target = parts[1] if len(parts) > 1 else ""
        if relative in COMPOSITION_ROOTS:
            continue
        if target == "adapters":
            if layer != "adapters" or len(parts) < 3 or parts[2] != adapter:
                problems.append(f"{relative}: only composition roots or the same adapter may require {raw}")
        elif layer and target not in ALLOWED[layer]:
            problems.append(f"{relative}: layer {layer} may not require {raw}")
        elif layer is None and relative not in COMPOSITION_ROOTS and target not in {"core", "domain"}:
            problems.append(f"{relative}: {raw} is not reachable from this file")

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
