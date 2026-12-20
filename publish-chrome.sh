#!/usr/bin/env bash
# Chrome Web Store API v2 publish flow for this extension.
#
# Usage:
#   ./publish-chrome.sh [--dry-run [--online]]   package + validate only
#                                                (default; no upload)
#   ./publish-chrome.sh --status                 read-only fetchStatus
#   ./publish-chrome.sh --upload-only            upload draft, do not submit
#   ./publish-chrome.sh --publish                upload + submit for review
#                                                (DEFAULT_PUBLISH,
#                                                blockOnWarnings: true)
#
# Auth (short-lived tokens only; no service-account key, no OAuth refresh
# token -- both are deliberately unsupported):
#   1. CWS_ACCESS_TOKEN in the environment (CI: GitHub OIDC -> Workload
#      Identity Federation -> google-github-actions/auth access_token with
#      the chromewebstore scope; see PUBLISHING.md), or
#   2. local: gcloud login + IAM Credentials impersonation of the service
#      account linked to the publisher in the Developer Dashboard.
#      NOTE: `gcloud auth print-access-token --impersonate-service-account
#      --scopes=...` silently ignores --scopes and mints a cloud-platform
#      token the store rejects, so this script calls the IAM Credentials
#      REST API directly, which honors the scope list.
#
# IDs come from the environment / secrets file, never from this repo:
#   CWS_PUBLISHER_ID / CHROME_WEBSTORE_PUBLISHER_ID
#   CWS_ITEM_ID / CHROME_WEBSTORE_ITEM_DYNAMICS365TEXTRESIZER
#   CWS_SERVICE_ACCOUNT / CHROME_SERVICE_ACCOUNT
# See scripts/publish-common.sh for secrets-file lookup (path-flexible)
# and PUBLISHING.md for the full runbook.
#
# Docs: https://developer.chrome.com/docs/webstore/using-api
#       https://developer.chrome.com/docs/webstore/service-accounts

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/publish-common.sh
source "$SCRIPT_DIR/scripts/publish-common.sh"

MODE="dry-run"
ONLINE=0
for arg in "$@"; do
  case "$arg" in
    --dry-run) MODE="dry-run" ;;
    --status) MODE="status" ;;
    --upload-only) MODE="upload-only" ;;
    --publish) MODE="publish" ;;
    --online) ONLINE=1 ;;
    -h|--help) sed -n '2,33p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "Unknown argument: $arg (try --help)" >&2; exit 2 ;;
  esac
done
if [ "$ONLINE" -eq 1 ] && [ "$MODE" != "dry-run" ]; then
  echo "--online only applies to --dry-run" >&2; exit 2
fi

VERSION="$(python3 -c "import json; print(json.load(open('$SCRIPT_DIR/chrome/manifest.json'))['version'])")"
PACKAGE_ZIP="$SCRIPT_DIR/dist/dynamics-365-text-resizer-${VERSION}-chrome.zip"

echo "→ Packaging and validating chrome/ (v$VERSION)..."
python3 "$SCRIPT_DIR/scripts/package.py" chrome --output "$PACKAGE_ZIP"

if [ "$MODE" = "dry-run" ] && [ "$ONLINE" -eq 0 ]; then
  echo "✓ Dry run complete: package is valid, nothing was uploaded."
  echo "  Next: ./publish-chrome.sh --status   (read-only store state)"
  exit 0
fi

# ── Credentials ─────────────────────────────────────────────────────────────
publish_load_secrets "$SCRIPT_DIR"
PUBLISHER_ID="${CWS_PUBLISHER_ID:-${CHROME_WEBSTORE_PUBLISHER_ID:-}}"
ITEM_ID="${CWS_ITEM_ID:-${CHROME_WEBSTORE_ITEM_DYNAMICS365TEXTRESIZER:-}}"
SERVICE_ACCOUNT="${CWS_SERVICE_ACCOUNT:-${CHROME_SERVICE_ACCOUNT:-}}"
CWS_PUBLISHER_ID="$PUBLISHER_ID" CWS_ITEM_ID="$ITEM_ID"
export CWS_PUBLISHER_ID CWS_ITEM_ID
publish_require CWS_PUBLISHER_ID CWS_ITEM_ID
case "$PUBLISHER_ID" in *[!A-Za-z0-9-]*) echo "Publisher ID has unexpected characters." >&2; exit 1 ;; esac
case "$ITEM_ID" in *[!A-Za-z0-9-]*) echo "Item ID has unexpected characters." >&2; exit 1 ;; esac

