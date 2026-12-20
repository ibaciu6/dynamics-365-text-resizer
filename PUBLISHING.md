# Publishing runbook

How releases reach the Chrome Web Store, Microsoft Edge Add-ons, and
Firefox Add-ons (AMO). This file lives at the repo root, not in `docs/`,
because `docs/` is the public GitHub Pages site.

**No secret values belong in this repo** — not in scripts, docs, workflow
files, or commit messages. IDs and credentials are supplied at runtime
from the environment or a secrets file outside the repo. The scripts
never print credential values and pass auth headers to `curl` via stdin
config, so tokens do not appear in process lists.

## Layout (path-flexible)

Nothing assumes a specific drive or mount. The only structural assumption
is that the project repos are siblings in one parent folder, with the
shared secrets file and the local one-shot wrapper in that parent:

```
<parent>/                       # e.g. ~/tools/ibaciu6, /mnt/c/tools/ibaciu6,
                                #      /mnt/d/tools/ibaciu6 -- any of these
  .secrets.env                  # local only, never committed
  publish-dynamics-365-text-resizer.sh   # local one-shot wrapper
  dynamics-365-text-resizer/    # this repo
  headermod/                    # sibling project
```

Set one variable per machine and every command below works unchanged:

```bash
# Pick whichever matches the machine you are on:
export IBACIU6_DIR="$HOME/tools/ibaciu6"
# export IBACIU6_DIR="/mnt/c/tools/ibaciu6"
# export IBACIU6_DIR="/mnt/d/tools/ibaciu6"
cd "$IBACIU6_DIR/dynamics-365-text-resizer"
```

## Credential resolution

Highest precedence first (implemented in `scripts/publish-common.sh`):

1. Variables already in the environment — GitHub Actions secrets/variables,
   or exported by hand. A secrets file never overwrites these.
2. `$SECRETS_FILE`, if set (must exist).
3. `../.secrets.env` relative to this repo (the parent folder above).
4. `${XDG_CONFIG_HOME:-$HOME/.config}/ibaciu6/.secrets.env`.

If no file exists and the environment carries what a script needs, that is
fine — that is the CI case. Missing variables are reported by name only.

| Store | Variables |
| --- | --- |
| Chrome | `CWS_PUBLISHER_ID`, `CWS_ITEM_ID`, `CWS_SERVICE_ACCOUNT`, optional `CWS_ACCESS_TOKEN`. Legacy names still accepted: `CHROME_WEBSTORE_PUBLISHER_ID`, `CHROME_WEBSTORE_ITEM_DYNAMICS365TEXTRESIZER`, `CHROME_SERVICE_ACCOUNT`. |
| Edge | `EDGE_CLIENT_ID`, `EDGE_API_KEY` (+ product ID argument; the wrapper reads `EDGE_PRODUCT_ID_DYNAMICS365TEXTRESIZER`). |
| Firefox | `MOZILLA_JWT_ISSUER`, `MOZILLA_JWT_SECRET` (+ slug argument; the wrapper reads `AMO_SLUG_DYNAMICS365TEXTRESIZER`). |

Publisher/item/product IDs are identifiers, not credentials, but they are
still kept out of the repo and supplied as variables. The actual secrets
are the Edge API key and the Mozilla JWT secret. For Chrome there is **no
stored secret at all** in the supported flows (see below).

## Chrome Web Store (API v2, service account)

Auth is short-lived tokens only. Two supported ways to get one:

- **CI (preferred):** GitHub OIDC → Google Workload Identity Federation →
  `google-github-actions/auth` with `token_format: access_token` and scope
  `https://www.googleapis.com/auth/chromewebstore`, impersonating the
  service account that is linked to the publisher in the Developer
  Dashboard (Settings → Management → **Service account** — that specific
  field, not Trusted testers or Members; only one service account per
  publisher). The token is passed to the script as `CWS_ACCESS_TOKEN`.
  No service-account JSON key is created or stored anywhere.
- **Local:** `gcloud auth login` (real interactive terminal) as an identity
  holding `roles/iam.serviceAccountTokenCreator` on that service account.
  The script mints a scoped token via the IAM Credentials REST API.
  Do not replace this with
  `gcloud auth print-access-token --impersonate-service-account=... --scopes=...`:
  gcloud silently ignores `--scopes` for impersonated credentials and
  mints a broad `cloud-platform` token, which the store rejects with
  `ACCESS_TOKEN_SCOPE_INSUFFICIENT`.

The old personal OAuth client/refresh-token flow is dead (revoked) and is
deliberately not supported. Do not resurrect it, and do not create a
service-account private key as a shortcut.

### Modes

```bash
./publish-chrome.sh                    # dry run (default): package + validate only
./publish-chrome.sh --dry-run --online # + read-only fetchStatus
./publish-chrome.sh --status           # read-only fetchStatus
./publish-chrome.sh --upload-only      # upload draft, do not submit
./publish-chrome.sh --publish          # upload + submit (DEFAULT_PUBLISH,
                                       # blockOnWarnings: true)
```

Behaviour that keeps this safe:

- Packaging is an explicit allowlist (`scripts/package.py`): deterministic
  zip, `manifest.json` at the root, manifest/version/reference checks, and
  any unexpected file in `chrome/` (secrets, stray output) fails the build
  instead of shipping.
