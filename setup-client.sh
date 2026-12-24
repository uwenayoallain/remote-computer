#!/usr/bin/env bash
set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
source "$REPO_DIR/lib/common.sh"

CONFIG_PATH="$REPO_DIR/config.env"
SKIP_INSTALL=false
COPY_KEY=false
OPEN_WEB=false
OUTPUT_DIR="$REPO_DIR"
DESKTOP_DIR="${DESKTOP_DIR:-$HOME/Desktop}"

usage() {
    cat <<'EOF'
Usage: ./setup-client.sh [options]

Configure a Linux or macOS client computer to connect to your main computer
over Tailscale for SSH, Remote Desktop (RDP), and T3 Code:
  1. Installs Tailscale, OpenSSH, curl/git, and RDP client if missing
  2. Generates an Ed25519 SSH key and idempotently updates ~/.ssh/config
     with hardened SSH client options (IdentitiesOnly, ForwardAgent no, etc.)
  3. Optionally installs the public key into the host's ~/.ssh/authorized_keys
  4. Generates hardened .rdp profile (NLA enforced, unnecessary redirections
     disabled, fullscreen multimon + dynamic resolution) and platform launchers
  5. Creates a web shortcut to https://<REDIRECT_DOMAIN> (or Tailscale DNS)

Options:
  --config <path>       Path to config file (default: ./config.env)
  --output-dir <dir>    Directory for generated repo-side files (default: repo dir)
  --desktop-dir <dir>   Desktop directory for shortcuts (default: ~/Desktop)
  --dry-run             Print planned actions without making changes
  --check               Run read-only connectivity and security posture checks
  --skip-install        Skip installing missing packages
  --copy-key            Copy SSH public key to host authorized_keys
  --open-web            Open the T3 Code web URL in the default browser
  -h, --help            Show this help
EOF
}

while [ $# -gt 0 ]; do
    case "$1" in
        --config)
            CONFIG_PATH="$2"
            shift 2
            ;;
        --output-dir)
            OUTPUT_DIR="$2"
            shift 2
            ;;
        --desktop-dir)
            DESKTOP_DIR="$2"
            shift 2
            ;;
        --dry-run)
            DRY_RUN=true
            shift
            ;;
        --check)
            CHECK_ONLY=true
            shift
            ;;
        --skip-install)
            SKIP_INSTALL=true
            shift
            ;;
        --copy-key)
            COPY_KEY=true
            shift
            ;;
        --open-web)
            OPEN_WEB=true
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
OS="$(detect_os)"

if [ "$OS" = "unknown" ]; then
    log_err "Unsupported OS: $(uname -s). Use setup-client.ps1 on Windows."
    exit 1
fi

if [ -z "$HOST_ADDRESS" ]; then
    log_err "HOST_ADDRESS (or HOST_TAILSCALE_DNS) must be set in $CONFIG_PATH."
    exit 1
fi

KEY_PATH_EXPANDED="$(expand_tilde "$SSH_KEY_PATH")"
SSH_CONFIG_FILE="$HOME/.ssh/config"
RDP_FILENAME="${HOST_DISPLAY_NAME}-Remote-Desktop.rdp"
REPO_RDP_FILE="$OUTPUT_DIR/$RDP_FILENAME"
WEB_URL="$(get_t3_web_url)"

