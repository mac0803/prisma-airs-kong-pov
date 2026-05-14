#!/usr/bin/env bash
# deploy_pov.sh — Kong Hybrid Mode + Prisma AIRS POV — End-to-End Deployment
#
# Phases:
#   0  Secret scan   — abort if hardcoded secrets are detected in source files
#   1  Environment   — load .env; prompt for any missing required variables
#   2  Prerequisites — verify docker, docker compose, deck, gh, git
#   3  GHCR login    — authenticate Docker for image pull (works behind Prisma Access)
#   4  Kong DP       — docker compose up with health-check loop
#   5  decK sync     — substitute env vars, then push declarative state to Konnect
#   6  GitHub        — git init, gh repo create, push sanitized package
#   7  Smoke test    — optional curl of the /llm/v1/chat endpoint
#
# Usage:
#   cp .env.example .env   # fill in all values first
#   bash deploy_pov.sh [OPTIONS]
#
# Options:
#   --skip-scan      Bypass secret scan (not safe for GitHub push)
#   --skip-docker    Skip Kong DP docker compose (decK-only run)
#   --skip-deck      Skip decK sync
#   --skip-github    Skip GitHub repo creation and push
#   --smoke-test     Send a test LLM request after deployment
#   --help           Show this help
#
# WSL / Prisma Access Browser note:
#   If gh auth status shows "not logged in", authenticate with the device flow:
#     gh auth login --hostname github.com --git-protocol https --web
#   When the browser URL appears, run:
#     wslview "https://github.com/login/device"
#   then enter the one-time code shown in the terminal.

set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# ─── Colours ──────────────────────────────────────────────────────────────────
RED='\033[0;31m'; YELLOW='\033[1;33m'; GREEN='\033[0;32m'
CYAN='\033[0;36m'; BOLD='\033[1m'; NC='\033[0m'

log()    { echo -e "${CYAN}[INFO]${NC}  $*"; }
warn()   { echo -e "${YELLOW}[WARN]${NC}  $*"; }
error()  { echo -e "${RED}[ERROR]${NC} $*" >&2; }
ok()     { echo -e "${GREEN}[ OK ]${NC}  $*"; }
header() { echo -e "\n${BOLD}${CYAN}━━━━━━  $*  ━━━━━━${NC}"; }
die()    { error "$*"; exit 1; }

# ─── Argument parsing ─────────────────────────────────────────────────────────
SKIP_SCAN=false; SKIP_DOCKER=false; SKIP_DECK=false
SKIP_GITHUB=false; RUN_SMOKE=false

for arg in "$@"; do
  case "$arg" in
    --skip-scan)   SKIP_SCAN=true ;;
    --skip-docker) SKIP_DOCKER=true ;;
    --skip-deck)   SKIP_DECK=true ;;
    --skip-github) SKIP_GITHUB=true ;;
    --smoke-test)  RUN_SMOKE=true ;;
    --help)        grep '^#' "$0" | head -28 | sed 's/^# \?//'; exit 0 ;;
    *)             warn "Unknown option: $arg" ;;
  esac
done

# ─────────────────────────────────────────────────────────────────────────────
# PHASE 0 — Secret Scan
# Ensure no real credentials are baked into committed YAML/JSON/Lua/shell files.
# ─────────────────────────────────────────────────────────────────────────────
header "PHASE 0 — Secret Scan"

if [[ "$SKIP_SCAN" == "true" ]]; then
  warn "--skip-scan active. Secret scan BYPASSED."
  warn "Do NOT push to GitHub without a clean scan."
