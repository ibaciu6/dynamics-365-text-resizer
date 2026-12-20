#!/usr/bin/env bash
# Microsoft Edge Add-ons Publish API v1.1 (API-key auth, no OAuth/tenant).
# Credentials come from the environment or a secrets file outside the repo
# (scripts/publish-common.sh); never commit or print them.
#
# Usage:
#   ./publish-edge.sh [--dry-run] <product-id> <package.zip> [notes]
#   --dry-run   validate the package only; no upload, no credentials needed
#
# Docs: https://learn.microsoft.com/en-us/microsoft-edge/extensions/update/api/using-addons-api

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/publish-common.sh
source "$SCRIPT_DIR/scripts/publish-common.sh"

DRY_RUN=0
if [ "${1:-}" = "--dry-run" ]; then DRY_RUN=1; shift; fi

PRODUCT_ID="${1:?Usage: $0 [--dry-run] <product-id> <package.zip> [notes]}"
PACKAGE="${2:?Usage: $0 [--dry-run] <product-id> <package.zip> [notes]}"
NOTES="${3:-Automated package update}"

# Edge accepts the Chrome MV3 package unchanged, so validate as chrome.
python3 "$SCRIPT_DIR/scripts/package.py" --validate-zip "$PACKAGE" --browser chrome

if [ "$DRY_RUN" -eq 1 ]; then
  echo "✓ Dry run complete: package is valid, nothing was uploaded."
  exit 0
fi

publish_load_secrets "$SCRIPT_DIR"
publish_require EDGE_CLIENT_ID EDGE_API_KEY
case "$PRODUCT_ID" in *[!A-Za-z0-9-]*) echo "Product ID has unexpected characters." >&2; exit 1 ;; esac

API_BASE="https://api.addons.microsoftedge.microsoft.com"
# Headers via stdin config so the API key never appears in argv.
edge_curl() {
  printf 'header = "Authorization: ApiKey %s"\nheader = "X-ClientID: %s"\n' \
    "$EDGE_API_KEY" "$EDGE_CLIENT_ID" | curl -K - "$@"
}

echo "→ Uploading package: $PACKAGE"
UPLOAD_HEADERS="$(mktemp)"
trap 'rm -f "$UPLOAD_HEADERS"' EXIT
UPLOAD_STATUS_CODE="$(edge_curl -sS -D "$UPLOAD_HEADERS" -o /dev/null -w '%{http_code}' -X POST \
  "${API_BASE}/v1/products/${PRODUCT_ID}/submissions/draft/package" \
  -H "Content-Type: application/zip" \
  -T "${PACKAGE}")"
if [ "$UPLOAD_STATUS_CODE" != "202" ]; then
  echo "Upload failed (HTTP $UPLOAD_STATUS_CODE). Response headers:" >&2
  cat "$UPLOAD_HEADERS" >&2
  exit 1
fi
# Location is a bare operation-ID GUID, not a path.
OPERATION_ID="$(grep -i '^location:' "$UPLOAD_HEADERS" | sed -E 's/^[Ll]ocation:[[:space:]]*//' | tr -d '\r')"
[ -n "$OPERATION_ID" ] || { echo "No operation ID in upload response headers." >&2; exit 1; }
echo "✓ Upload accepted (202), operation ID: $OPERATION_ID"

poll_operation() {
  local url="$1" label="$2" i resp status
  for i in $(seq 1 30); do
    resp="$(edge_curl -sS "$url")"
    status="$(printf '%s' "$resp" | python3 -c "import sys,json; print(json.load(sys.stdin).get('status',''))")"
    echo "  [$i/30] $label status: $status"
    case "$status" in
      Succeeded) return 0 ;;
      Failed) echo "$label failed:" >&2; echo "$resp" >&2; return 1 ;;
      *) sleep 10 ;;
    esac
  done
  echo "Timed out waiting for $label." >&2
  return 1
}

echo "→ Polling package processing status..."
poll_operation "${API_BASE}/v1/products/${PRODUCT_ID}/submissions/draft/package/operations/${OPERATION_ID}" "package"
echo "✓ Package processed"

echo "→ Publishing submission..."
NOTES_JSON="$(python3 -c "import json,sys; print(json.dumps({'notes': sys.argv[1]}))" "$NOTES")"
PUBLISH_HEADERS="$(mktemp)"
trap 'rm -f "$UPLOAD_HEADERS" "$PUBLISH_HEADERS"' EXIT
PUBLISH_STATUS_CODE="$(edge_curl -sS -D "$PUBLISH_HEADERS" -o /dev/null -w '%{http_code}' -X POST \
  "${API_BASE}/v1/products/${PRODUCT_ID}/submissions" \
  -H "Content-Type: application/json" \
  -d "$NOTES_JSON")"
if [ "$PUBLISH_STATUS_CODE" != "202" ]; then
  echo "Publish request failed (HTTP $PUBLISH_STATUS_CODE). Response headers:" >&2
  cat "$PUBLISH_HEADERS" >&2
  exit 1
fi
PUBLISH_OP_ID="$(grep -i '^location:' "$PUBLISH_HEADERS" | sed -E 's/^[Ll]ocation:[[:space:]]*//' | tr -d '\r')"
echo "✓ Publish submitted (202). Operation ID: ${PUBLISH_OP_ID:-<none returned>}"
if [ -n "$PUBLISH_OP_ID" ]; then
  echo "→ Polling publish status..."
  poll_operation "${API_BASE}/v1/products/${PRODUCT_ID}/submissions/operations/${PUBLISH_OP_ID}" "publish"
  echo "✓ Published."
fi
echo "  Review progress in Partner Center for product $PRODUCT_ID."