run_client_checks() {
    log_info "Checking client readiness and security posture on $OS (config: $CONFIG_PATH)..."

    # 1. Config & SSH file permissions
    check_strict_perms "$CONFIG_PATH" "600" "config file ($CONFIG_PATH)"
    if [ -d "$HOME/.ssh" ]; then
        check_strict_perms "$HOME/.ssh" "700" "$HOME/.ssh"
    fi
    if [ -f "$KEY_PATH_EXPANDED" ]; then
        check_strict_perms "$KEY_PATH_EXPANDED" "600" "SSH private key ($KEY_PATH_EXPANDED)"
    fi
    if [ -f "$SSH_CONFIG_FILE" ]; then
        check_strict_perms "$SSH_CONFIG_FILE" "600" "$SSH_CONFIG_FILE"
    fi

    # 2. Tailscale
    if command -v tailscale >/dev/null 2>&1; then
        check_pass "Tailscale CLI installed"
        if tailscale status >/dev/null 2>&1; then
            check_pass "Tailscale connected"
        else
            check_fail "Tailscale is installed but not connected (run: sudo tailscale up)"
        fi
    else
        check_fail "Tailscale is not installed"
    fi

    # 3. SSH key & hardened config
    if [ -f "$KEY_PATH_EXPANDED" ] && [ -f "${KEY_PATH_EXPANDED}.pub" ]; then
        check_pass "SSH key pair exists at $KEY_PATH_EXPANDED"
    else
        check_fail "SSH key pair missing at $KEY_PATH_EXPANDED"
    fi

    if [ -f "$SSH_CONFIG_FILE" ] && grep -q "^Host ${HOST_ALIAS}$" "$SSH_CONFIG_FILE"; then
        check_pass "$SSH_CONFIG_FILE contains Host $HOST_ALIAS"
        if grep -q "IdentitiesOnly yes" "$SSH_CONFIG_FILE" && grep -q "ForwardAgent no" "$SSH_CONFIG_FILE"; then
            check_pass "$SSH_CONFIG_FILE enforces IdentitiesOnly yes and ForwardAgent no"
        else
            check_warn "$SSH_CONFIG_FILE is missing hardened directives; re-run 'remote-computer client'"
        fi
    else
        check_fail "$SSH_CONFIG_FILE is missing Host $HOST_ALIAS"
    fi

    if command -v ssh >/dev/null 2>&1; then
        if ssh -o BatchMode=yes -o ConnectTimeout=5 "$HOST_ALIAS" "true" >/dev/null 2>&1; then
            check_pass "Passwordless SSH to $HOST_ALIAS works"
        else
            check_warn "SSH to $HOST_ALIAS did not succeed non-interactively (key may need --copy-key or host is offline)"
        fi
    fi

    # 4. RDP client & hardened profile
    if [ "$RDP_ENABLED" = "true" ]; then
        if [ -f "$REPO_RDP_FILE" ]; then
            if grep -Fq "enablecredsspsupport:i:1" "$REPO_RDP_FILE" && grep -Fq "redirectdrives:i:0" "$REPO_RDP_FILE"; then
                check_pass "Hardened RDP profile exists (NLA enabled, drives disabled): $REPO_RDP_FILE"
            else
                check_warn "RDP profile at $REPO_RDP_FILE is missing hardening directives; re-run 'remote-computer client'"
            fi
        else
            check_fail "RDP profile missing: $REPO_RDP_FILE"
        fi

        if [ "$OS" = "linux" ]; then
            if command -v xfreerdp3 >/dev/null 2>&1 || command -v xfreerdp >/dev/null 2>&1 || command -v remmina >/dev/null 2>&1; then
                check_pass "Linux RDP client available (FreeRDP or Remmina)"
            else
                check_warn "Neither xfreerdp3, xfreerdp, nor remmina is installed"
            fi
        elif [ "$OS" = "macos" ]; then
            if [ -d "/Applications/Windows App.app" ] || [ -d "/Applications/Microsoft Remote Desktop.app" ] || command -v xfreerdp3 >/dev/null 2>&1 || command -v xfreerdp >/dev/null 2>&1; then
                check_pass "macOS RDP client available"
            else
                check_warn "Install 'Windows App' (Microsoft RDP client) for macOS"
            fi
        fi
    fi

    # 5. Web URL
    if [ -n "$WEB_URL" ]; then
        check_pass "T3 Code URL configured: $WEB_URL"
    else
        check_warn "No REDIRECT_DOMAIN or HOST_TAILSCALE_DNS configured"
    fi

    if [ "$CHECK_FAILURES" -gt 0 ]; then
        log_err "Client check completed with $CHECK_FAILURES failure(s)."
        return 1
    fi
    log_ok "All critical client checks passed."
    return 0
}

if [ "$CHECK_ONLY" = "true" ]; then
    run_client_checks
    exit $?
fi

log_info "Starting client setup on $OS (target: $HOST_ALIAS -> $HOST_ADDRESS, dry-run: $DRY_RUN)"

ensure_strict_file_perms "$CONFIG_PATH" 600