else
  SCAN_FAILED=false

  # Files to scan: yaml/yml/json/lua/sh/md — exclude certs/ and .env (those are gitignored)
  mapfile -t SCAN_FILES < <(find "${SCRIPT_DIR}" \
    -type f \
    \( -name "*.yaml" -o -name "*.yml" -o -name "*.json" \
       -o -name "*.lua" -o -name "*.sh"  -o -name "*.md" \) \
    ! -path "*/certs/*" \
    ! -path "*/.git/*" \
    ! -name ".env" \
    2>/dev/null)

  scan_pattern() {
    local label="$1"
    local pattern="$2"
    local hits
    hits=$(printf '%s\n' "${SCAN_FILES[@]}" | \
      xargs grep -lP "${pattern}" 2>/dev/null || true)
    if [[ -n "$hits" ]]; then
      error "SECRET FOUND — ${label}"
      while IFS= read -r f; do
        error "  File: ${f}"
        grep -nP "${pattern}" "${f}" 2>/dev/null | head -3 \
          | sed 's/\(.\{80\}\).*/\1 [truncated]/' \
          | while IFS= read -r line; do error "    ${line}"; done
      done <<< "$hits"
      SCAN_FAILED=true
    fi
  }

  scan_pattern "RSA/GCP Private Key"          "BEGIN (RSA |EC )?PRIVATE KEY"
  scan_pattern "Prisma AIRS API key (pan-token)" 'x.pan.token[^A-Za-z0-9]{1,5}[A-Za-z0-9]{35,}'
  scan_pattern "Inline YAML api_key value"    'api_key:\s+[A-Za-z0-9+/]{30,}'
  scan_pattern "Kong Konnect PAT"             'kpat_[A-Za-z0-9]{20,}'
  scan_pattern "GitHub PAT"                   'ghp_[A-Za-z0-9]{36}'
  scan_pattern "AWS Access Key"               'AKIA[0-9A-Z]{16}'
  scan_pattern "GCP service_account type"     '"type"\s*:\s*"service_account"'

  if [[ "$SCAN_FAILED" == "true" ]]; then
    error ""
    error "Secret scan FAILED. Sanitize the files listed above before proceeding."
    error "Replace real values with the \${ENV_VAR} placeholders defined in .env.example."
    error ""
    error "To skip (NOT safe for GitHub push): bash deploy_pov.sh --skip-scan"
    exit 1
  fi
  ok "Secret scan passed — no hardcoded secrets detected."
fi

# ─────────────────────────────────────────────────────────────────────────────
# PHASE 1 — Environment Configuration
# ─────────────────────────────────────────────────────────────────────────────
header "PHASE 1 — Environment Configuration"

ENV_FILE="${SCRIPT_DIR}/.env"
if [[ -f "$ENV_FILE" ]]; then
  log "Loading ${ENV_FILE}"
  set -a
  # shellcheck source=/dev/null
  source "$ENV_FILE"
  set +a
else
  warn ".env not found — will prompt for required values."
  warn "Create it from .env.example to skip prompts: cp .env.example .env"
fi

# Prompt helper: reads from stdin only if variable is empty/unset
require_var() {
  local var="$1" desc="$2" secret="${3:-false}"
  if [[ -z "${!var:-}" ]]; then
    if [[ "$secret" == "true" ]]; then
      IFS= read -rsp "  ${desc} [${var}]: " "${var}"; echo
    else
      IFS= read -rp  "  ${desc} [${var}]: " "${var}"
    fi
    export "${var?}"
  else
    [[ "$secret" == "true" ]] \
      && log "${var} = [set]" \
      || log "${var} = ${!var}"
  fi
}

log "Checking required variables..."
require_var GHCR_USER            "GitHub username / org (for GHCR image pull)"
require_var GITHUB_TOKEN         "GitHub PAT (read:packages scope)" true
require_var KONG_VERSION         "Kong Gateway version (e.g. 3.14.0.2)"
require_var KONNECT_TOKEN        "Kong Konnect Personal Access Token (kpat_...)" true
require_var KONNECT_CP_NAME      "Konnect Control Plane name"
require_var KONNECT_CP_ENDPOINT  "Konnect CP endpoint  (e.g. xxxxxxxxxx.us.cp.konghq.com:443)"
require_var KONNECT_TP_ENDPOINT  "Konnect TP endpoint  (e.g. xxxxxxxxxx.us.tp.konghq.com:443)"
require_var AIRS_API_KEY         "Prisma AIRS API key (x-pan-token)" true
require_var AIRS_PROFILE_NAME    "Prisma AIRS security profile name"
require_var GCP_PROJECT_ID       "GCP Project ID"
require_var GCP_LOCATION_ID      "GCP region (e.g. us-central1)"
require_var GCP_SA_JSON_PATH     "Path to GCP service account JSON file"

