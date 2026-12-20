# Shared helpers for publish-chrome.sh / publish-edge.sh / publish-firefox.sh.
# Sourced, not executed. No secret values live in this file.
#
# Credential resolution, highest precedence first:
#   1. Variables already in the environment (GitHub Actions secrets/vars,
#      or exported by hand). These are never overwritten by a secrets file.
#   2. $SECRETS_FILE, if set (must exist).
#   3. ../.secrets.env relative to the repo root -- i.e. the parent folder
#      holding the sibling project repos, on whatever drive/mount that is
#      (~/tools/..., /mnt/c/tools/..., /mnt/d/tools/... all work; nothing
#      here hardcodes a machine-specific path).
#   4. ${XDG_CONFIG_HOME:-$HOME/.config}/ibaciu6/.secrets.env
# If none exists and the environment already carries what a script needs,
# that is fine (CI). Scripts fail with the missing variable names only.

PUBLISH_KNOWN_VARS="
CWS_ACCESS_TOKEN CWS_PUBLISHER_ID CWS_ITEM_ID CWS_SERVICE_ACCOUNT
CHROME_SERVICE_ACCOUNT CHROME_WEBSTORE_PUBLISHER_ID
CHROME_WEBSTORE_ITEM_DYNAMICS365TEXTRESIZER
EDGE_CLIENT_ID EDGE_API_KEY EDGE_PRODUCT_ID EDGE_PRODUCT_ID_DYNAMICS365TEXTRESIZER
MOZILLA_JWT_ISSUER MOZILLA_JWT_SECRET AMO_SLUG AMO_SLUG_DYNAMICS365TEXTRESIZER
"

# publish_load_secrets <repo-root>
publish_load_secrets() {
  local root="$1" file="" var
  if [ -n "${SECRETS_FILE:-}" ]; then
    file="$SECRETS_FILE"
    [ -f "$file" ] || { echo "SECRETS_FILE does not exist: $file" >&2; return 1; }
  elif [ -f "$root/../.secrets.env" ]; then
    file="$root/../.secrets.env"
  elif [ -f "${XDG_CONFIG_HOME:-$HOME/.config}/ibaciu6/.secrets.env" ]; then
    file="${XDG_CONFIG_HOME:-$HOME/.config}/ibaciu6/.secrets.env"
  else
    return 0
  fi

  # Snapshot pre-set variables so the environment wins over the file.
  local saved_names=() saved_values=()
  for var in $PUBLISH_KNOWN_VARS; do
    if [ -n "${!var:-}" ]; then
      saved_names+=("$var")
      saved_values+=("${!var}")
    fi
  done
  # shellcheck disable=SC1090
  source "$file"
  local i
  for i in "${!saved_names[@]}"; do
    printf -v "${saved_names[$i]}" '%s' "${saved_values[$i]}"
    export "${saved_names[$i]}"
  done
}

# publish_require <var>... -- fail naming every missing/empty variable.
publish_require() {
  local var missing=()
  for var in "$@"; do
    [ -n "${!var:-}" ] || missing+=("$var")
  done
  if [ "${#missing[@]}" -gt 0 ]; then
    echo "Missing required environment variable(s): ${missing[*]}" >&2
    echo "Set them in the environment (CI secrets/vars) or in a secrets file" >&2
    echo "(see PUBLISHING.md). Values are never printed." >&2
    return 1
  fi
}

# publish_curl_bearer <token> <curl-args...>
# The Authorization header goes through curl's stdin config, never argv,
# so the token does not show up in `ps` output or shell traces.
publish_curl_bearer() {
  local token="$1"; shift
  case "$token" in
    *[!A-Za-z0-9._~+/=-]*)
      echo "Refusing to use a token with unexpected characters." >&2
      return 1 ;;
  esac
  printf 'header = "Authorization: Bearer %s"\n' "$token" | curl -K - "$@"
}
