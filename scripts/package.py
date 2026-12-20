#!/usr/bin/env python3
"""Build and validate deterministic extension packages.

The package contents are an explicit allowlist. Anything else found in a
browser source directory (secrets, editor files, stray build output) fails
the build instead of being silently shipped to a store.

Usage:
  python3 scripts/package.py chrome [--output PATH]
  python3 scripts/package.py firefox [--output PATH]
  python3 scripts/package.py --validate-zip PATH --browser chrome
                             [--expect-version X.Y.Z]
"""
from __future__ import annotations

import argparse
import hashlib
import json
import re
import sys
import zipfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
NAME_PREFIX = "dynamics-365-text-resizer"
# Every file that may ship. Adding a runtime file to the extension means
# adding it here deliberately, after checking it contains no secrets.
ALLOWLIST = (
    "manifest.json",
    "background.js",
    "content.js",
    "popup.html",
    "popup.js",
    "icon128.png",
)
FORBIDDEN_PARTS = {".git", ".env", ".secrets.env", "__pycache__", "node_modules"}
FORBIDDEN_SUFFIXES = (".pem", ".key", ".p12", ".pfx", ".env", ".zip", ".crx", ".map")
MAX_ZIP_BYTES = 50 * 1024 * 1024
VERSION_RE = re.compile(r"^\d+(\.\d+){0,3}$")
FIXED_DATE = (1980, 1, 1, 0, 0, 0)


class PackageError(Exception):
    pass


def parse_version(version: str) -> tuple[int, ...]:
    if not VERSION_RE.match(version or ""):
        raise PackageError(f"invalid extension version: {version!r}")
    parts = tuple(int(p) for p in version.split("."))
    if any(p > 65535 for p in parts):
        raise PackageError(f"version component over 65535: {version!r}")
    if all(p == 0 for p in parts):
        raise PackageError("version must not be all zeros")
    return parts


def validate_manifest(manifest: dict, browser: str) -> str:
    if not isinstance(manifest, dict):
        raise PackageError("manifest.json is not a JSON object")
    expected_mv = 3 if browser == "chrome" else 2
    if manifest.get("manifest_version") != expected_mv:
        raise PackageError(
            f"{browser} manifest_version must be {expected_mv}, "
            f"got {manifest.get('manifest_version')!r}"
        )
    if not str(manifest.get("name", "")).strip():
        raise PackageError("manifest name is missing")
    version = str(manifest.get("version", ""))
    parse_version(version)
    description = str(manifest.get("description", ""))
    if browser == "chrome" and len(description) > 132:
        raise PackageError("chrome description exceeds 132 characters")
    return version


def referenced_files(manifest: dict) -> set[str]:
    refs: set[str] = set()
    background = manifest.get("background") or {}
    if background.get("service_worker"):
        refs.add(background["service_worker"])
    for script in background.get("scripts") or []:
        refs.add(script)
    for entry in manifest.get("content_scripts") or []:
        refs.update(entry.get("js") or [])
        refs.update(entry.get("css") or [])
    for icon in (manifest.get("icons") or {}).values():
        refs.add(icon)
    for action_key in ("action", "browser_action"):
        action = manifest.get(action_key) or {}
        if action.get("default_popup"):
            refs.add(action["default_popup"])
        icons = action.get("default_icon") or {}
        if isinstance(icons, dict):
            refs.update(icons.values())
        elif icons:
            refs.add(icons)
    return refs


def check_entry_name(name: str) -> None:
    if not name or name.startswith("/") or "\\" in name:
        raise PackageError(f"unsafe package entry name: {name!r}")
    parts = name.split("/")
    if any(part in ("", ".", "..") for part in parts):
        raise PackageError(f"unsafe package entry name: {name!r}")
    if any(part in FORBIDDEN_PARTS or part.startswith(".") for part in parts):
        raise PackageError(f"forbidden file in package: {name!r}")
    if name.lower().endswith(FORBIDDEN_SUFFIXES):
        raise PackageError(f"forbidden file type in package: {name!r}")