# Derive server-name from endpoint (strip :port suffix)
export KONNECT_CP_SERVER_NAME="${KONNECT_CP_ENDPOINT%%:*}"
export KONNECT_TP_SERVER_NAME="${KONNECT_TP_ENDPOINT%%:*}"
export AIRS_API_ENDPOINT="${AIRS_API_ENDPOINT:-https://service.api.aisecurity.paloaltonetworks.com/v1/scan/sync/request}"
export LLM_PROVIDER="${LLM_PROVIDER:-gemini}"

# Validate GCP SA JSON path
GCP_SA_JSON_PATH="${GCP_SA_JSON_PATH/#\~/$HOME}"  # expand ~ if present
[[ -f "$GCP_SA_JSON_PATH" ]] || die "GCP SA JSON not found: ${GCP_SA_JSON_PATH}"
ok "GCP SA JSON located at ${GCP_SA_JSON_PATH}"

# ─────────────────────────────────────────────────────────────────────────────
# PHASE 2 — Prerequisites Check
# ─────────────────────────────────────────────────────────────────────────────
header "PHASE 2 — Prerequisites Check"

check_cmd() {
  local cmd="$1" hint="$2"
  command -v "${cmd}" &>/dev/null \
    || die "${cmd} not found. ${hint}"
  ok "${cmd}: $("${cmd}" --version 2>&1 | head -1)"
}

check_cmd docker "Install Docker Desktop (Windows/Mac) or Docker Engine (Linux)."
check_cmd git    "sudo apt-get install git"
check_cmd gh     "https://cli.github.com/  or  sudo apt install gh"
check_cmd python3 "sudo apt-get install python3"

docker compose version &>/dev/null \
  || die "docker compose v2 not found. Update Docker Desktop or install the compose plugin."
ok "docker compose: $(docker compose version --short 2>/dev/null || echo 'v2')"

# Install decK if missing
if ! command -v deck &>/dev/null; then
  warn "decK CLI not found — installing v1.40.3..."
  DECK_VERSION="1.40.3"
  TMP_DECK=$(mktemp -d)
  curl -fsSL \
    "https://github.com/Kong/deck/releases/download/v${DECK_VERSION}/deck_${DECK_VERSION}_linux_amd64.tar.gz" \
    -o "${TMP_DECK}/deck.tar.gz"
  tar -xzf "${TMP_DECK}/deck.tar.gz" -C "${TMP_DECK}"
  sudo mv "${TMP_DECK}/deck" /usr/local/bin/deck && sudo chmod +x /usr/local/bin/deck
  rm -rf "${TMP_DECK}"
  ok "decK installed: $(deck version 2>/dev/null | head -1)"
else
  ok "deck: $(deck version 2>/dev/null | head -1)"
fi

# Verify gh is authenticated
if ! gh auth status &>/dev/null; then
  error "gh CLI is not authenticated."
  warn  "Authenticate using the device flow (works with Prisma Access Browser):"
  warn  "  gh auth login --hostname github.com --git-protocol https --web"
  warn  "When the browser URL appears, run in a separate terminal:"
  warn  "  wslview 'https://github.com/login/device'"
  warn  "Then enter the one-time code shown above."
  die "Please authenticate gh and re-run this script."
fi
ok "gh: authenticated as $(gh api user -q .login 2>/dev/null || echo '[authenticated]')"

# ─────────────────────────────────────────────────────────────────────────────
# PHASE 3 — GHCR Authentication (Prisma Access relay)
# ─────────────────────────────────────────────────────────────────────────────
header "PHASE 3 — GHCR Authentication"

log "Logging into ghcr.io as ${GHCR_USER}..."
echo "${GITHUB_TOKEN}" | docker login ghcr.io -u "${GHCR_USER}" --password-stdin
ok "ghcr.io authenticated"

# ─────────────────────────────────────────────────────────────────────────────
# PHASE 4 — Kong Data Plane Deployment
# ─────────────────────────────────────────────────────────────────────────────
if [[ "$SKIP_DOCKER" == "true" ]]; then
  warn "--skip-docker: skipping Kong DP deployment."
