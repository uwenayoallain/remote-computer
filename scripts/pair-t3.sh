#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
# shellcheck source=../lib/common.sh
source "$REPO_DIR/lib/common.sh"

CONFIG_PATH="$REPO_DIR/config.env"
EXTRA_ARGS=()

usage() {
    cat <<'EOF'
Usage: scripts/pair-t3.sh [--config <path>] [--dry-run] [t3 pair options...]

Syncs the Cloudflare redirect (if configured) to this host's current Tailscale
HTTPS origin, then runs `t3 pair --tailscale` to mint a one-time pairing link
and QR code. Pairing tokens are never written to the public redirect.
EOF
}

while [ $# -gt 0 ]; do
    case "$1" in
        --config)
            CONFIG_PATH="$2"
            shift 2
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
            EXTRA_ARGS+=("$1")
            shift
            ;;
    esac
done

if [ -f "$CONFIG_PATH" ]; then
    load_config "$CONFIG_PATH"
    if [ -n "${CLOUDFLARE_ACCOUNT_ID:-}" ] && [ -n "${CLOUDFLARE_KV_NAMESPACE_ID:-}" ]; then
        if [ "$DRY_RUN" = "true" ]; then
            "$SCRIPT_DIR/sync-redirect.sh" --config "$CONFIG_PATH" --optional --dry-run || true
        else
            "$SCRIPT_DIR/sync-redirect.sh" --config "$CONFIG_PATH" --optional || log_warn "Redirect sync failed; continuing with pairing."
        fi
    fi
fi

if ! command -v t3 >/dev/null 2>&1 && [ "$DRY_RUN" != "true" ]; then
    log_err "t3 CLI not found in PATH."
    exit 1
fi

SERVE_ARGS=()
if [ -n "${T3_TAILSCALE_SERVE_PORT:-}" ] && [ "$T3_TAILSCALE_SERVE_PORT" != "443" ]; then
    SERVE_ARGS+=(--tailscale-serve-port "$T3_TAILSCALE_SERVE_PORT")
fi

run_cmd t3 pair --tailscale "${SERVE_ARGS[@]}" "${EXTRA_ARGS[@]}"
