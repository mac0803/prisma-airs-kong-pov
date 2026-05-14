#!/usr/bin/env bash
# Run this ONCE inside WSL 2 after pushing images with push-to-ghcr.sh.
# It configures Docker to authenticate with ghcr.io using a read-only PAT
# so `docker compose up` can pull from GitHub instead of Cloudflare R2.
#
# Prerequisites:
#   - A GitHub PAT with scope:  read:packages
#     (a separate, read-only token from the one used to push is best practice)
#     Create at: https://github.com/settings/tokens/new
#
# Usage:
#   export GITHUB_USER=your-github-username-or-org
#   export GITHUB_TOKEN=ghp_xxxxxxxxxxxxxxxxxxxx   # read:packages only
#   export KONG_VERSION=3.14.0.2                    # must match what you pushed
#   bash relay/wsl-login.sh
set -euo pipefail

: "${GITHUB_USER:?  ERROR: export GITHUB_USER=your-github-username}"
: "${GITHUB_TOKEN:? ERROR: export GITHUB_TOKEN=ghp_...  (read:packages scope)}"
KONG_VERSION="${KONG_VERSION:-3.14.0.2}"

# ── 1. Detect credential store ─────────────────────────────────────────────────
CREDS_STORE=$(python3 -c "
import json, pathlib, sys
cfg = pathlib.Path.home() / '.docker' / 'config.json'
if cfg.exists():
    d = json.loads(cfg.read_text())
    print(d.get('credsStore', d.get('credStore', 'none')))
else:
    print('none')
" 2>/dev/null || echo "none")

echo "Docker credential store: ${CREDS_STORE}"

if [[ "${CREDS_STORE}" == "desktop" ]]; then
  # Docker Desktop WSL integration — credentials are managed by the Windows
  # Credential Manager through the Desktop daemon. Plain docker login works.
  echo "Using Docker Desktop credential store (Windows Credential Manager)."
elif [[ "${CREDS_STORE}" == "secretservice" || "${CREDS_STORE}" == "pass" ]]; then
  echo "Using system credential helper: ${CREDS_STORE}"
else
  # Native Docker Engine in WSL without a credential helper.
  # Credentials will be base64-encoded in ~/.docker/config.json.
  # This is acceptable for a dev PoC; rotate the PAT when done.
  echo "No credential helper detected — credentials will be stored in ~/.docker/config.json"
  echo "(base64-encoded, not encrypted — use a read-only PAT with minimal scope)"
fi

# ── 2. Log in ──────────────────────────────────────────────────────────────────
echo ""
echo "==> Logging in to ghcr.io as '${GITHUB_USER}'"
echo "${GITHUB_TOKEN}" | docker login ghcr.io -u "${GITHUB_USER}" --password-stdin

# ── 3. Verify the entry was written ────────────────────────────────────────────
CONFIG_FILE="${HOME}/.docker/config.json"
if [[ -f "${CONFIG_FILE}" ]] && grep -q "ghcr.io" "${CONFIG_FILE}"; then
  echo "    ghcr.io entry confirmed in ${CONFIG_FILE}"
else
  echo "WARNING: ghcr.io not found in ${CONFIG_FILE}"
  echo "  If you are using Docker Desktop, open Docker Desktop -> Settings -> Docker Engine"
  echo "  and confirm WSL integration is enabled for this distro."
fi

# ── 4. Smoke-test: manifest fetch (no blob download, no Cloudflare contact) ────
echo ""
echo "==> Verifying registry access (manifest only, no blob pull)..."

PG_VERSION="${PG_VERSION:-16}"
FAIL=0

check_image() {
  local img="$1"
  if docker manifest inspect "${img}" > /dev/null 2>&1; then
    echo "    OK  ${img}"
  else
    echo "    FAIL  ${img}"
    echo "          Image not found — run relay/push-to-ghcr.sh on an unrestricted machine first."
    FAIL=1
  fi
}

check_image "ghcr.io/${GITHUB_USER}/kong-gateway:${KONG_VERSION}"
check_image "ghcr.io/${GITHUB_USER}/postgres:${PG_VERSION}"

if [[ "${FAIL}" -eq 1 ]]; then
  echo ""
  echo "One or more images are missing from GHCR. Push them first:"
  echo "  export GITHUB_USER=${GITHUB_USER} KONG_VERSION=${KONG_VERSION} PG_VERSION=${PG_VERSION}"
  echo "  export GITHUB_TOKEN=ghp_...   # write:packages scope"
  echo "  bash relay/push-to-ghcr.sh"
  exit 1
fi

echo ""
echo "Login complete. You can now run:"
echo "  docker compose --env-file .env up -d"