else
  header "PHASE 4 — Kong Data Plane Deployment"

  CERT_DIR="${SCRIPT_DIR}/certs"
  for f in cluster.crt cluster.key; do
    [[ -f "${CERT_DIR}/${f}" ]] || {
      error "Missing cert: ${CERT_DIR}/${f}"
      error "Download your cluster cert pair from Konnect portal:"
      error "  Gateway Manager → [CP] → Data Plane Nodes → New Data Plane Node → Generate Certificate"
      exit 1
    }
  done
  ok "Cluster certs found in ${CERT_DIR}/"

  # Export vars consumed by docker-compose.yml
  export GHCR_USER KONG_VERSION
  export KONNECT_CP_ENDPOINT KONNECT_CP_SERVER_NAME
  export KONNECT_TP_ENDPOINT KONNECT_TP_SERVER_NAME

  log "Pulling image: ghcr.io/${GHCR_USER}/kong-gateway:${KONG_VERSION}..."
  docker compose --env-file "${ENV_FILE:-/dev/null}" \
                 -f "${SCRIPT_DIR}/docker-compose.yml" pull

  log "Starting Kong Data Plane..."
  docker compose --env-file "${ENV_FILE:-/dev/null}" \
                 -f "${SCRIPT_DIR}/docker-compose.yml" up -d

  log "Waiting for Kong DP health (up to 90s)..."
  TIMEOUT=90; INTERVAL=5; elapsed=0
  until docker exec kong-dp kong health &>/dev/null 2>&1; do
    [[ $elapsed -ge $TIMEOUT ]] && {
      error "Kong DP did not become healthy within ${TIMEOUT}s."
      docker compose -f "${SCRIPT_DIR}/docker-compose.yml" logs --tail=60 kong-dp
      exit 1
    }
    log "  Waiting... ${elapsed}s / ${TIMEOUT}s"
    sleep $INTERVAL
    elapsed=$((elapsed + INTERVAL))
  done

  ok "Kong Data Plane is healthy."
  docker ps --filter "name=kong-dp" --format "table {{.Names}}\t{{.Status}}\t{{.Ports}}"
fi

# ─────────────────────────────────────────────────────────────────────────────
# PHASE 5 — decK State Sync → Kong Konnect
# ─────────────────────────────────────────────────────────────────────────────
if [[ "$SKIP_DECK" == "true" ]]; then
  warn "--skip-deck: skipping decK sync."
else
  header "PHASE 5 — decK State Sync"

  DECK_TPL="${SCRIPT_DIR}/konnect-state.yaml"
  [[ -f "$DECK_TPL" ]] || die "konnect-state.yaml not found at ${DECK_TPL}"

  DECK_TMP=$(mktemp --suffix="-deck-resolved.yaml")
  # Clean up temp file on exit, even on error
  # shellcheck disable=SC2064
  trap "rm -f '${DECK_TMP}'" EXIT

  log "Generating resolved deck state from template..."

  # Compact + escape GCP SA JSON so it can be injected as an inline YAML string value.
  # Python handles all JSON escaping; the result is a single-line compact JSON string.
  GCP_SA_JSON_INLINE=$(python3 - "${GCP_SA_JSON_PATH}" <<'PYEOF'
import json, sys
path = sys.argv[1]
with open(path) as f:
    data = json.load(f)
compact = json.dumps(data, separators=(',', ':'))
# The value will sit inside a YAML single-quoted string; escape any single-quotes
print(compact.replace("'", "''"))
PYEOF
  )
  export GCP_SA_JSON_INLINE

  # Step 1: envsubst resolves all ${VAR} references
  # Step 2: sed injects the GCP SA JSON (which may contain & or / — use a unique delimiter)
  envsubst < "${DECK_TPL}" \
    | python3 - "${GCP_SA_JSON_INLINE}" <<'PYEOF' \
    > "${DECK_TMP}"
import sys, re

