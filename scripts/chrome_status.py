#!/usr/bin/env python3
"""Interpret Chrome Web Store API v2 fetchStatus / publish responses.

Reads one JSON document on stdin. Kept separate from publish-chrome.sh so
the state logic is unit-testable without network or credentials.

Modes:
  summary            print published/submitted/upload state (no secrets in
                     these responses; safe to log)
  check-target VER   exit 1 with a reason if VER must not be uploaded
  upload-state       print lastAsyncUploadState (may be empty)
  post-publish VER   print LIVE / PENDING:<state> / REJECTED / UNKNOWN
  publish-warnings   print warning count from a publish response
"""
from __future__ import annotations

import json
import sys


def version_tuple(version: str) -> tuple[int, ...]:
    parts = []
    for piece in str(version).split("."):
        parts.append(int(piece) if piece.isdigit() else 0)
    return tuple(parts + [0] * (4 - len(parts)))


def channels(revision: dict | None) -> list[dict]:
    return (revision or {}).get("distributionChannels") or []


def revision_versions(revision: dict | None) -> list[str]:
    return [c["crxVersion"] for c in channels(revision) if c.get("crxVersion")]


def summary(data: dict) -> None:
    published = data.get("publishedItemRevisionStatus") or {}
    submitted = data.get("submittedItemRevisionStatus") or {}
    print(f"published: state={published.get('state') or '-'} "
          f"versions={','.join(revision_versions(published)) or '-'}")
    for channel in channels(published):
        if channel.get("deployPercentage") is not None:
            print(f"published rollout: {channel['deployPercentage']}%")
    if submitted:
        print(f"submitted: state={submitted.get('state') or '-'} "
              f"versions={','.join(revision_versions(submitted)) or '-'}")
    else:
        print("submitted: -")
    print(f"lastAsyncUploadState: {data.get('lastAsyncUploadState') or '-'}")
    if data.get("takenDown"):
        print("WARNING: item is taken down")
    if data.get("warned"):
        print("WARNING: item has a policy warning")


def check_target(data: dict, target: str) -> int:
    if data.get("takenDown"):
        print("Item is taken down; resolve that in the Developer Dashboard first.",
              file=sys.stderr)
        return 1
    if data.get("warned"):
        print("Item has a policy warning; resolve that in the Developer "
              "Dashboard first.", file=sys.stderr)
        return 1
    if data.get("lastAsyncUploadState") in ("IN_PROGRESS", "UPLOAD_IN_PROGRESS"):
        print("Another upload is still processing; wait, then re-check "
              "--status before uploading.", file=sys.stderr)
        return 1
    for published in revision_versions(data.get("publishedItemRevisionStatus")):
        if version_tuple(published) >= version_tuple(target):
            print(f"Published version {published} is not older than manifest "
                  f"version {target}; bump the manifest first.", file=sys.stderr)
            return 1
    submitted = data.get("submittedItemRevisionStatus") or {}
    submitted_versions = revision_versions(submitted)
    if target in submitted_versions:
        print(f"Version {target} is already submitted "
              f"(state={submitted.get('state') or 'unknown'}); not uploading "
              "or publishing it again. Check --status / the dashboard.",
              file=sys.stderr)
        return 1
    if submitted:
        print(f"A different revision is already submitted "
              f"(versions={','.join(submitted_versions) or '?'}, "
              f"state={submitted.get('state') or 'unknown'}); wait for it to "
              "resolve or cancel it in the dashboard before uploading.",
              file=sys.stderr)
        return 1
    return 0


def post_publish(data: dict, target: str) -> str:
    submitted = data.get("submittedItemRevisionStatus") or {}
    if submitted:
        state = submitted.get("state", "")
        if "REJECT" in state:
            return "REJECTED"
        if state in ("PUBLISHED", "PUBLISHED_TO_TESTERS"):
            return "LIVE"
        if state:
            return f"PENDING:{state}"
        return "UNKNOWN"
    if target in revision_versions(data.get("publishedItemRevisionStatus")):
        return "LIVE"
    return "UNKNOWN"


def main(argv: list[str]) -> int:
    if len(argv) < 2:
        print(__doc__, file=sys.stderr)
        return 2
    try:
        data = json.load(sys.stdin)
    except json.JSONDecodeError:
        print("API response was not valid JSON", file=sys.stderr)
        return 1
    mode = argv[1]
    if mode == "summary":
        summary(data)
    elif mode == "check-target" and len(argv) == 3:
        return check_target(data, argv[2])
    elif mode == "upload-state":
        print(data.get("lastAsyncUploadState") or "")
    elif mode == "post-publish" and len(argv) == 3:
        print(post_publish(data, argv[2]))
    elif mode == "publish-warnings":
        warnings = (data.get("warningInfo") or {}).get("warnings") or []
        print(len(warnings))
        for warning in warnings:
            print(json.dumps(warning, sort_keys=True), file=sys.stderr)
    else:
        print(__doc__, file=sys.stderr)
        return 2
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
