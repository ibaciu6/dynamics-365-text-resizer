#!/usr/bin/env python3
"""Tests for package.py and chrome_status.py. Run: python3 scripts/test_publish.py"""
import io
import json
import sys
import tempfile
import unittest
import zipfile
from contextlib import redirect_stderr, redirect_stdout
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import chrome_status
import package


def make_source(root: Path, browser: str = "chrome", version: str = "1.0.5") -> Path:
    source = root / browser
    source.mkdir(parents=True)
    manifest = {
        "manifest_version": 3 if browser == "chrome" else 2,
        "name": "Test",
        "description": "Test extension",
        "version": version,
        "background": {"service_worker": "background.js"} if browser == "chrome"
                      else {"scripts": ["background.js"]},
        "content_scripts": [{"matches": ["https://example.com/*"], "js": ["content.js"]}],
        "icons": {"128": "icon128.png"},
        "action" if browser == "chrome" else "browser_action":
            {"default_popup": "popup.html", "default_icon": {"128": "icon128.png"}},
    }
    (source / "manifest.json").write_text(json.dumps(manifest))
    for name in ("background.js", "content.js", "popup.js"):
        (source / name).write_text("// test\n")
    (source / "popup.html").write_text("<html></html>\n")
    (source / "icon128.png").write_bytes(b"\x89PNG\r\n\x1a\n")
    return source


class PackageTests(unittest.TestCase):
    def test_build_is_deterministic_and_valid(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            make_source(root)
            with redirect_stdout(io.StringIO()):
                first = package.build("chrome", root / "a.zip", root=root)
                second = package.build("chrome", root / "b.zip", root=root)
            self.assertEqual(first.read_bytes(), second.read_bytes())
            self.assertEqual(package.validate_zip(first, "chrome", "1.0.5"), "1.0.5")

    def test_unexpected_source_file_fails(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            source = make_source(root)
            (source / ".secrets.env").write_text("SECRET=1\n")
            with self.assertRaises(package.PackageError):
                package.build("chrome", root / "a.zip", root=root)

    def test_zip_with_secret_entry_fails(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            make_source(root)
            with redirect_stdout(io.StringIO()):
                built = package.build("chrome", root / "a.zip", root=root)
            evil = root / "evil.zip"
            with zipfile.ZipFile(built) as src, zipfile.ZipFile(evil, "w") as dst:
                for name in src.namelist():
                    dst.writestr(name, src.read(name))
                dst.writestr(".env", "SECRET=1")
            with self.assertRaises(package.PackageError):
                package.validate_zip(evil, "chrome")

    def test_version_mismatch_fails(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            make_source(root, version="1.0.5")
            with redirect_stdout(io.StringIO()):
                built = package.build("chrome", root / "a.zip", root=root)
            with self.assertRaises(package.PackageError):
                package.validate_zip(built, "chrome", expect_version="1.0.6")

    def test_bad_versions(self):
        for bad in ("", "1.0.x", "1.0.0.0.1", "0.0.0", "70000.1"):
            with self.assertRaises(package.PackageError):
                package.parse_version(bad)


def status(published="1.0.4", submitted=None, upload="SUCCEEDED", **extra):
    data = {
        "publishedItemRevisionStatus": {
            "state": "PUBLISHED",
            "distributionChannels": [{"crxVersion": published, "deployPercentage": 100}],
        },
        "lastAsyncUploadState": upload,
    }
    if submitted is not None:
        data["submittedItemRevisionStatus"] = submitted
    data.update(extra)
    return data


class ChromeStatusTests(unittest.TestCase):
    def check(self, data, target="1.0.5"):
        with redirect_stderr(io.StringIO()):
            return chrome_status.check_target(data, target)

    def test_newer_version_ok(self):
        self.assertEqual(self.check(status()), 0)

    def test_same_or_older_version_blocked(self):
        self.assertEqual(self.check(status(published="1.0.5")), 1)
        self.assertEqual(self.check(status(published="1.0.6")), 1)

    def test_already_submitted_blocked(self):
        submitted = {"state": "PENDING_REVIEW",
                     "distributionChannels": [{"crxVersion": "1.0.5"}]}
        self.assertEqual(self.check(status(submitted=submitted)), 1)

    def test_other_submission_and_inflight_upload_blocked(self):
        submitted = {"state": "PENDING_REVIEW",
                     "distributionChannels": [{"crxVersion": "1.0.6"}]}
        self.assertEqual(self.check(status(submitted=submitted)), 1)
        self.assertEqual(self.check(status(upload="IN_PROGRESS")), 1)

    def test_warned_or_taken_down_blocked(self):
        self.assertEqual(self.check(status(warned=True)), 1)
        self.assertEqual(self.check(status(takenDown=True)), 1)

    def test_post_publish_states(self):
        pending = status(submitted={"state": "PENDING_REVIEW",
                                    "distributionChannels": [{"crxVersion": "1.0.5"}]})
        self.assertEqual(chrome_status.post_publish(pending, "1.0.5"),
                         "PENDING:PENDING_REVIEW")
        rejected = status(submitted={"state": "REJECTED", "distributionChannels": []})
        self.assertEqual(chrome_status.post_publish(rejected, "1.0.5"), "REJECTED")
        live = status(published="1.0.5")
        self.assertEqual(chrome_status.post_publish(live, "1.0.5"), "LIVE")
        self.assertEqual(chrome_status.post_publish(status(), "1.0.5"), "UNKNOWN")


if __name__ == "__main__":
    unittest.main(verbosity=2)
