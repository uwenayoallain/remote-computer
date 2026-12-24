#!/usr/bin/env bash
set -euo pipefail

REPO_URL="${REMOTE_COMPUTER_REPO_URL:-https://github.com/uwenayoallain/remote-computer.git}"
INSTALL_DIR="${REMOTE_COMPUTER_HOME:-$HOME/.remote-computer}"
BIN_DIR="${REMOTE_COMPUTER_BIN_DIR:-$HOME/.local/bin}"
REF="main"
UNINSTALL=false
DRY_RUN=false

log_info() { printf '[info] %s\n' "$*"; }
log_ok()   { printf '[ok]   %s\n' "$*"; }
log_warn() { printf '[warn] %s\n' "$*" >&2; }
log_err()  { printf '[err]  %s\n' "$*" >&2; }
log_dry()  { printf '[dry-run] %s\n' "$*"; }

usage() {
    cat <<'EOF'
Usage: install.sh [options]

Install, update, or uninstall the remote-computer CLI on Linux or macOS.

One-line install:
  curl -fsSL https://raw.githubusercontent.com/uwenayoallain/remote-computer/main/install.sh | bash

Options:
  --dir <path>       Install directory (default: ${REMOTE_COMPUTER_HOME:-$HOME/.remote-computer})
  --bin-dir <path>   Symlink directory (default: ${REMOTE_COMPUTER_BIN_DIR:-$HOME/.local/bin})
  --ref <ref>        Git branch, tag, or commit to install (default: main)
  --uninstall        Remove symlink and install directory
  --dry-run          Print planned actions without changing the system
  -h, --help         Show this help
EOF
}

while [ $# -gt 0 ]; do
    case "$1" in
        --dir)
            INSTALL_DIR="$2"
            shift 2
            ;;
        --bin-dir)
            BIN_DIR="$2"
            shift 2
            ;;
        --ref)
            REF="$2"
            shift 2
            ;;
        --uninstall)
            UNINSTALL=true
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

BIN_LINK="$BIN_DIR/remote-computer"

if [ "$UNINSTALL" = "true" ]; then
    log_info "Uninstalling remote-computer..."
    if [ "$DRY_RUN" = "true" ]; then
        log_dry "Remove symlink $BIN_LINK (if present)"
        log_dry "Remove install directory $INSTALL_DIR (if present)"
        exit 0
    fi
    if [ -L "$BIN_LINK" ] || [ -f "$BIN_LINK" ]; then
        rm -f "$BIN_LINK"
        log_ok "Removed $BIN_LINK"
    fi
    if [ -d "$INSTALL_DIR" ]; then
        rm -rf "$INSTALL_DIR"
        log_ok "Removed $INSTALL_DIR"
    fi
    log_ok "Uninstalled remote-computer."
    exit 0
fi

if ! command -v git >/dev/null 2>&1; then
    log_err "git is required to install remote-computer. Install git and re-run."
    exit 1
fi

log_info "Installing remote-computer (ref: $REF) into $INSTALL_DIR"

if [ "$DRY_RUN" = "true" ]; then
    if [ -d "$INSTALL_DIR/.git" ]; then
        log_dry "git -C $INSTALL_DIR fetch --tags origin && checkout/pull $REF"
    else
        log_dry "git clone $REPO_URL $INSTALL_DIR (ref: $REF)"
    fi
    log_dry "chmod +x $INSTALL_DIR/bin/remote-computer $INSTALL_DIR/setup-host.sh $INSTALL_DIR/setup-client.sh $INSTALL_DIR/scripts/*.sh"
    log_dry "mkdir -p $BIN_DIR && ln -sf $INSTALL_DIR/bin/remote-computer $BIN_LINK"
    exit 0
fi

if [ -d "$INSTALL_DIR/.git" ]; then
    log_info "Updating existing checkout at $INSTALL_DIR..."
    git -C "$INSTALL_DIR" fetch --tags origin
    if git -C "$INSTALL_DIR" show-ref --verify --quiet "refs/remotes/origin/$REF"; then
        git -C "$INSTALL_DIR" checkout -q "$REF" 2>/dev/null || git -C "$INSTALL_DIR" checkout -q -B "$REF" "origin/$REF"
        git -C "$INSTALL_DIR" pull --ff-only origin "$REF"
    else
        git -C "$INSTALL_DIR" checkout -q "$REF"
    fi
else
    if [ -e "$INSTALL_DIR" ]; then
        log_err "$INSTALL_DIR exists and is not a git repository. Remove it or pass --dir <other-path>."
        exit 1
    fi
    mkdir -p "$(dirname "$INSTALL_DIR")"
    if ! git clone --branch "$REF" "$REPO_URL" "$INSTALL_DIR" 2>/dev/null; then
        git clone "$REPO_URL" "$INSTALL_DIR"
        git -C "$INSTALL_DIR" checkout -q "$REF"
    fi
fi

chmod +x \
    "$INSTALL_DIR/bin/remote-computer" \
    "$INSTALL_DIR/setup-host.sh" \
    "$INSTALL_DIR/setup-client.sh" \
    "$INSTALL_DIR/scripts/pair-t3.sh" \
    "$INSTALL_DIR/scripts/rdp-connect.sh" \
    "$INSTALL_DIR/scripts/sync-redirect.sh"

mkdir -p "$BIN_DIR"
ln -sf "$INSTALL_DIR/bin/remote-computer" "$BIN_LINK"
log_ok "Linked $BIN_LINK -> $INSTALL_DIR/bin/remote-computer"

case ":$PATH:" in
    *":$BIN_DIR:"*)
        log_ok "$BIN_DIR is already in PATH."
        ;;
    *)
        log_warn "$BIN_DIR is not in your PATH. Add this to your shell profile (~/.bashrc or ~/.zshrc):"
        # shellcheck disable=SC2016
        printf '  export PATH="%s:$PATH"\n' "$BIN_DIR"
        ;;
esac

log_ok "Installation complete."
log_info "Next steps:"
log_info "  1. remote-computer init"
log_info "  2. On main computer: remote-computer host && remote-computer harden"
log_info "  3. On client device: remote-computer client --copy-key"