def validate_zip(path: Path, browser: str, expect_version: str | None = None) -> str:
    if not path.is_file() or path.stat().st_size == 0:
        raise PackageError(f"package missing or empty: {path}")
    if path.stat().st_size > MAX_ZIP_BYTES:
        raise PackageError(f"package exceeds {MAX_ZIP_BYTES} bytes: {path}")
    try:
        archive = zipfile.ZipFile(path)
    except zipfile.BadZipFile as exc:
        raise PackageError(f"not a valid zip: {path}") from exc
    with archive:
        infos = archive.infolist()
        names = [info.filename for info in infos if not info.is_dir()]
        if len(names) != len(set(names)):
            raise PackageError("package contains duplicate entries")
        for info in infos:
            check_entry_name(info.filename.rstrip("/"))
            # Reject symlinks and other non-regular unix file types.
            mode = (info.external_attr >> 16) & 0o170000
            if mode not in (0, 0o100000):
                raise PackageError(f"non-regular file in package: {info.filename!r}")
        unexpected = sorted(set(names) - set(ALLOWLIST))
        if unexpected:
            raise PackageError(f"unexpected files in package: {', '.join(unexpected)}")
        missing = sorted(set(ALLOWLIST) - set(names))
        if missing:
            raise PackageError(f"package is missing files: {', '.join(missing)}")
        if names.count("manifest.json") != 1:
            raise PackageError("manifest.json must appear exactly once, at the zip root")
        bad = archive.testzip()
        if bad is not None:
            raise PackageError(f"corrupt zip entry: {bad}")
        try:
            manifest = json.loads(archive.read("manifest.json").decode("utf-8"))
        except (UnicodeDecodeError, json.JSONDecodeError) as exc:
            raise PackageError("manifest.json in package is not valid UTF-8 JSON") from exc
    version = validate_manifest(manifest, browser)
    refs = referenced_files(manifest)
    unshipped = sorted(refs - set(names))
    if unshipped:
        raise PackageError(f"manifest references unshipped files: {', '.join(unshipped)}")
    if expect_version is not None and version != expect_version:
        raise PackageError(f"package version {version} != expected {expect_version}")
    return version


def build(browser: str, output: Path | None, root: Path = ROOT) -> Path:
    source = root / browser
    if not source.is_dir():
        raise PackageError(f"source directory missing: {source}")
    present = sorted(
        str(p.relative_to(source)) for p in source.rglob("*") if p.is_file()
    )
    unexpected = sorted(set(present) - set(ALLOWLIST))
    if unexpected:
        raise PackageError(
            f"unexpected files in {browser}/ (refusing to package): "
            + ", ".join(unexpected)
        )
    missing = sorted(set(ALLOWLIST) - set(present))
    if missing:
        raise PackageError(f"{browser}/ is missing files: {', '.join(missing)}")
    for name in present:
        check_entry_name(name)
        if (source / name).is_symlink():
            raise PackageError(f"refusing to package symlink: {browser}/{name}")
    try:
        manifest = json.loads((source / "manifest.json").read_text(encoding="utf-8"))
    except json.JSONDecodeError as exc:
        raise PackageError(f"{browser}/manifest.json is not valid JSON") from exc
    version = validate_manifest(manifest, browser)
    refs = referenced_files(manifest)
    unshipped = sorted(refs - set(ALLOWLIST))
    if unshipped:
        raise PackageError(f"manifest references unshipped files: {', '.join(unshipped)}")

    if output is None:
        output = root / "dist" / f"{NAME_PREFIX}-{version}-{browser}.zip"
    output.parent.mkdir(parents=True, exist_ok=True)
    tmp = output.with_suffix(output.suffix + ".tmp")
    with zipfile.ZipFile(tmp, "w", compression=zipfile.ZIP_DEFLATED, compresslevel=9) as archive:
        for name in sorted(ALLOWLIST):
            info = zipfile.ZipInfo(name, date_time=FIXED_DATE)
            info.compress_type = zipfile.ZIP_DEFLATED
            info.external_attr = 0o100644 << 16
            info.create_system = 3
            archive.writestr(info, (source / name).read_bytes())
    tmp.replace(output)
    validate_zip(output, browser, expect_version=version)
    digest = hashlib.sha256(output.read_bytes()).hexdigest()
    print(f"OK {browser} v{version}: {output} ({output.stat().st_size} bytes)")
    print(f"sha256: {digest}")
    return output


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("browser", nargs="?", choices=("chrome", "firefox"))
    parser.add_argument("--output", type=Path)
    parser.add_argument("--validate-zip", type=Path)
    parser.add_argument("--browser", dest="validate_browser", choices=("chrome", "firefox"))
    parser.add_argument("--expect-version")
    args = parser.parse_args(argv)
    try:
        if args.validate_zip:
            browser = args.validate_browser or args.browser
            if not browser:
                parser.error("--validate-zip requires --browser")
            version = validate_zip(args.validate_zip, browser, args.expect_version)
            digest = hashlib.sha256(args.validate_zip.read_bytes()).hexdigest()
            print(f"OK {browser} v{version}: {args.validate_zip}")
            print(f"sha256: {digest}")
        elif args.browser:
            build(args.browser, args.output)
        else:
            parser.error("give a browser to package, or --validate-zip")
    except PackageError as exc:
        print(f"FAIL: {exc}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
