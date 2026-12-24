import hashlib
import pathlib
import re
import unittest
import zipfile

ROOT = pathlib.Path(__file__).resolve().parents[2]
VERSION = re.search(r"^plugin=(\S+)$", (ROOT / "versions.lock").read_text(), re.MULTILINE).group(1)
PACKAGE = ROOT / "dist" / f"kovelia-{VERSION}.zip"


class InstalledPackageContract(unittest.TestCase):
    def test_source_lock_and_archive_versions_agree(self):
        pattern = r'^\s*version\s*=\s*"([^"]+)"'
        self.assertEqual(re.findall(pattern, (ROOT / "_meta.lua").read_text(encoding="utf-8"), re.MULTILINE), [VERSION])
        with zipfile.ZipFile(PACKAGE) as archive:
            meta = archive.read("kovelia.koplugin/_meta.lua").decode("utf-8")
            self.assertEqual(re.findall(pattern, meta, re.MULTILINE), [PACKAGE.stem.removeprefix("kovelia-")])
            self.assertEqual(archive.read("kovelia.koplugin/versions.lock"), (ROOT / "versions.lock").read_bytes())

    def test_checksum_matches_exact_archive(self):
        expected = PACKAGE.with_suffix(".zip.sha256").read_text().split()[0]
        with PACKAGE.open("rb") as handle:
            self.assertEqual(hashlib.file_digest(handle, "sha256").hexdigest(), expected)

    def test_only_plugin_source_and_user_docs_are_included(self):
        with zipfile.ZipFile(PACKAGE) as archive:
            names = archive.namelist()
            files = [ROOT / name for name in ("main.lua", "_meta.lua", "LICENSE", "README.md", "CHANGELOG.md",
                                                "THIRD_PARTY_NOTICES.md", "versions.lock")]
            for suffix in ("*.lua", "*.svg"):
                files.extend((ROOT / "kovelia").rglob(suffix))
            expected = {"kovelia.koplugin/" + path.relative_to(ROOT).as_posix(): path for path in files}
            self.assertCountEqual(names, expected.keys())
            for name, path in expected.items():
                self.assertEqual(archive.read(name), path.read_bytes(), name)
            self.assertFalse(any(n.startswith("kovelia.koplugin/novelia/") for n in names))
            self.assertEqual(archive.testzip(), None)
            for name in names:
                path = pathlib.PurePosixPath(name)
                self.assertEqual(path.parts[0], "kovelia.koplugin")
                self.assertNotIn("..", path.parts)
                self.assertFalse(path.is_absolute())
                self.assertFalse(any(part in {".work", ".git", "scripts", "spec", "accounts", "staging"} for part in path.parts))
                self.assertNotIn(path.suffix, {".epub", ".txt", ".py", ".png", ".part"})
            for required in ("main.lua", "_meta.lua", "LICENSE", "README.md", "CHANGELOG.md", "THIRD_PARTY_NOTICES.md",
                             "versions.lock", "kovelia/core/config.lua",
                             "kovelia/core/ui/icons/close.svg", "kovelia/core/ui/icons/refresh.svg"):
                self.assertIn("kovelia.koplugin/" + required, names)

    def test_install_contains_no_embedded_sessions_or_fake_production_data(self):
        with zipfile.ZipFile(PACKAGE) as archive:
            for name in archive.namelist():
                content = archive.read(name).decode("utf-8")
                self.assertIsNone(re.search(r"eyJ[A-Za-z0-9_-]{20,}\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+", content))
                if name.endswith(".lua"):
                    self.assertNotIn("synthetic-password", content)
                    self.assertNotRegex(content, r'require\("esj(zone|leaf)\.')
                    self.assertNotIn('require("novelia.', content)
                    self.assertNotIn("www.esjzone.cc", content)


if __name__ == "__main__":
    unittest.main()