gcp_json = sys.argv[1]
content = sys.stdin.read()
# Replace the placeholder — it sits inside a YAML single-quoted value
result = content.replace("'__GCP_SA_JSON__'", "'" + gcp_json + "'")
sys.stdout.write(result)
PYEOF

  log "Validating resolved deck state..."
  deck file validate "${DECK_TMP}" \
    || die "Deck state validation failed. Inspect ${DECK_TMP} for issues."
  ok "Deck state validated."

  # Provider selection: warn if a non-default provider was requested
  if [[ "${LLM_PROVIDER}" != "gemini" ]]; then
    PROVIDER_STUB="${SCRIPT_DIR}/konnect-providers/${LLM_PROVIDER}.yaml.example"
    if [[ -f "${PROVIDER_STUB}" ]]; then
      warn "LLM_PROVIDER=${LLM_PROVIDER}: merge ${PROVIDER_STUB} into konnect-state.yaml,"
      warn "then re-run with --skip-docker --skip-github to sync the new provider."
    else
      warn "No provider stub found for ${LLM_PROVIDER}. Using default Gemini config."
    fi
  fi

  log "Syncing to Konnect CP: ${KONNECT_CP_NAME}..."
  deck sync \
    --state "${DECK_TMP}" \
    --konnect-token "${KONNECT_TOKEN}" \
    --konnect-control-plane-name "${KONNECT_CP_NAME}" \
    --verbose 1

  ok "decK sync complete — state pushed to ${KONNECT_CP_NAME}."
fi

# ─────────────────────────────────────────────────────────────────────────────
# PHASE 6 — GitHub Repository Setup
# ─────────────────────────────────────────────────────────────────────────────
if [[ "$SKIP_GITHUB" == "true" ]]; then
  warn "--skip-github: skipping GitHub repo setup."
else
  header "PHASE 6 — GitHub Repository Setup"

  GITHUB_REPO="prisma-airs-kong-pov"
  GH_USER=$(gh api user -q .login 2>/dev/null || echo "${GHCR_USER}")

  cd "${SCRIPT_DIR}"

  # Initialize git if needed
  if [[ ! -d ".git" ]]; then
    log "Initializing git repo in ${SCRIPT_DIR}..."
    git init
    git branch -M main
  fi

  # Create or verify .gitignore is present and sound
  if ! grep -q "cluster.crt" "${SCRIPT_DIR}/.gitignore" 2>/dev/null; then
    warn ".gitignore missing or incomplete — regenerating..."
    cat > "${SCRIPT_DIR}/.gitignore" << 'GITIGNORE'