API_BASE="https://chromewebstore.googleapis.com"
RESOURCE="publishers/${PUBLISHER_ID}/items/${ITEM_ID}"
POLL_INTERVAL="${CWS_POLL_INTERVAL:-5}"
POLL_TIMEOUT="${CWS_POLL_TIMEOUT:-300}"

mint_access_token() {
  if [ -n "${CWS_ACCESS_TOKEN:-}" ]; then
    printf '%s' "$CWS_ACCESS_TOKEN"
    return 0
  fi
  [ -n "$SERVICE_ACCOUNT" ] || {
    echo "Set CWS_ACCESS_TOKEN (CI) or CWS_SERVICE_ACCOUNT/CHROME_SERVICE_ACCOUNT (local gcloud impersonation)." >&2
    return 1
  }
  case "$SERVICE_ACCOUNT" in
    *[!A-Za-z0-9.@-]*) echo "Service account has unexpected characters." >&2; return 1 ;;
  esac
  local gcloud_bin="${GCLOUD_BIN:-}"
  if [ -z "$gcloud_bin" ]; then
    if command -v gcloud >/dev/null 2>&1; then
      gcloud_bin="gcloud"
    elif [ -x "$HOME/google-cloud-sdk/bin/gcloud" ]; then
      gcloud_bin="$HOME/google-cloud-sdk/bin/gcloud"
    else
      echo "gcloud not found (PATH or ~/google-cloud-sdk/bin); set GCLOUD_BIN or CWS_ACCESS_TOKEN." >&2
      return 1
    fi
  fi
  local caller_token response
  caller_token="$("$gcloud_bin" auth print-access-token 2>/dev/null || true)"
  [ -n "$caller_token" ] || {
    echo "gcloud has no active login. In a real interactive terminal run:" >&2
    echo "  gcloud auth login --no-launch-browser" >&2
    return 1
  }
  response="$(publish_curl_bearer "$caller_token" -sS --fail-with-body -X POST \
    -H 'Content-Type: application/json' \
    -d '{"scope":["https://www.googleapis.com/auth/chromewebstore"]}' \
    "https://iamcredentials.googleapis.com/v1/projects/-/serviceAccounts/${SERVICE_ACCOUNT}:generateAccessToken")" || {
    echo "Service-account impersonation failed (response withheld). Check the" >&2
    echo "roles/iam.serviceAccountTokenCreator grant on the service account." >&2
    return 1
  }
  printf '%s' "$response" | python3 -c "import sys,json; print(json.load(sys.stdin).get('accessToken',''))"
}

echo "→ Obtaining short-lived access token..."
ACCESS_TOKEN="$(mint_access_token)"
[ -n "$ACCESS_TOKEN" ] || { echo "Failed to obtain an access token." >&2; exit 1; }
echo "✓ Access token obtained (not printed)"

fetch_status() {
  publish_curl_bearer "$ACCESS_TOKEN" -sS --fail-with-body \
    "${API_BASE}/v2/${RESOURCE}:fetchStatus"
}

echo "→ Fetching current store status..."
STATUS_RESP="$(fetch_status)"
printf '%s' "$STATUS_RESP" | python3 "$SCRIPT_DIR/scripts/chrome_status.py" summary
echo "manifest version: $VERSION"

if [ "$MODE" = "status" ] || [ "$MODE" = "dry-run" ]; then
  echo "✓ Read-only check complete; nothing was uploaded or submitted."
  exit 0
fi

# Refuse no-ops, downgrades, double submissions, and uploads while another
# revision/upload is in flight. Do not blindly retry a publish: this check
# is what makes a re-run after a timeout safe.
printf '%s' "$STATUS_RESP" | python3 "$SCRIPT_DIR/scripts/chrome_status.py" check-target "$VERSION"

echo "→ Uploading package..."
UPLOAD_RESP="$(publish_curl_bearer "$ACCESS_TOKEN" -sS --fail-with-body -X POST \
  -H 'Content-Type: application/zip' \
  --data-binary "@${PACKAGE_ZIP}" \
  "${API_BASE}/upload/v2/${RESOURCE}:upload")"
UPLOAD_STATE="$(printf '%s' "$UPLOAD_RESP" | python3 -c "import sys,json; print(json.load(sys.stdin).get('uploadState',''))")"
UPLOAD_VERSION="$(printf '%s' "$UPLOAD_RESP" | python3 -c "import sys,json; print(json.load(sys.stdin).get('crxVersion',''))")"
echo "  uploadState: ${UPLOAD_STATE:-<none>}"

