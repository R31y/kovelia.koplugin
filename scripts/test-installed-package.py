"""Load the actual ZIP in a new native KOReader profile, without the source tree on package.path."""
import re
import hashlib
import os
import pathlib
import stat
import subprocess
import time
import zipfile

root = pathlib.Path(__file__).resolve().parents[1]
runtime = pathlib.Path(os.environ.get("KOREADER_DIR", "/opt/esjzone-dev/koreader-v2026.07.1/lib/koreader"))
version = re.search(r"^plugin=(\S+)$", (root / "versions.lock").read_text(), re.MULTILINE).group(1)
package = root / f"dist/kovelia-{version}.zip"
expected = package.with_suffix(".zip.sha256").read_text().split()[0]
with package.open("rb") as handle:
    if hashlib.file_digest(handle, "sha256").hexdigest() != expected:
        raise ValueError("Install archive checksum does not match")
profile = root / ".work" / f"installed-{time.time_ns()}"
plugins = profile / "plugins"
plugins.mkdir(parents=True, exist_ok=False)
with zipfile.ZipFile(package) as archive:
    if len(archive.infolist()) > 300 or sum(item.file_size for item in archive.infolist()) > 8 * 1024 * 1024:
        raise ValueError("Unexpected installation archive size")
    for item in archive.infolist():
        relative = pathlib.PurePosixPath(item.filename)
        if relative.is_absolute() or relative.parts[0] != "kovelia.koplugin" or ".." in relative.parts or "\\" in item.filename:
            raise ValueError("Unsafe installation member path")
        if stat.S_ISLNK(item.external_attr >> 16):
            raise ValueError("Unexpected installation symlink")
        target = plugins.joinpath(*relative.parts)
        if not target.resolve().is_relative_to(plugins.resolve()):
            raise ValueError("Installation member escaped the profile")
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_bytes(archive.read(item))
installed = plugins / "kovelia.koplugin"
env = dict(os.environ, KO_HOME=str(profile), KO_MULTIUSER="1", KOVELIA_SOURCE_DIR=str(installed),
           KOVELIA_EVIDENCE_DIR=str(profile), EMULATE_READER_W="600", EMULATE_READER_H="800", EMULATE_READER_DPI="167")
with (profile / "native.log").open("w") as output:
    result = subprocess.run(["timeout", "90", "xvfb-run", "-a", str(runtime / "luajit"), str(root / "spec/koreader/load.lua")],
                            cwd=runtime, env=env, stdout=output, stderr=subprocess.STDOUT, check=False, timeout=100)
if result.returncode:
    print((profile / "native.log").read_text())
    raise SystemExit(result.returncode)
print(f"PASS actual install ZIP: PluginLoader, module closure, no v0.1 data directory\nEvidence: {profile}")
