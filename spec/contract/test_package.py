import hashlib
import pathlib
import re
import unittest
import zipfile

ROOT = pathlib.Path(__file__).resolve().parents[2]
PACKAGE = ROOT / "dist" / "noveliareader-0.1.0.zip"


class InstalledPackageContract(unittest.TestCase):
    def test_checksum_matches_exact_archive(self):
        expected = PACKAGE.with_suffix(".zip.sha256").read_text().split()[0]
        with PACKAGE.open("rb") as handle:
            self.assertEqual(hashlib.file_digest(handle, "sha256").hexdigest(), expected)

    def test_only_plugin_source_and_user_docs_are_included(self):
        with zipfile.ZipFile(PACKAGE) as archive:
            names = archive.namelist()
            self.assertGreater(len(names), 20)
            self.assertEqual(archive.testzip(), None)
            for name in names:
                path = pathlib.PurePosixPath(name)
                self.assertEqual(path.parts[0], "novelia.koplugin")
                self.assertNotIn("..", path.parts)
                self.assertFalse(path.is_absolute())
                self.assertFalse(any(part in {".work", ".git", "scripts", "spec", "accounts", "staging"} for part in path.parts))
                self.assertNotIn(path.suffix, {".epub", ".txt", ".py", ".png", ".part"})
            for required in ("main.lua", "_meta.lua", "LICENSE", "README.md", "docs/validation.md"):
                self.assertIn("novelia.koplugin/" + required, names)

    def test_install_contains_no_embedded_sessions_or_fake_production_data(self):
        with zipfile.ZipFile(PACKAGE) as archive:
            for name in archive.namelist():
                content = archive.read(name).decode("utf-8")
                self.assertIsNone(re.search(r"eyJ[A-Za-z0-9_-]{20,}\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+", content))
                if name.endswith(".lua"):
                    self.assertNotIn("synthetic-password", content)
                    self.assertNotIn('require("esjzone.', content)
                    self.assertNotIn("www.esjzone.cc", content)


if __name__ == "__main__":
    unittest.main()
