# Kong Hybrid Mode + Prisma AIRS — AI Runtime Security POV

A production-grade, end-to-end deployment package for demonstrating
[Palo Alto Networks Prisma AIRS](https://www.paloaltonetworks.com/sase/ai-security)
integrated with [Kong Gateway](https://konghq.com/products/kong-gateway) in
**hybrid (Konnect) mode** as an LLM security gateway.

---

## Table of Contents

1. [Architecture](#architecture)
2. [Prerequisites](#prerequisites)
3. [Tool Installation](#tool-installation)
4. [Quick Start](#quick-start)
5. [WSL + Prisma Access Browser Notes](#wsl--prisma-access-browser-notes)
6. [LLM Provider Configuration](#llm-provider-configuration)
7. [Prisma AIRS Configuration](#prisma-airs-configuration)
8. [decK State Management](#deck-state-management)
9. [Repository Structure](#repository-structure)
10. [Troubleshooting](#troubleshooting)

---

## Architecture

```
┌─────────────────────────────────────────────────────────────────┐
│  Client (curl / Postman / AI app)                               │
│  POST http://localhost:8000/llm/v1/chat                         │
└────────────────────┬────────────────────────────────────────────┘
                     │ HTTP/HTTPS
                     ▼
┌─────────────────────────────────────────────────────────────────┐
│  Kong Data Plane  (Docker — WSL2)                               │
│  Port 8000 (HTTP) / 8443 (HTTPS)                                │
│                                                                 │
│  ┌──────────────────────────────────────────────────────────┐  │
│  │  Plugin Chain (per request)                              │  │
│  │                                                          │  │
│  │  1. prisma-airs-intercept  (PRIORITY 800)                │  │
│  │     ACCESS phase ──► scan prompt → AIRS API              │  │
│  │        • verdict == block → 403 immediately              │  │
│  │        • verdict == allow → forward to upstream          │  │
│  │                                                          │  │
│  │  2. ai-proxy               (PRIORITY 770)                │  │
│  │     Translates OpenAI chat format → Vertex AI REST       │  │
│  │     Injects GCP ADC auth header                          │  │
│  │                                                          │  │
│  │  3. prisma-airs-intercept  (PRIORITY 800)                │  │
│  │     RESPONSE phase ─► scan LLM response → AIRS API       │  │
│  │        • verdict == block → 403 (replace response)       │  │
│  │        • verdict == allow → pass response to client      │  │
│  └──────────────────────────────────────────────────────────┘  │
│           │ mTLS (PKI)         │ HTTPS (GCP ADC)               │
└───────────┼────────────────────┼────────────────────────────────┘
            │                    │
            ▼                    ▼
┌────────────────────┐  ┌───────────────────────────────────────┐
│ Kong Konnect SaaS  │  │  Vertex AI (Gemini 2.5 Pro)           │
│ Control Plane      │  │  us-central1-aiplatform.googleapis.com│
│ (cloud.konghq.com) │  └───────────────────────────────────────┘
│                    │
│  Pushes config to  │  ┌──────────────────────────────────────┐
│  Data Plane over   │  │  Prisma AIRS API                     │
│  port 443 mTLS     │  │  service.api.aisecurity.             │
└────────────────────┘  │  paloaltonetworks.com/v1/scan/sync/  │
                        │  request                             │
                        └──────────────────────────────────────┘
```

### How it works

| Step | Description |
|------|-------------|
| **Control Plane** | Kong Konnect SaaS manages all gateway configuration (services, routes, plugins). It pushes config to the local Data Plane over a mutual-TLS (PKI) connection on port 443. The Data Plane runs **stateless** — it needs no database. |
| **Data Plane** | A single Docker container (`kong-dp`) receives traffic on port 8000/8443. It holds the latest config snapshot from Konnect and evaluates plugins entirely in-process. |
| **Prisma AIRS intercept** | A custom Lua plugin (`Kong/custom-plugin/`) runs at PRIORITY 800 — higher than `ai-proxy` (770) — so it sees the original OpenAI-formatted request body in the **access phase** before `ai-proxy` transforms it. It scans both the incoming prompt and the outgoing LLM response against the AIRS API, blocking policy violations with HTTP 403. |
| **ai-proxy** | Kong's built-in AI plugin translates the OpenAI-compatible chat request into the provider-native format (Vertex AI / Gemini in the default config) and injects authentication. |
| **GCP auth** | The container reads `GOOGLE_APPLICATION_CREDENTIALS=/certs/prisma-airs-kong-sa.json` and uses Application Default Credentials to obtain short-lived tokens for Vertex AI. |

---

## Prerequisites

| Tool | Minimum version | Purpose |
|------|----------------|---------|
| **Docker Desktop** (Win/Mac) or **Docker Engine** (Linux) | 24.x+ | Run Kong DP container |
| **docker compose** v2 | bundled with Docker Desktop 4.x | Orchestrate the container |
| **git** | 2.x | Version control |
| **gh** CLI | 2.x | Create GitHub repo, authenticate |
| **decK** CLI | 1.38+ | Sync declarative config to Konnect |
| **Python 3** | 3.8+ | Secret substitution in deploy_pov.sh |
| **curl** | any | Health checks and smoke tests |

### Accounts / Access

| Resource | Where to get it |
|----------|----------------|
| Kong Konnect account | [cloud.konghq.com](https://cloud.konghq.com) (free tier works) |
| Konnect Personal Access Token (`kpat_...`) | Konnect → top-right avatar → Personal Access Tokens |
| Konnect cluster cert pair (`cluster.crt` / `cluster.key`) | Konnect → Gateway Manager → [CP] → Data Plane Nodes → New Data Plane Node → Generate Certificate |
| Prisma AIRS API key | Prisma Cloud → AI Security → API Keys |
| Prisma AIRS Security Profile | Prisma Cloud → AI Security → Profiles |
| GCP Project with Vertex AI enabled | [Google Cloud Console](https://console.cloud.google.com) |
| GCP Service Account JSON key | IAM → Service Accounts → [account] → Keys → Add Key |
| GitHub PAT with `read:packages` | GitHub → Settings → Developer Settings → Personal Access Tokens |

---

## Tool Installation

### decK CLI (Kong declarative configuration)

```bash
# Linux / WSL2 (amd64)
DECK_VERSION="1.40.3"
curl -fsSL \
  "https://github.com/Kong/deck/releases/download/v${DECK_VERSION}/deck_${DECK_VERSION}_linux_amd64.tar.gz" \
  | tar -xzC /tmp
sudo mv /tmp/deck /usr/local/bin/deck && sudo chmod +x /usr/local/bin/deck
deck version
```

```bash
# macOS (Homebrew)
brew tap kong/deck
brew install deck
```

### gh CLI

```bash
# Linux / WSL2
curl -fsSL https://cli.github.com/packages/githubcli-archive-keyring.gpg \
  | sudo dd of=/usr/share/keyrings/githubcli-archive-keyring.gpg
echo "deb [arch=$(dpkg --print-architecture) signed-by=/usr/share/keyrings/githubcli-archive-keyring.gpg] \
  https://cli.github.com/packages stable main" \
  | sudo tee /etc/apt/sources.list.d/github-cli.list
sudo apt update && sudo apt install gh

# macOS
brew install gh
```

### Docker (WSL2 — if not using Docker Desktop)

```bash
# Install Docker Engine inside WSL2 (no Docker Desktop required)
curl -fsSL https://get.docker.com | sudo sh
sudo usermod -aG docker "$USER"
newgrp docker
```

---

## Quick Start

```bash
# 1. Clone / copy this package
git clone https://github.com/<your-user>/prisma-airs-kong-pov.git
cd prisma-airs-kong-pov

# 2. Create your config file
cp .env.example .env
$EDITOR .env          # fill in ALL values

# 3. Drop in your secret files (gitignored)
mkdir -p certs
cp /path/to/cluster.crt         certs/cluster.crt
cp /path/to/cluster.key         certs/cluster.key
cp /path/to/sa-key.json         certs/prisma-airs-kong-sa.json

# 4. (Behind Prisma Access only) Relay Docker images to GHCR
#    Run this on an unrestricted machine FIRST:
#      export GITHUB_USER=... GITHUB_TOKEN=...
#      bash relay/push-to-ghcr.sh
#    Then in WSL:
export GITHUB_USER=... GITHUB_TOKEN=...
bash relay/wsl-login.sh

# 5. Run the full deployment
bash deploy_pov.sh

# 6. Smoke test
bash deploy_pov.sh --skip-scan --skip-docker --skip-deck --skip-github --smoke-test
```

Expected smoke-test output (Gemini responds, AIRS allows):
```
[INFO]  POST http://localhost:8000/llm/v1/chat
[ OK ]  Smoke test PASSED (HTTP 200)
  LLM response: Hello
```

If Prisma AIRS blocks the prompt:
```
[WARN]  HTTP 403 — Request blocked by Prisma AIRS
{"message":"Request blocked by security policy.","reason":"Verdict: block. Category: prompt_injection.","scan_id":"..."}
```

---

## WSL + Prisma Access Browser Notes

This deployment was developed and tested in **WSL2 on Windows with Prisma Access Browser (PAB)** active on the host. Key constraints and workarounds:

### Problem: Docker Hub / Cloudflare R2 blocked by PAB

Docker Hub images are served from Cloudflare R2, which is blocked by many Prisma Access policies.

**Solution — GHCR relay:**
1. On any unrestricted machine (home laptop, cloud VM), run `relay/push-to-ghcr.sh`.  
   This pulls `kong/kong-gateway:X.Y.Z` from Docker Hub and pushes it to your GHCR namespace.
2. Inside WSL, run `relay/wsl-login.sh` to authenticate Docker with GHCR.
3. `docker-compose.yml` is pre-configured to pull from `ghcr.io/${GHCR_USER}/kong-gateway:${KONG_VERSION}`.

### Problem: `gh auth login` opens a browser URL that WSL can't handle

**Solution — device flow + wslview:**
```bash
gh auth login --hostname github.com --git-protocol https --web
# Terminal prints:  ! First copy your one-time code: XXXX-YYYY
# Terminal prints:  Open this URL to continue: https://github.com/login/device
wslview "https://github.com/login/device"   # opens Windows browser
# Enter the code in the browser
```

`wslview` is provided by `wslu` (`sudo apt install wslu`). It forwards URLs to the default Windows browser, which runs in the PAB context and can reach GitHub.

### Problem: WSL clock drift causes JWT/token validation failures

```bash
sudo hwclock --hctosys      # sync hardware clock → WSL system clock
# Or add to /etc/wsl.conf:
# [boot]
# command = hwclock --hctosys
```

### Problem: `deck sync` or GCP API calls fail with TLS errors

The container has `KONG_TLS_CERTIFICATE_VERIFY: "off"` and `ssl_verify: false` in the plugin config. This is intentional for the POV environment where Prisma Access may perform TLS inspection. For production, set both to `true` and install the Prisma Access CA into the container's trust store.

---

## LLM Provider Configuration

### Default: Vertex AI / Gemini 2.5 Pro

The default `konnect-state.yaml` routes `POST /llm/v1/chat` to Vertex AI using the **OpenAI-compatible chat format** (via Kong's `ai-proxy` plugin).

```bash
# Test request (OpenAI wire format)
curl -s http://localhost:8000/llm/v1/chat \
  -H "Content-Type: application/json" \
  -d '{
    "model": "gemini-2.5-pro",
    "messages": [{"role": "user", "content": "What is 2 + 2?"}]
  }' | python3 -m json.tool
```

**Environment variables that control the Vertex AI route:**

| Variable | Default | Description |
|----------|---------|-------------|
| `GCP_PROJECT_ID` | _(required)_ | Your GCP project |
| `GCP_LOCATION_ID` | `us-central1` | Vertex AI region |
| `GCP_SA_JSON_PATH` | `./certs/prisma-airs-kong-sa.json` | Path to SA key |

### Switching to another provider

Three provider stubs are included in `konnect-providers/`:

| Provider | File | Required env vars |
|----------|------|------------------|
| OpenAI (GPT-4o) | `openai.yaml.example` | `OPENAI_API_KEY` |
| Anthropic (Claude Sonnet) | `anthropic.yaml.example` | `ANTHROPIC_API_KEY` |
| Azure OpenAI | `azure-openai.yaml.example` | `AZURE_OPENAI_API_KEY`, `AZURE_OPENAI_RESOURCE`, `AZURE_OPENAI_DEPLOYMENT`, `AZURE_OPENAI_API_VERSION` |

**To switch:**
1. Copy the relevant stub into `konnect-state.yaml` under the `services:` block.
2. Remove (or set `enabled: false` on) the `vertex-ai-gemini` service.
3. Export the required env var(s).
4. Re-sync:
   ```bash
   export LLM_PROVIDER=openai OPENAI_API_KEY=sk-...
   bash deploy_pov.sh --skip-docker --skip-github
   ```

All providers use the same `/llm/v1/chat` route and the same `prisma-airs-intercept` plugin configuration — only the `ai-proxy` config and upstream host change.

---

## Prisma AIRS Configuration

### Custom Lua Plugin (`Kong/custom-plugin/`)

The `prisma-airs-intercept` plugin is a custom Lua plugin that runs at **priority 800** (higher than `ai-proxy` at 770).

| Phase | Action |
|-------|--------|
| **access** | Extracts the last `user` message from the OpenAI `messages` array. Sends to AIRS `/v1/scan/sync/request`. Blocks with HTTP 403 if `action == "block"`. Stores request body in `kong.ctx.shared` for the response phase. |
| **response** | Reads the LLM response body (buffered by `enable_buffering()`). Sends both original prompt + LLM response to AIRS. Blocks with HTTP 403 if the response violates policy. |

**Plugin configuration fields:**

| Field | Description |
|-------|-------------|
| `api_key` | Prisma AIRS API key (`x-pan-token` header) |
| `profile_name` | Security profile to evaluate against |
| `app_name` | Metadata tag for AIRS audit logs |
| `api_endpoint` | AIRS scan API URL |
| `ssl_verify` | Set `true` in production |
| `timeout_ms` | AIRS request timeout (default 10 000 ms) |
| `debug` | Set `true` to log request/response payloads |

### AIRS Response Format

A typical AIRS allow response:
```json
{"action": "allow", "scan_id": "uuid", "category": ""}
```

A block response:
```json
{"action": "block", "scan_id": "uuid", "category": "prompt_injection"}
```

The plugin returns HTTP 403 with:
```json
{
  "message": "Request blocked by security policy.",
  "reason": "Verdict: block. Category: prompt_injection. Scan ID: uuid.",
  "category": "prompt_injection",
  "scan_id": "uuid"
}
```

### Enabling the global `ai-custom-guardrail` plugin

The `konnect-state.yaml` includes an optional global `ai-custom-guardrail` plugin (disabled by default). To enable it for all traffic:

```bash
# In konnect-state.yaml, change:
#   enabled: false  →  enabled: true
# under the ai-custom-guardrail plugin, then:
deck sync \
  --state konnect-state.yaml \
  --konnect-token "${KONNECT_TOKEN}" \
  --konnect-control-plane-name "${KONNECT_CP_NAME}"
```

---

## decK State Management

```bash
# Check what would change (dry run)
deck diff \
  --state konnect-state.yaml \
  --konnect-token "${KONNECT_TOKEN}" \
  --konnect-control-plane-name "${KONNECT_CP_NAME}"

# Push changes
deck sync \
  --state konnect-state.yaml \
  --konnect-token "${KONNECT_TOKEN}" \
  --konnect-control-plane-name "${KONNECT_CP_NAME}"

# Pull current state from Konnect (for reference / backup)
deck dump \
  --konnect-token "${KONNECT_TOKEN}" \
  --konnect-control-plane-name "${KONNECT_CP_NAME}" \
  --output-file konnect-state-current.yaml

# Validate a state file without syncing
deck file validate konnect-state.yaml
```

> **Note:** `konnect-state.yaml` in this repo is a **template** — it contains
> `${ENV_VAR}` placeholders and a `__GCP_SA_JSON__` marker. Run it through
> `deploy_pov.sh` (phase 5) rather than directly with `deck sync`, as the
> script performs the variable substitution before syncing.

---

## Repository Structure

```
.
├── deploy_pov.sh                  Main E2E deployment script
├── README.md                      This document
├── .env.example                   Template — copy to .env and fill in values
├── .gitignore                     Excludes .env, certs/, SA JSON keys
├── docker-compose.yml             Kong DP container definition
├── konnect-state.yaml             Declarative Kong config template
│
├── konnect-providers/             Alternative LLM provider stubs
│   ├── openai.yaml.example
│   ├── anthropic.yaml.example
│   └── azure-openai.yaml.example
│
├── Kong/
│   ├── custom-plugin/             Prisma AIRS interceptor (Lua)
│   │   ├── handler.lua
│   │   └── schema.lua
│   └── request-callout/           Alternative: built-in plugin approach
│       └── request-callout-prisma-airs-config.json
│
├── certs/                         Secret files — NOT committed (gitignored)
│   ├── cluster.crt                Konnect mTLS cert (download from portal)
│   ├── cluster.key                Konnect mTLS key  (download from portal)
│   └── prisma-airs-kong-sa.json   GCP service account key (your export)
│
└── relay/                         Docker image relay for Prisma Access environments
    ├── push-to-ghcr.sh            Run on unrestricted machine to mirror images
    └── wsl-login.sh               Run in WSL to auth Docker with GHCR
```

---

## Troubleshooting

### Kong DP container exits immediately

```bash
docker compose logs kong-dp
```

Common causes:

| Error | Fix |
|-------|-----|
| `could not load cluster cert` | `certs/cluster.crt` or `certs/cluster.key` missing or unreadable |
| `could not connect to control plane` | `KONNECT_CP_ENDPOINT` is wrong or port 443 is blocked by PAB |
| `failed to load plugin prisma-airs-intercept` | `Kong/custom-plugin/` volume mount incorrect |
| `image not found` | Run `relay/wsl-login.sh` and `relay/push-to-ghcr.sh` first |

### `deck sync` fails with 401

```bash
deck ping --konnect-token "${KONNECT_TOKEN}"
```

The token may be expired. Generate a new one at cloud.konghq.com → Personal Access Tokens.

### `deck sync` fails with validation errors

```bash
deck file validate konnect-state.yaml
```

Check that all `${ENV_VAR}` placeholders resolved correctly:
```bash
envsubst < konnect-state.yaml | head -30
```

### AIRS API returns 401

Verify the API key with:
```bash
curl -s -X POST \
  "${AIRS_API_ENDPOINT}" \
  -H "Content-Type: application/json" \
  -H "x-pan-token: ${AIRS_API_KEY}" \
  -d '{"tr_id":"test","ai_profile":{"profile_name":"'"${AIRS_PROFILE_NAME}"'"},"contents":[{"prompt":"hello"}]}' \
  | python3 -m json.tool
```

### GCP / Vertex AI returns 403

Ensure the service account has the `Vertex AI User` role:
```bash
gcloud projects add-iam-policy-binding "${GCP_PROJECT_ID}" \
  --member="serviceAccount:<sa-email>" \
  --role="roles/aiplatform.user"
```

### WSL clock drift

Kong JWT validation and GCP token refresh can fail if WSL's clock drifts more than 60 seconds:
```bash
sudo hwclock --hctosys
```

### `gh auth login` fails to open browser

```bash
gh auth login --hostname github.com --git-protocol https --web
# When URL appears:
wslview "https://github.com/login/device"
# Enter the code shown in terminal into the Windows browser
```

If `wslview` is not installed: `sudo apt install wslu`.
