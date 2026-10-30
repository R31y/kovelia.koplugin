"""Deterministic install ZIP; explicit allowlist excludes credentials, tests and books."""
import hashlib
import pathlib
import re
import zipfile

ROOT = pathlib.Path(__file__).resolve().parents[1]
STATIC_FILES = (
    "main.lua", "_meta.lua", "README.md", "LICENSE", "THIRD_PARTY_NOTICES.md", "versions.lock",
    "docs/capabilities.json", "docs/validation.md", "docs/development.md",
)


def package():
    version = re.search(r"^plugin=(\d+\.\d+\.\d+)$", (ROOT / "versions.lock").read_text(), re.MULTILINE).group(1)
    destination = ROOT / "dist"
    destination.mkdir(exist_ok=True)
    target = destination / f"noveliareader-{version}.zip"
    paths = [ROOT / name for name in STATIC_FILES] + sorted((ROOT / "novelia").rglob("*.lua"))
    with zipfile.ZipFile(target, "w", compression=zipfile.ZIP_DEFLATED, compresslevel=9) as archive:
        for path in paths:
            if path.is_symlink() or not path.resolve().is_relative_to(ROOT):
                raise ValueError("Unexpected package symlink or external file")
            relative = path.relative_to(ROOT).as_posix()
            info = zipfile.ZipInfo("novelia.koplugin/" + relative, date_time=(2026, 10, 28, 0, 0, 0))
            info.compress_type = zipfile.ZIP_DEFLATED
            info.create_system = 3
            info.external_attr = 0o100644 << 16
            archive.writestr(info, path.read_bytes(), compress_type=zipfile.ZIP_DEFLATED, compresslevel=9)
    with target.open("rb") as handle:
        digest = hashlib.file_digest(handle, "sha256").hexdigest()
    checksum = target.with_suffix(target.suffix + ".sha256")
    checksum.write_text(f"{digest}  {target.name}\n", encoding="ascii")
    print(f"{target}\nSHA256 {digest}\n{len(paths)} files, {target.stat().st_size} bytes")
    return target


if __name__ == "__main__":
    package()