# Secrets — NEVER commit these
.env
certs/cluster.crt
certs/cluster.key
certs/*.json
*-sa.json
*.key
*.pem

# Temp files
__pycache__/
*.pyc
.DS_Store
deck-state-resolved-*.yaml
GITIGNORE
  fi

  # Create or link the remote
  if gh repo view "${GH_USER}/${GITHUB_REPO}" &>/dev/null; then
    warn "Repo ${GH_USER}/${GITHUB_REPO} already exists — pushing to it."
    REPO_URL="https://github.com/${GH_USER}/${GITHUB_REPO}.git"
  else
    log "Creating GitHub repo: ${GH_USER}/${GITHUB_REPO}..."
    gh repo create "${GITHUB_REPO}" \
      --public \
      --description "Kong Hybrid Mode + Prisma AIRS AI Runtime Security POV — sanitized deployment package" \
      --clone=false
    REPO_URL="https://github.com/${GH_USER}/${GITHUB_REPO}.git"
    ok "Repository created: ${REPO_URL}"
  fi

  # Stage files — explicitly list to avoid accidental secret inclusion
  git add \
    deploy_pov.sh \
    README.md \
    .env.example \
    .gitignore \
    docker-compose.yml \
    konnect-state.yaml \
    Kong/ \
    relay/ \
    konnect-providers/ \
    2>/dev/null || true

  # Final staged-file secret check before committing
  log "Running final secret check on staged files..."
  STAGED_FILES=$(git diff --cached --name-only 2>/dev/null || true)
  if [[ -n "$STAGED_FILES" ]]; then
    STAGED_SECRETS=$(echo "$STAGED_FILES" | \
      xargs grep -lP "BEGIN PRIVATE KEY|kpat_[A-Za-z0-9]{20,}|ghp_[A-Za-z0-9]{36}" \
      2>/dev/null || true)
    [[ -n "$STAGED_SECRETS" ]] && {
      error "Staged files contain secrets — ABORTING commit:"
      echo "$STAGED_SECRETS" | while IFS= read -r f; do error "  $f"; done
      exit 1
    }
  fi

  git diff --cached --quiet && git diff --quiet \
    || git commit -m "feat: Kong Hybrid + Prisma AIRS POV — sanitized deployment package"

  if git remote get-url origin &>/dev/null; then
    git remote set-url origin "${REPO_URL}"
  else
    git remote add origin "${REPO_URL}"
  fi

  log "Pushing to ${REPO_URL}..."
  git push -u origin main

  ok "Repository pushed: https://github.com/${GH_USER}/${GITHUB_REPO}"
fi

# ─────────────────────────────────────────────────────────────────────────────
# PHASE 7 — Smoke Test (optional)
# ─────────────────────────────────────────────────────────────────────────────
if [[ "$RUN_SMOKE" == "true" ]]; then
  header "PHASE 7 — Smoke Test"

  GW_HOST="${GW_HOST:-localhost}"
  GW_PORT="${GW_PORT:-8000}"
  SMOKE_URL="http://${GW_HOST}:${GW_PORT}/llm/v1/chat"

  log "POST ${SMOKE_URL}"
  SMOKE_TMP=$(mktemp)

  HTTP_STATUS=$(curl -s -o "${SMOKE_TMP}" -w "%{http_code}" \
    -X POST "${SMOKE_URL}" \
    -H "Content-Type: application/json" \
    -d '{"model":"gemini-2.5-pro","messages":[{"role":"user","content":"Say hello in exactly one word."}]}' \
    --max-time 30 2>/dev/null || echo "000")

  case "$HTTP_STATUS" in
    200)
      ok "Smoke test PASSED (HTTP 200)"
      python3 -c "
import json, sys
try:
    r = json.load(open('${SMOKE_TMP}'))
    content = r.get('choices', [{}])[0].get('message', {}).get('content', '[no content field]')
    print('  LLM response:', content)
except Exception as e:
    print('  [could not parse response]', e)
" ;;
    403)
      warn "HTTP 403 — Request blocked by Prisma AIRS (expected for policy-violating prompts)"
      python3 -m json.tool "${SMOKE_TMP}" 2>/dev/null || cat "${SMOKE_TMP}" ;;
    000)
      error "Smoke test — no response (curl error). Is Kong DP running on ${GW_HOST}:${GW_PORT}?" ;;
    *)
      error "Smoke test failed — HTTP ${HTTP_STATUS}"
      cat "${SMOKE_TMP}" ;;
  esac
  rm -f "${SMOKE_TMP}"
fi

# ─────────────────────────────────────────────────────────────────────────────
# Summary
# ─────────────────────────────────────────────────────────────────────────────
header "Deployment Summary"

GH_USER=$(gh api user -q .login 2>/dev/null || echo "${GHCR_USER:-your-user}")

echo ""
printf "  %-22s %s\n" "Kong Data Plane HTTP:"  "http://localhost:${GW_PORT:-8000}"
printf "  %-22s %s\n" "Kong Data Plane HTTPS:" "https://localhost:8443"
printf "  %-22s %s\n" "LLM Endpoint:"          "POST http://localhost:${GW_PORT:-8000}/llm/v1/chat"
printf "  %-22s %s\n" "LLM Provider:"          "${LLM_PROVIDER:-gemini} (Gemini 2.5 Pro via Vertex AI)"
printf "  %-22s %s\n" "Konnect CP:"            "${KONNECT_CP_NAME:-[not set]}"
printf "  %-22s %s\n" "Prisma AIRS Profile:"   "${AIRS_PROFILE_NAME:-[not set]}"
[[ "$SKIP_GITHUB" == "false" ]] && \
  printf "  %-22s %s\n" "GitHub Repo:" "https://github.com/${GH_USER}/prisma-airs-kong-pov"
echo ""

echo "  Quick smoke test:"
echo "    bash deploy_pov.sh --skip-scan --skip-docker --skip-deck --skip-github --smoke-test"
echo ""
echo "  Switch LLM provider (e.g. OpenAI):"
echo "    1. Edit konnect-providers/openai.yaml.example and merge into konnect-state.yaml"
echo "    2. export LLM_PROVIDER=openai OPENAI_API_KEY=sk-..."
echo "    3. bash deploy_pov.sh --skip-docker --skip-github"
echo ""
