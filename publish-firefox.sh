#!/usr/bin/env bash
# Firefox Add-ons (AMO) addons-server API v5.
# Credentials come from the environment or a secrets file outside the repo
# (scripts/publish-common.sh); never commit or print them. Auth is a fresh
# short-lived HS256 JWT minted per request.
#
# Usage:
#   ./publish-firefox.sh [--dry-run] <addon-slug> <package.zip> [notes]
#   --dry-run   validate the package only; no upload, no credentials needed
#   (without --dry-run this uploads AND creates a version for review --
#    there is no server-side validation-only mode in this script)
#
# Docs: https://mozilla.github.io/addons-server/topics/api/

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/publish-common.sh
source "$SCRIPT_DIR/scripts/publish-common.sh"

DRY_RUN=0
if [ "${1:-}" = "--dry-run" ]; then DRY_RUN=1; shift; fi

ADDON_SLUG="${1:?Usage: $0 [--dry-run] <addon-slug> <package.zip> [release-notes]}"
PACKAGE="${2:?Usage: $0 [--dry-run] <addon-slug> <package.zip> [release-notes]}"
NOTES="${3:-Automated release}"

python3 "$SCRIPT_DIR/scripts/package.py" --validate-zip "$PACKAGE" --browser firefox

if [ "$DRY_RUN" -eq 1 ]; then
  echo "✓ Dry run complete: package is valid, nothing was uploaded."
  exit 0
fi

publish_load_secrets "$SCRIPT_DIR"
publish_require MOZILLA_JWT_ISSUER MOZILLA_JWT_SECRET
case "$ADDON_SLUG" in *[!A-Za-z0-9._-]*) echo "Addon slug has unexpected characters." >&2; exit 1 ;; esac

API_BASE="https://addons.mozilla.org/api/v5"

make_jwt() {
  MOZILLA_JWT_ISSUER="$MOZILLA_JWT_ISSUER" MOZILLA_JWT_SECRET="$MOZILLA_JWT_SECRET" python3 - <<'PY'
import time, json, hmac, hashlib, base64, os, uuid

def b64url(data: bytes) -> bytes:
    return base64.urlsafe_b64encode(data).rstrip(b'=')

now = int(time.time())
header = {"alg": "HS256", "typ": "JWT"}
payload = {"iss": os.environ["MOZILLA_JWT_ISSUER"], "jti": str(uuid.uuid4()),
           "iat": now, "exp": now + 60}
h = b64url(json.dumps(header, separators=(",", ":")).encode())
p = b64url(json.dumps(payload, separators=(",", ":")).encode())
signing_input = h + b"." + p
sig = hmac.new(os.environ["MOZILLA_JWT_SECRET"].encode(), signing_input,
               hashlib.sha256).digest()
print((signing_input + b"." + b64url(sig)).decode())
PY
}

# JWT via stdin config so it never appears in argv.
amo_curl() {
  printf 'header = "Authorization: JWT %s"\n' "$(make_jwt)" | curl -K - "$@"
}

echo "→ Uploading package: $PACKAGE"
UPLOAD_BODY_FILE="$(mktemp)"
trap 'rm -f "$UPLOAD_BODY_FILE"' EXIT
UPLOAD_HTTP_CODE="$(amo_curl -sS -o "$UPLOAD_BODY_FILE" -w '%{http_code}' -X POST \
  "${API_BASE}/addons/upload/" \
  -F "upload=@${PACKAGE};type=application/zip" \
  -F "channel=listed")"
UPLOAD_RESP="$(cat "$UPLOAD_BODY_FILE")"
if [[ ! "$UPLOAD_HTTP_CODE" =~ ^2 ]]; then
  echo "Failed to create upload (HTTP $UPLOAD_HTTP_CODE). Response:" >&2
  echo "$UPLOAD_RESP" >&2
  exit 1
fi
UPLOAD_UUID="$(printf '%s' "$UPLOAD_RESP" | python3 -c "import sys,json; print(json.load(sys.stdin).get('uuid',''))")"
[ -n "$UPLOAD_UUID" ] || { echo "Upload response had no uuid." >&2; exit 1; }
echo "✓ Upload created: $UPLOAD_UUID"

echo "→ Waiting for validation..."
VALID=""
STATUS_RESP=""
for i in $(seq 1 30); do
  STATUS_RESP="$(amo_curl -sS "${API_BASE}/addons/upload/${UPLOAD_UUID}/")"
  PROCESSED="$(printf '%s' "$STATUS_RESP" | python3 -c "import sys,json; print(json.load(sys.stdin).get('processed', False))")"
  echo "  [$i/30] processed: $PROCESSED"
  if [ "$PROCESSED" = "True" ]; then
    VALID="$(printf '%s' "$STATUS_RESP" | python3 -c "import sys,json; print(json.load(sys.stdin).get('valid', False))")"
    break
  fi
  sleep 5
done
if [ "$VALID" != "True" ]; then
  echo "Upload did not pass validation (or timed out). Full response:" >&2
  echo "$STATUS_RESP" >&2
  exit 1
fi
echo "✓ Upload valid"

echo "→ Creating version on addon: $ADDON_SLUG"
VERSION_BODY="$(python3 -c "
import json, sys
print(json.dumps({'upload': sys.argv[1], 'release_notes': {'en-US': sys.argv[2]}}))
" "$UPLOAD_UUID" "$NOTES")"
VERSION_BODY_FILE="$(mktemp)"
trap 'rm -f "$UPLOAD_BODY_FILE" "$VERSION_BODY_FILE"' EXIT
VERSION_HTTP_CODE="$(amo_curl -sS -o "$VERSION_BODY_FILE" -w '%{http_code}' -X POST \
  "${API_BASE}/addons/addon/${ADDON_SLUG}/versions/" \
  -H "Content-Type: application/json" \
  -d "$VERSION_BODY")"
VERSION_RESP="$(cat "$VERSION_BODY_FILE")"
if [[ ! "$VERSION_HTTP_CODE" =~ ^2 ]]; then
  echo "Version creation failed (HTTP $VERSION_HTTP_CODE). Full response:" >&2
  echo "$VERSION_RESP" >&2
  exit 1
fi
VERSION_NUM="$(printf '%s' "$VERSION_RESP" | python3 -c "import sys,json; print(json.load(sys.stdin).get('version',''))")"
echo "✓ Version ${VERSION_NUM} submitted for review (HTTP $VERSION_HTTP_CODE)."