# Async uploads report IN_PROGRESS; poll fetchStatus until the upload
# itself succeeds or fails. Never publish before SUCCEEDED.
deadline=$((SECONDS + POLL_TIMEOUT))
while [ "$UPLOAD_STATE" = "IN_PROGRESS" ] || [ "$UPLOAD_STATE" = "UPLOAD_IN_PROGRESS" ]; do
  if [ "$SECONDS" -ge "$deadline" ]; then
    echo "Upload still processing after ${POLL_TIMEOUT}s; check --status before retrying." >&2
    exit 1
  fi
  sleep "$POLL_INTERVAL"
  STATUS_RESP="$(fetch_status)"
  UPLOAD_STATE="$(printf '%s' "$STATUS_RESP" | python3 "$SCRIPT_DIR/scripts/chrome_status.py" upload-state)"
  echo "  uploadState: ${UPLOAD_STATE:-<none>}"
done
case "$UPLOAD_STATE" in
  SUCCEEDED) ;;
  FAILED|FAILURE)
    echo "Upload failed. Response:" >&2; echo "$UPLOAD_RESP" >&2; exit 1 ;;
  *)
    echo "Unexpected uploadState '${UPLOAD_STATE:-<none>}'; not proceeding. Check --status." >&2
    exit 1 ;;
esac
if [ -n "$UPLOAD_VERSION" ] && [ "$UPLOAD_VERSION" != "$VERSION" ]; then
  echo "Store reports uploaded crxVersion $UPLOAD_VERSION, expected $VERSION." >&2
  exit 1
fi
echo "✓ Upload succeeded (v$VERSION draft; not submitted yet)."

if [ "$MODE" = "upload-only" ]; then
  echo "Review the draft in the Developer Dashboard, then submit with:"
  echo "  ./publish-chrome.sh --publish"
  echo "(--publish re-uploads this exact deterministic package before"
  echo "submitting, so what goes to review is provably this zip.)"
  exit 0
fi

echo "→ Submitting for publish (DEFAULT_PUBLISH, blockOnWarnings)..."
PUBLISH_RESP="$(publish_curl_bearer "$ACCESS_TOKEN" -sS --fail-with-body -X POST \
  -H 'Content-Type: application/json' \
  -d '{"publishType":"DEFAULT_PUBLISH","blockOnWarnings":true}' \
  "${API_BASE}/v2/${RESOURCE}:publish")" || {
  echo "Publish call failed. Do NOT retry blindly: run --status first to" >&2
  echo "see whether the submission was recorded." >&2
  exit 1
}
WARNINGS="$(printf '%s' "$PUBLISH_RESP" | python3 "$SCRIPT_DIR/scripts/chrome_status.py" publish-warnings)"
if [ "$WARNINGS" != "0" ]; then
  echo "Publish returned $WARNINGS warning(s) despite blockOnWarnings; see above." >&2
  exit 1
fi
echo "$PUBLISH_RESP"

# submittedItemRevisionStatus is the new revision; publishedItemRevisionStatus
# keeps describing the old live one until review completes, so PENDING_REVIEW
# here is a successful submission, not a failure to become live instantly.
echo "→ Checking submission state..."
deadline=$((SECONDS + 60))
while :; do
  STATUS_RESP="$(fetch_status)"
  RESULT="$(printf '%s' "$STATUS_RESP" | python3 "$SCRIPT_DIR/scripts/chrome_status.py" post-publish "$VERSION")"
  echo "  $RESULT"
  case "$RESULT" in
    LIVE) echo "✓ v$VERSION is published and live."; break ;;
    REJECTED) echo "Submission rejected:" >&2; echo "$STATUS_RESP" >&2; exit 1 ;;
    PENDING:*)
      echo "✓ v$VERSION submitted; state ${RESULT#PENDING:} (Google review, not live yet)."
      break ;;
    *)
      if [ "$SECONDS" -ge "$deadline" ]; then
        echo "Submission state still unclear; check --status / dashboard before any retry." >&2
        echo "$STATUS_RESP" >&2
        exit 1
      fi
      sleep "$POLL_INTERVAL" ;;
  esac
done
printf '%s' "$STATUS_RESP" | python3 "$SCRIPT_DIR/scripts/chrome_status.py" summary
