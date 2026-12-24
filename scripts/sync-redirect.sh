#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
# shellcheck source=../lib/common.sh
source "$REPO_DIR/lib/common.sh"

CONFIG_PATH="$REPO_DIR/config.env"
FORCE=false
OPTIONAL=false

usage() {
    cat <<'EOF'
Usage: scripts/sync-redirect.sh [options]

Syncs this host's active Tailscale HTTPS origin to Cloudflare KV so your
stable redirect domain (for example computer.example.com) always points here.

Credential lookup order:
  1. CLOUDFLARE_API_TOKEN environment variable
  2. ~/.config/remote-computer/cloudflare.token (chmod 600, narrow KV-only token)
  3. Wrangler OAuth (~/.config/.wrangler/config/default.toml)

Options:
  --config <path>   Path to config file (default: ./config.env)
  --force           Update Cloudflare KV even if cached origin matches
  --optional        Exit 0 with a message if Cloudflare settings are blank
  --dry-run         Show what would be updated without calling Cloudflare
  -h, --help        Show this help
EOF
}

while [ $# -gt 0 ]; do
    case "$1" in
        --config)
            CONFIG_PATH="$2"
            shift 2
            ;;
        --force)
            FORCE=true
            shift
            ;;
        --optional)
            OPTIONAL=true
            shift
            ;;
        --dry-run)
            DRY_RUN=true
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            log_err "Unknown option: $1"
            usage
            exit 1
            ;;
    esac
done

load_config "$CONFIG_PATH"

if [ -z "${CLOUDFLARE_ACCOUNT_ID:-}" ] || [ -z "${CLOUDFLARE_KV_NAMESPACE_ID:-}" ]; then
    if [ "$OPTIONAL" = "true" ]; then
        log_info "Cloudflare redirect sync skipped (CLOUDFLARE_ACCOUNT_ID or CLOUDFLARE_KV_NAMESPACE_ID not set)."
        exit 0
    fi
    log_err "CLOUDFLARE_ACCOUNT_ID and CLOUDFLARE_KV_NAMESPACE_ID must be set in $CONFIG_PATH."
    exit 1
fi

get_tailscale_origin() {
    if ! command -v tailscale >/dev/null 2>&1; then
        if [ "$DRY_RUN" = "true" ] && [ -n "${HOST_TAILSCALE_DNS:-}" ]; then
            printf 'https://%s\n' "${HOST_TAILSCALE_DNS#https://}"
            return 0
        fi
        return 1
    fi

    python3 - <<'PY'
import json
import subprocess
import sys

# Prefer active Tailscale Serve HTTPS host, then fall back to Self.DNSName.
try:
    out = subprocess.check_output(
        ["tailscale", "serve", "status", "--json"],
        text=True,
        stderr=subprocess.DEVNULL,
    )
    data = json.loads(out)
    web = data.get("Web") or {}
    for hostport in web.keys():
        host = hostport.split(":")[0].rstrip(".")
        if host.endswith(".ts.net"):
            print(f"https://{host}")
            sys.exit(0)
except Exception:
    pass

try:
    out = subprocess.check_output(
        ["tailscale", "status", "--json"],
        text=True,
        stderr=subprocess.DEVNULL,
    )
    data = json.loads(out)
    dns = (data.get("Self") or {}).get("DNSName", "").rstrip(".")
    if dns:
        print(f"https://{dns}")
        sys.exit(0)
except Exception:
    pass

sys.exit(1)
PY
}

ORIGIN="$(get_tailscale_origin || true)"
if [ -z "$ORIGIN" ] && [ "$DRY_RUN" = "true" ] && [ -n "${HOST_TAILSCALE_DNS:-}" ]; then
    ORIGIN="https://${HOST_TAILSCALE_DNS#https://}"
fi

if [ -z "$ORIGIN" ]; then
    log_err "Could not determine Tailscale HTTPS origin. Is Tailscale running and logged in?"
    exit 1
fi

case "$ORIGIN" in
    https://*.ts.net) ;;
    *)
        log_err "Refusing to sync non-Tailscale origin: $ORIGIN (must be https://*.ts.net)"
        exit 1
        ;;
esac

STATE_DIR="$HOME/.local/state/remote-computer"
STATE_FILE="$STATE_DIR/last-redirect-origin"
TOKEN_FILE="${CLOUDFLARE_TOKEN_FILE:-$HOME/.config/remote-computer/cloudflare.token}"
WRANGLER_CONFIG="$HOME/.config/.wrangler/config/default.toml"
KV_KEY="${CLOUDFLARE_KV_KEY:-target_origin}"