# 1. Dependencies
if [ "$SKIP_INSTALL" != "true" ]; then
    for cmd in curl git; do
        if ! command -v "$cmd" >/dev/null 2>&1; then
            log_info "Installing missing tool: $cmd"
            install_pkg "$cmd" "$cmd" "$cmd" "$cmd" || true
        fi
    done

    if ! command -v ssh >/dev/null 2>&1; then
        log_info "Installing OpenSSH client..."
        install_pkg openssh-client openssh-clients openssh openssh || true
    fi

    ensure_tailscale_installed

    if [ "$RDP_ENABLED" = "true" ]; then
        if [ "$OS" = "linux" ]; then
            if ! command -v xfreerdp3 >/dev/null 2>&1 && ! command -v xfreerdp >/dev/null 2>&1 && ! command -v remmina >/dev/null 2>&1; then
                log_info "Installing RDP client (FreeRDP / Remmina)..."
                install_pkg freerdp3-x11 freerdp freerdp freerdp || install_pkg freerdp2-x11 freerdp freerdp freerdp || install_pkg remmina remmina remmina remmina || true
            fi
        elif [ "$OS" = "macos" ]; then
            if [ ! -d "/Applications/Windows App.app" ] && [ ! -d "/Applications/Microsoft Remote Desktop.app" ]; then
                if command -v brew >/dev/null 2>&1; then
                    log_info "Installing Microsoft Windows App (RDP client) via Homebrew..."
                    run_cmd brew install --cask windows-app || log_warn "Could not install windows-app cask; install 'Windows App' from the Mac App Store."
                else
                    log_warn "Install 'Windows App' from the Mac App Store for macOS RDP."
                fi
            fi
        fi
    fi
fi

# 2. SSH Ed25519 key
setup_ssh_key() {
    local key_dir
    key_dir="$(dirname "$KEY_PATH_EXPANDED")"
    if [ -f "$KEY_PATH_EXPANDED" ] && [ -f "${KEY_PATH_EXPANDED}.pub" ]; then
        ensure_strict_file_perms "$KEY_PATH_EXPANDED" 600
        log_ok "SSH key already exists: $KEY_PATH_EXPANDED"
        return 0
    fi

    if [ "$DRY_RUN" = "true" ]; then
        log_dry "mkdir -p $key_dir && chmod 700 $key_dir && ssh-keygen -t ed25519 -N '' -f $KEY_PATH_EXPANDED && chmod 600 $KEY_PATH_EXPANDED"
        return 0
    fi

    mkdir -p "$key_dir"
    chmod 700 "$key_dir"
    local comment
    comment="${USER:-$(id -un)}@$(hostname -s 2>/dev/null || hostname)"
    ssh-keygen -t ed25519 -N "" -C "$comment" -f "$KEY_PATH_EXPANDED"
    chmod 600 "$KEY_PATH_EXPANDED"
    chmod 644 "${KEY_PATH_EXPANDED}.pub"
    log_ok "Generated Ed25519 SSH key: $KEY_PATH_EXPANDED"
}

setup_ssh_key

# 3. ~/.ssh/config (idempotent hardened managed block)
upsert_ssh_config "$SSH_CONFIG_FILE"

# 4. Authorize SSH key on host if requested
if [ "$COPY_KEY" = "true" ]; then
    if [ "$DRY_RUN" = "true" ]; then
        log_dry "Copy ${KEY_PATH_EXPANDED}.pub to ${SSH_USER}@${HOST_ADDRESS}:~/.ssh/authorized_keys"
    elif command -v ssh-copy-id >/dev/null 2>&1; then
        log_info "Installing SSH public key on ${SSH_USER}@${HOST_ADDRESS}..."
        ssh-copy-id -i "${KEY_PATH_EXPANDED}.pub" -p "$SSH_PORT" "${SSH_USER}@${HOST_ADDRESS}"
        log_ok "SSH public key installed on host."
    else
        pub_key="$(cat "${KEY_PATH_EXPANDED}.pub")"
        ssh -p "$SSH_PORT" "${SSH_USER}@${HOST_ADDRESS}" \
            "umask 077; mkdir -p ~/.ssh; touch ~/.ssh/authorized_keys; chmod 700 ~/.ssh; chmod 600 ~/.ssh/authorized_keys; grep -qxF '$pub_key' ~/.ssh/authorized_keys || printf '%s\n' '$pub_key' >> ~/.ssh/authorized_keys"
        log_ok "SSH public key installed on host."
    fi
else
    log_info "To authorize your SSH key on the host, run: remote-computer client --copy-key"
fi

# 5. RDP profile & platform launchers
if [ "$RDP_ENABLED" = "true" ]; then
    write_rdp_profile "$REPO_RDP_FILE"
    if [ -d "$DESKTOP_DIR" ]; then
        write_rdp_profile "$DESKTOP_DIR/$RDP_FILENAME"
    fi

    if [ "$OS" = "linux" ]; then
        local_remmina="$HOME/.local/share/remmina/remote-computer-${HOST_ALIAS}.remmina"
        write_remmina_profile "$local_remmina"

        app_dir="$HOME/.local/share/applications"
        rdp_desktop="$app_dir/remote-computer-rdp-${HOST_ALIAS}.desktop"
        if [ "$DRY_RUN" = "true" ]; then
            log_dry "Write Linux desktop entry $rdp_desktop"
        else
            mkdir -p "$app_dir"
            cat > "$rdp_desktop" <<EOF