- Before uploading, `fetchStatus` is checked and the run refuses if the
  manifest version is not newer than the published version, if any
  revision is already submitted (including this same version — so a re-run
  after a timeout cannot double-submit), if another upload is still
  processing, or if the item is warned/taken down.
- Async uploads (`uploadState: IN_PROGRESS`) are polled via `fetchStatus`
  until `SUCCEEDED`/`FAILED`; publish is never called before success.
- Publish uses `blockOnWarnings: true`; warnings fail the run.
- After submitting, `PENDING_REVIEW` is reported as *submitted, not live*.
  The published revision keeps describing the old version until Google's
  review completes. Never retry a publish blindly after a failure — run
  `--status` first.
- `--publish` re-uploads the exact deterministic package even after an
  `--upload-only` run, so what enters review is provably the validated zip.

### GitHub Actions (workflow patch)

`.github/workflows/ci.yml` (checks + dry-run packaging on push/PR) and
`.github/workflows/publish-chrome.yml` (manual `workflow_dispatch`:
`dry-run` / `status` / `upload-only` / `publish`) are delivered as a patch
to apply from a local clone, because the automation identity used to open
the PR cannot push workflow files.

One-time setup before the first non-dry-run dispatch:

1. Repository **variables** (not secrets): `CWS_WIF_PROVIDER`
   (`projects/<number>/locations/global/workloadIdentityPools/<pool>/providers/<provider>`),
   `CWS_SERVICE_ACCOUNT`, `CWS_PUBLISHER_ID`, `CWS_ITEM_ID`.
2. Google Cloud: enable `chromewebstore.googleapis.com`,
   `iamcredentials.googleapis.com`, and `sts.googleapis.com`; create a
   workload identity pool + GitHub OIDC provider whose attribute condition
   restricts tokens to this repository (and ideally the
   `chrome-web-store` environment / release refs); grant the federated
   principal `roles/iam.workloadIdentityUser` on the existing service
   account. The service account needs no other IAM roles — its store power
   comes from the Developer Dashboard link. Note the `chromewebstore`
   scope covers every item of the publisher, so the WIF condition and the
   environment gate are the real boundaries.
3. GitHub: create the `chrome-web-store` environment with a required
   reviewer **before** dispatching `publish`, so submission waits for a
   human approval. The workflow also serialises runs with a concurrency
   group and requires the dispatch input `confirm_version` to match the
   manifest version for `publish`.

## Edge and Firefox

```bash
./publish-edge.sh --dry-run "$EDGE_PRODUCT_ID_DYNAMICS365TEXTRESIZER" dist/<...>-edge.zip
./publish-firefox.sh --dry-run "$AMO_SLUG_DYNAMICS365TEXTRESIZER" dist/<...>-firefox.zip
```

`--dry-run` validates the package only and needs no credentials. Without
it, both scripts upload **and** submit (Edge: draft package → publish;
Firefox: upload → create version). There is no server-side
validation-only mode — earlier notes claiming otherwise were wrong for
Firefox. Both validate the zip against the same allowlist before upload,
so a zip built by hand with stray files is rejected. Edge uses the Chrome
MV3 package unchanged; there is no `edge/` source folder.

## Releasing a version (supervised)

1. Bump `version` in both `chrome/manifest.json` and
   `firefox/manifest.json`, update `CHANGELOG.md`, commit, push.
2. `node scripts/check.mjs && python3 scripts/test_publish.py`
3. `./publish-chrome.sh --dry-run` and `./publish-chrome.sh --status`
   (confirm the store's published version is older than the manifest).
4. `./publish-chrome.sh --upload-only`, eyeball the draft in the
   Developer Dashboard.
5. Submit all three stores with the local wrapper (it re-uploads the same
   Chrome package and submits, then Edge, then Firefox):

   ```bash
   bash "$IBACIU6_DIR/publish-dynamics-365-text-resizer.sh"
   ```

   Or submit Chrome alone with `./publish-chrome.sh --publish` and do
   Edge/Firefox individually. **Do not run the wrapper after submitting
   Chrome individually** — the Chrome step will correctly refuse the
   already-submitted version and the wrapper will stop before Edge/Firefox.
6. Verify with `./publish-chrome.sh --status`: expect the new version
   under `submitted:` (`PENDING_REVIEW`) and the old one still
   `published:` until review completes. Check Partner Center and AMO
   similarly; "submitted" is not "live" on any store.

## Troubleshooting

- `403 ACCESS_TOKEN_SCOPE_INSUFFICIENT` — a token minted without the
  `chromewebstore` scope (see the gcloud `--scopes` quirk above).
- `403 PERMISSION_DENIED` on the item — the service account is not in the
  Dashboard's **Service account** field for this publisher (Trusted
  testers / Members do not grant API access), or the item belongs to a
  different publisher.
- Impersonation `403 iam.serviceAccounts.getAccessToken denied` right
  after granting the role — IAM propagation; wait a minute and retry.
- "already submitted" / "not older than published" refusals are the
  safeguards working. Check `--status` and the dashboard; bump the
  version for a genuinely new release. AMO and Edge likewise reject
  re-submitting a live version number.
- A draft in a bad state: Chrome submissions can be cancelled in the
  dashboard; Edge has no discard API (Partner Center UI only); an
  unattached AMO upload needs no cleanup.