if [ "$FORCE" != "true" ] && [ -f "$STATE_FILE" ] && [ "$(cat "$STATE_FILE")" = "$ORIGIN" ]; then
    log_ok "Redirect target already synced: ${REDIRECT_DOMAIN:-Cloudflare KV} -> $ORIGIN"
    exit 0
fi

if [ "$DRY_RUN" = "true" ]; then
    log_dry "Would PUT $ORIGIN to Cloudflare KV (account=$CLOUDFLARE_ACCOUNT_ID, namespace=$CLOUDFLARE_KV_NAMESPACE_ID, key=$KV_KEY)"
    exit 0
fi

find_wrangler() {
    if command -v wrangler >/dev/null 2>&1; then
        command -v wrangler
        return 0
    fi
    local cached
    cached="$(find "$HOME/.npm/_npx" -maxdepth 4 -path '*/node_modules/.bin/wrangler' 2>/dev/null | head -n 1 || true)"
    [ -n "$cached" ] && printf '%s\n' "$cached"
}

refresh_wrangler_oauth_if_needed() {
    python3 - "$WRANGLER_CONFIG" <<'PY' && return 0
import os
import re
import sys
from datetime import datetime, timezone

path = sys.argv[1]
if not os.path.exists(path):
    sys.exit(2)
txt = open(path, encoding="utf-8").read()
match = re.search(r'expiration_time\s*=\s*"([^"]+)"', txt)
if not match:
    sys.exit(1)
exp = datetime.fromisoformat(match.group(1).replace("Z", "+00:00"))
sys.exit(0 if (exp - datetime.now(timezone.utc)).total_seconds() > 60 else 1)
PY

    local wrangler_bin
    wrangler_bin="$(find_wrangler || true)"
    if [ -n "$wrangler_bin" ]; then
        "$wrangler_bin" whoami >/dev/null 2>&1 || true
    elif command -v npx >/dev/null 2>&1; then
        npx --yes wrangler whoami >/dev/null 2>&1 || true
    fi
}

TOKEN="${CLOUDFLARE_API_TOKEN:-}"
if [ -z "$TOKEN" ] && [ -f "$TOKEN_FILE" ]; then
    token_mode="$(get_file_mode "$TOKEN_FILE" || true)"
    if [ -n "$token_mode" ] && [ "${token_mode: -2}" != "00" ]; then
        log_warn "Cloudflare token file $TOKEN_FILE has broad permissions ($token_mode). Restrict with: chmod 600 $TOKEN_FILE"
    fi
    TOKEN="$(tr -d '\r\n' < "$TOKEN_FILE")"
fi

if [ -z "$TOKEN" ] && [ -f "$WRANGLER_CONFIG" ]; then
    refresh_wrangler_oauth_if_needed
    TOKEN="$(python3 - "$WRANGLER_CONFIG" <<'PY'
import re
import sys

txt = open(sys.argv[1], encoding="utf-8").read()
match = re.search(r'oauth_token\s*=\s*"([^"]+)"', txt)
print(match.group(1) if match else "")
PY
)"
fi

if [ -z "$TOKEN" ]; then
    log_err "Missing Cloudflare credentials. Save a KV-only token in $TOKEN_FILE (chmod 600), export CLOUDFLARE_API_TOKEN, or run 'npx wrangler login'."
    exit 1
fi

API_URL="https://api.cloudflare.com/client/v4/accounts/${CLOUDFLARE_ACCOUNT_ID}/storage/kv/namespaces/${CLOUDFLARE_KV_NAMESPACE_ID}/values/${KV_KEY}"
# Pass Authorization header via curl stdin config so the token never appears in process args
RESP="$(printf 'header = "Authorization: Bearer %s"\n' "$TOKEN" | \
    curl -sS -K - -w '\n%{http_code}' -X PUT "$API_URL" \
        -H "Content-Type: text/plain; charset=utf-8" \
        --data "$ORIGIN")"
CODE="$(printf '%s' "$RESP" | tail -n 1)"

if [ "$CODE" != "200" ]; then
    log_err "Cloudflare KV update failed (HTTP $CODE)"
    exit 1
fi

mkdir -p "$STATE_DIR"
chmod 700 "$STATE_DIR"
printf '%s\n' "$ORIGIN" > "$STATE_FILE"
chmod 600 "$STATE_FILE"
log_ok "Synced ${REDIRECT_DOMAIN:-Cloudflare KV} -> $ORIGIN"
