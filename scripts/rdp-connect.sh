#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
# shellcheck source=../lib/common.sh
source "$REPO_DIR/lib/common.sh"

CONFIG_PATH="$REPO_DIR/config.env"
USE_REMMINA=false

usage() {
    cat <<'EOF'
Usage: scripts/rdp-connect.sh [options]

Launch a hardened Remote Desktop (RDP) session to the configured host using:
- macOS: Microsoft Windows App / Microsoft Remote Desktop (.rdp) or FreeRDP
- Linux: xfreerdp3 / xfreerdp (with NLA enforced + fullscreen/multimon) or Remmina

Options:
  --config <path>   Path to config file (default: ./config.env)
  --remmina         Prefer Remmina profile on Linux
  --dry-run         Print the launch command without executing it
  -h, --help        Show this help
EOF
}

while [ $# -gt 0 ]; do
    case "$1" in
        --config)
            CONFIG_PATH="$2"
            shift 2
            ;;
        --remmina)
            USE_REMMINA=true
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

if [ -z "$HOST_ADDRESS" ]; then
    log_err "HOST_ADDRESS is empty in $CONFIG_PATH."
    exit 1
fi

OS="$(detect_os)"
RDP_FILE="$REPO_DIR/${HOST_DISPLAY_NAME}-Remote-Desktop.rdp"
REMMINA_FILE="$HOME/.local/share/remmina/remote-computer-${HOST_ALIAS}.remmina"

if [ "$OS" = "macos" ]; then
    if [ ! -f "$RDP_FILE" ]; then
        write_rdp_profile "$RDP_FILE"
    fi
    if [ -d "/Applications/Windows App.app" ]; then
        run_cmd open -a "Windows App" "$RDP_FILE"
        exit 0
    elif [ -d "/Applications/Microsoft Remote Desktop.app" ]; then
        run_cmd open -a "Microsoft Remote Desktop" "$RDP_FILE"
        exit 0
    elif command -v xfreerdp3 >/dev/null 2>&1 || command -v xfreerdp >/dev/null 2>&1; then
        : # Fall through to FreeRDP below
    else
        log_warn "Install 'Windows App' from the Mac App Store (or Homebrew: brew install --cask windows-app)."
        run_cmd open "$RDP_FILE"
        exit 0
    fi
fi

if [ "$USE_REMMINA" = "true" ] && command -v remmina >/dev/null 2>&1; then
    if [ ! -f "$REMMINA_FILE" ]; then
        write_remmina_profile "$REMMINA_FILE"
    fi
    run_cmd remmina -c "$REMMINA_FILE"
    exit 0
fi

FREERDP_BIN=""
if command -v xfreerdp3 >/dev/null 2>&1; then
    FREERDP_BIN="xfreerdp3"
elif command -v xfreerdp >/dev/null 2>&1; then
    FREERDP_BIN="xfreerdp"
fi

if [ -n "$FREERDP_BIN" ]; then
    # NLA is always enforced; unnecessary drive/printer/smartcard redirections remain disabled.
    ARGS=(
        "/v:${HOST_ADDRESS}:${RDP_PORT}"
        "/u:${RDP_USER}"
        "/sec:nla"
        "/cert:ignore"
    )
    if [ "${RDP_SCREEN_MODE:-2}" = "2" ]; then
        ARGS+=("/f")
    else
        ARGS+=("/size:${RDP_WIDTH}x${RDP_HEIGHT}")
    fi
    if [ "${RDP_MULTIMON:-1}" = "1" ]; then
        ARGS+=("/multimon")
    fi
    if [ "${RDP_DYNAMIC_RESOLUTION:-1}" = "1" ]; then
        ARGS+=("/dynamic-resolution")
    fi
    if [ "${RDP_REDIRECT_CLIPBOARD:-1}" = "1" ]; then
        ARGS+=("+clipboard")
    else
        ARGS+=("-clipboard")
    fi
    if [ "${RDP_AUDIO_MODE:-0}" = "0" ]; then
        ARGS+=("/sound:sys:pulse")
    fi
    if [ "${RDP_AUDIO_CAPTURE:-1}" = "1" ]; then
        ARGS+=("/microphone:sys:pulse")
    fi
    if [ "$DRY_RUN" = "true" ]; then
        if [ -n "${RDP_PASSWORD:-}" ]; then
            log_dry "$FREERDP_BIN ${ARGS[*]} /p:<redacted>"
        else
            log_dry "$FREERDP_BIN ${ARGS[*]}"
        fi
        exit 0
    fi
    if [ -n "${RDP_PASSWORD:-}" ]; then
        ARGS+=("/p:${RDP_PASSWORD}")
    fi
    "$FREERDP_BIN" "${ARGS[@]}"
    exit 0
fi

if command -v remmina >/dev/null 2>&1; then
    if [ ! -f "$REMMINA_FILE" ]; then
        write_remmina_profile "$REMMINA_FILE"
    fi
    run_cmd remmina -c "$REMMINA_FILE"
    exit 0
fi

log_err "No RDP client found. Install FreeRDP (freerdp3-x11 / freerdp2-x11) or Remmina."
exit 1