[Desktop Entry]
Type=Application
Name=${HOST_DISPLAY_NAME} Remote Desktop
Comment=Connect to ${HOST_DISPLAY_NAME} (${HOST_ADDRESS}) over Tailscale RDP
Exec=${REPO_DIR}/scripts/rdp-connect.sh --config ${CONFIG_PATH}
Terminal=false
Categories=Network;RemoteAccess;
EOF
            chmod 644 "$rdp_desktop"
            log_ok "Created RDP application launcher: $rdp_desktop"
        fi
    elif [ "$OS" = "macos" ]; then
        cmd_launcher="$OUTPUT_DIR/${HOST_DISPLAY_NAME}-Remote-Desktop.command"
        if [ "$DRY_RUN" = "true" ]; then
            log_dry "Write macOS launcher $cmd_launcher"
        else
            cat > "$cmd_launcher" <<EOF
#!/usr/bin/env bash
exec "${REPO_DIR}/scripts/rdp-connect.sh" --config "${CONFIG_PATH}"
EOF
            chmod +x "$cmd_launcher"
            log_ok "Created macOS RDP launcher: $cmd_launcher"
        fi
    fi
fi

# 6. T3 Code web bookmark / shortcut
if [ -n "$WEB_URL" ]; then
    if [ "$OS" = "linux" ]; then
        web_desktop="$HOME/.local/share/applications/remote-computer-t3-${HOST_ALIAS}.desktop"
        if [ "$DRY_RUN" = "true" ]; then
            log_dry "Write Linux web shortcut for $WEB_URL ($web_desktop)"
        else
            mkdir -p "$(dirname "$web_desktop")"
            cat > "$web_desktop" <<EOF
[Desktop Entry]
Type=Link
Name=${HOST_DISPLAY_NAME} T3 Code
Comment=Open T3 Code on ${HOST_DISPLAY_NAME}
URL=${WEB_URL}
EOF
            chmod 644 "$web_desktop"
            if [ -d "$DESKTOP_DIR" ]; then
                cp "$web_desktop" "$DESKTOP_DIR/${HOST_DISPLAY_NAME}-T3-Code.desktop"
                chmod +x "$DESKTOP_DIR/${HOST_DISPLAY_NAME}-T3-Code.desktop"
            fi
            log_ok "Created T3 Code web shortcut: $WEB_URL"
        fi
    elif [ "$OS" = "macos" ]; then
        webloc_content="<?xml version=\"1.0\" encoding=\"UTF-8\"?>
<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">
<plist version=\"1.0\">
<dict>
  <key>URL</key>
  <string>${WEB_URL}</string>
</dict>
</plist>"
        if [ "$DRY_RUN" = "true" ]; then
            log_dry "Write macOS .webloc shortcut for $WEB_URL"
        else
            printf '%s\n' "$webloc_content" > "$OUTPUT_DIR/${HOST_DISPLAY_NAME}-T3-Code.webloc"
            if [ -d "$DESKTOP_DIR" ]; then
                printf '%s\n' "$webloc_content" > "$DESKTOP_DIR/${HOST_DISPLAY_NAME}-T3-Code.webloc"
            fi
            log_ok "Created macOS web bookmark: $WEB_URL"
        fi
    fi

    if [ "$OPEN_WEB" = "true" ]; then
        if [ "$OS" = "macos" ]; then
            run_cmd open "$WEB_URL"
        elif command -v xdg-open >/dev/null 2>&1; then
            run_cmd xdg-open "$WEB_URL"
        else
            log_info "Open in your browser: $WEB_URL"
        fi
    fi
fi

log_ok "Client setup complete."
log_info "SSH: remote-computer ssh${SSH_FORWARD_ALIAS:+ (or remote-computer ssh forward)}"
if [ "$RDP_ENABLED" = "true" ]; then
    log_info "RDP: remote-computer rdp (or open $REPO_RDP_FILE)"
fi
if [ -n "$WEB_URL" ]; then
    log_info "T3 Code: remote-computer web ($WEB_URL)"
fi
