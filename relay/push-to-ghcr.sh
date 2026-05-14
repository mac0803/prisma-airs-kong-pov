#!/usr/bin/env bash
# Run this on ANY machine NOT behind the Palo Alto firewall (home laptop,
# cloud VM, colleague's machine, etc.). It pulls the official images from
# Docker Hub and pushes them into your GHCR namespace so WSL can pull from
# GitHub's CDN instead of Cloudflare R2.
#
# Prerequisites on the relay machine:
#   - Docker (any version)
#   - A GitHub PAT with scope:  write:packages  read:packages
#     Create at: https://github.com/settings/tokens/new
#
# Usage:
#   export GITHUB_USER=your-github-username-or-org
#   export GITHUB_TOKEN=ghp_xxxxxxxxxxxxxxxxxxxx
#   bash push-to-ghcr.sh
#
# Optional overrides:
#   KONG_VERSION=3.14.0.2  (default)
#   PG_VERSION=16           (default)
#   PLATFORM=linux/amd64   (default — matches WSL2 x86-64)
set -euo pipefail

# ── Required ───────────────────────────────────────────────────────────────────
: "${GITHUB_USER:?  ERROR: export GITHUB_USER=your-github-username}"
: "${GITHUB_TOKEN:? ERROR: export GITHUB_TOKEN=ghp_...  (write:packages scope)}"

# ── Optional ───────────────────────────────────────────────────────────────────
KONG_VERSION="${KONG_VERSION:-3.14.0.2}"
PG_VERSION="${PG_VERSION:-16}"
PLATFORM="${PLATFORM:-linux/amd64}"

REGISTRY="ghcr.io/${GITHUB_USER}"

# ── Functions ──────────────────────────────────────────────────────────────────
log()   { echo ""; echo "==> $*"; }
relay() {
  local src="$1" dst="$2"
  log "Pull   ${src}"
  docker pull --platform "${PLATFORM}" "${src}"
  log "Tag    ${src}  →  ${dst}"
  docker tag "${src}" "${dst}"
  log "Push   ${dst}"
  docker push "${dst}"
  echo "    OK  ${dst}"
}

# ── Main ───────────────────────────────────────────────────────────────────────
log "Authenticating with ghcr.io as '${GITHUB_USER}'"
echo "${GITHUB_TOKEN}" | docker login ghcr.io -u "${GITHUB_USER}" --password-stdin

relay "kong/kong-gateway:${KONG_VERSION}"  "${REGISTRY}/kong-gateway:${KONG_VERSION}"
relay "postgres:${PG_VERSION}"             "${REGISTRY}/postgres:${PG_VERSION}"

echo ""
echo "========================================================"
echo " All images pushed. Now set these in your WSL .env:"
echo ""
echo "   GHCR_USER=${GITHUB_USER}"
echo "   KONG_VERSION=${KONG_VERSION}"
echo "   PG_VERSION=${PG_VERSION}"
echo ""
echo " Then run:  bash relay/wsl-login.sh"
echo "========================================================"
