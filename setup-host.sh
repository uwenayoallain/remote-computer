#!/usr/bin/env bash
set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
source "$REPO_DIR/lib/common.sh"

CONFIG_PATH="$REPO_DIR/config.env"
SKIP_INSTALL=false
SET_RDP_PASSWORD=false
GENERATE_RDP_PASSWORD=false
INSTALL_REDIRECT_TIMER=true
HARDEN_ONLY=false
FORCE_KEY_ONLY=false

usage() {
    cat <<'EOF'
Usage: ./setup-host.sh [options]

Configure or harden a Linux or macOS machine as your main remote computer
over Tailscale:
  1. Tailscale daemon and connectivity
  2. OpenSSH server and ~/.ssh/authorized_keys
  3. Remote Desktop (Linux GNOME Remote Desktop with NLA on port 3389,
     or macOS Screen Sharing guidance)
  4. T3 Code background service (`t3 up --connect --no-lan --yes`)
  5. Optional Cloudflare redirect sync + background timer

Options:
  --config <path>          Path to config file (default: ./config.env)
  --dry-run                Print planned actions without changing the system
  --check                  Run read-only readiness and security posture checks
  --harden                 Run security hardening mode (SSH key-only + Tailscale
                           bind, firewall restricted to tailscale0, strict file
                           permissions, and T3 local-only verification)
  --force-key-only         Allow PasswordAuthentication no even if
                           ~/.ssh/authorized_keys has no keys yet
  --skip-install           Skip installing missing system packages
  --set-rdp-password       Prompt to set GNOME Remote Desktop RDP credentials
  --generate-rdp-password  Generate a strong random RDP password via openssl
  --no-redirect-timer      Skip installing systemd/launchd redirect sync timer
  -h, --help               Show this help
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
        --check)
            CHECK_ONLY=true
            shift
            ;;
        --harden)
            HARDEN_ONLY=true
            shift
            ;;
        --force-key-only)
            FORCE_KEY_ONLY=true
            shift
            ;;
        --skip-install)
            SKIP_INSTALL=true
            shift
            ;;
        --set-rdp-password)
            SET_RDP_PASSWORD=true
            shift
            ;;
        --generate-rdp-password)
            GENERATE_RDP_PASSWORD=true
            shift
            ;;
        --no-redirect-timer)
            INSTALL_REDIRECT_TIMER=false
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
    log_err "Unsupported OS: $(uname -s). Use setup-host.ps1 on Windows."
    exit 1
fi

ensure_gnome_dbus_env() {
    if [ "$OS" != "linux" ]; then
        return 0
    fi
    local uid
    uid="$(id -u)"
    if [ -z "${XDG_RUNTIME_DIR:-}" ] && [ -d "/run/user/$uid" ]; then
        export XDG_RUNTIME_DIR="/run/user/$uid"
    fi
    if [ -z "${DBUS_SESSION_BUS_ADDRESS:-}" ] && [ -S "/run/user/$uid/bus" ]; then
        export DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/$uid/bus"
    fi
}

check_sshd_password_auth_disabled() {
    local harden_conf="/etc/ssh/sshd_config.d/99-remote-computer-hardening.conf"
    if command -v sshd >/dev/null 2>&1; then
        local effective=""
        effective="$(sshd -T 2>/dev/null | awk '$1 == "passwordauthentication" { print $2; exit }' || true)"
        if [ "$effective" = "no" ]; then
            check_pass "SSH PasswordAuthentication is disabled (sshd -T)"
            return 0
        elif [ "$effective" = "yes" ]; then
            check_warn "SSH PasswordAuthentication is enabled; run 'remote-computer harden' after adding SSH keys"
            return 0
        fi
    fi

    if [ -f "$harden_conf" ] && grep -qiE '^[[:space:]]*PasswordAuthentication[[:space:]]+no' "$harden_conf"; then
        check_pass "SSH hardening config disables PasswordAuthentication ($harden_conf)"
    elif [ -f "/etc/ssh/sshd_config" ] && grep -qiE '^[[:space:]]*PasswordAuthentication[[:space:]]+no' /etc/ssh/sshd_config; then
        check_pass "SSH config disables PasswordAuthentication (/etc/ssh/sshd_config)"
    else
        check_warn "SSH PasswordAuthentication no not confirmed; run 'remote-computer harden' to enforce key-only SSH"
    fi
}

check_t3_local_only_posture() {
    if [ "$T3_ENABLED" != "true" ]; then
        return 0
    fi

    if [ "${T3_LOCAL_ONLY:-true}" = "true" ]; then
        case " ${T3_UP_ARGS:-} " in
            *" --lan "*)
                check_warn "T3_LOCAL_ONLY=true but T3_UP_ARGS contains --lan; prefer '--connect --no-lan --yes'"
                ;;
            *)
                check_pass "T3_UP_ARGS keeps T3 Code off LAN (${T3_UP_ARGS:-default})"
                ;;
        esac

        if command -v ss >/dev/null 2>&1; then
            local exposed
            exposed="$(ss -tlnH 'sport = :3773' 2>/dev/null | awk '{print $4}' | grep -vE '^(127\.|\[::1\]:|::1:)' || true)"
            if [ -n "$exposed" ]; then
                check_warn "Port 3773 is listening on non-loopback address ($exposed); run: t3 up --connect --no-lan --yes"
            else
                check_pass "Port 3773 is not exposed on non-loopback interfaces"
            fi
        fi
    fi
}

check_firewall_and_rdp_exposure() {
    if [ "$OS" != "linux" ]; then
        return 0
    fi

    local ufw_status=""
    if command -v ufw >/dev/null 2>&1; then
        ufw_status="$(sudo -n ufw status verbose 2>/dev/null || ufw status verbose 2>/dev/null || true)"
        if printf '%s\n' "$ufw_status" | grep -qi "Status: active"; then
            check_pass "UFW firewall is active"
            if printf '%s\n' "$ufw_status" | grep -qi "Default: deny (incoming)"; then
                check_pass "UFW default incoming policy is deny"
            else
                check_warn "UFW default incoming policy is not deny; run 'remote-computer harden'"
            fi
            if [ "$RDP_ENABLED" = "true" ]; then
                local broad_rdp
                broad_rdp="$(printf '%s\n' "$ufw_status" | grep -E "(^|[[:space:]])${RDP_PORT}(/tcp)?[[:space:]]+ALLOW" | grep -viE "tailscale0|100\.64\.0\.0/10" || true)"
                if [ -n "$broad_rdp" ]; then
                    check_fail "UFW allows RDP port $RDP_PORT on non-Tailscale interfaces: $broad_rdp"
                else
                    check_pass "UFW does not expose RDP port $RDP_PORT outside Tailscale"
                fi
            fi
            if [ "${T3_LOCAL_ONLY:-true}" = "true" ]; then
                local broad_t3
                broad_t3="$(printf '%s\n' "$ufw_status" | grep -E '(^|[[:space:]])3773(/tcp)?[[:space:]]+ALLOW' || true)"
                if [ -n "$broad_t3" ]; then
                    check_warn "UFW has an allow rule for port 3773; remove it when using Tailscale Serve"
                fi
            fi
        elif printf '%s\n' "$ufw_status" | grep -qi "Status: inactive"; then
            check_warn "UFW firewall is installed but INACTIVE (run 'remote-computer harden' to restrict SSH/RDP to tailscale0)"
        else
            check_warn "Could not read UFW status without sudo; verify with: sudo ufw status verbose"
        fi
    else
        check_warn "ufw is not installed; verify your host firewall restricts SSH ($SSH_PORT) and RDP ($RDP_PORT) to tailscale0"
    fi

    if [ "$RDP_ENABLED" = "true" ] && command -v ss >/dev/null 2>&1; then
        local rdp_binds
        rdp_binds="$(ss -tlnH "sport = :${RDP_PORT}" 2>/dev/null | awk '{print $4}' || true)"
        if [ -n "$rdp_binds" ]; then
            if printf '%s\n' "$rdp_binds" | grep -qE '^(\*|0\.0\.0\.0|\[::\]|::):'; then
                if printf '%s\n' "$ufw_status" | grep -qi "Status: active"; then
                    check_pass "RDP port $RDP_PORT is protected by active UFW policy"
                else
                    check_warn "RDP port $RDP_PORT is listening on all interfaces ($rdp_binds) without confirmed active UFW firewall"
                fi
            else
                check_pass "RDP port $RDP_PORT is bound to specific address(es): $rdp_binds"
            fi
        fi
    fi
}

check_host_file_permissions() {
    check_strict_perms "$CONFIG_PATH" "600" "config file ($CONFIG_PATH)"
    if [ -d "$HOME/.ssh" ]; then
        check_strict_perms "$HOME/.ssh" "700" "$HOME/.ssh"
    fi
    if [ -f "$HOME/.ssh/authorized_keys" ]; then
        check_strict_perms "$HOME/.ssh/authorized_keys" "600" "$HOME/.ssh/authorized_keys"
    fi
    if [ -f "$HOME/.ssh/config" ]; then
        check_strict_perms "$HOME/.ssh/config" "600" "$HOME/.ssh/config"
    fi
    local keyf
    for keyf in "$HOME/.ssh"/id_*; do
        [ -f "$keyf" ] || continue
        case "$keyf" in
            *.pub) continue ;;
        esac
        check_strict_perms "$keyf" "600" "SSH private key ($keyf)"
    done
    local cf_token_file="$HOME/.config/remote-computer/cloudflare.token"
    if [ -f "$cf_token_file" ]; then
        check_strict_perms "$cf_token_file" "600" "Cloudflare token file ($cf_token_file)"
    fi
}

run_host_checks() {
    log_info "Checking host readiness and security posture on $OS (config: $CONFIG_PATH)..."

    # 1. Tailscale
    if command -v tailscale >/dev/null 2>&1; then
        check_pass "Tailscale CLI installed"
        if tailscale status >/dev/null 2>&1; then
            local ts_ip
            ts_ip="$(get_tailscale_ipv4)"
            check_pass "Tailscale connected (IPv4: ${ts_ip:-unknown})"
        else
            check_fail "Tailscale is installed but not connected (run: sudo tailscale up)"
        fi
    else
        check_fail "Tailscale is not installed"
    fi

    # 2. SSH Server & hardening posture
    if [ "$OS" = "linux" ]; then
        if systemctl is-active --quiet ssh 2>/dev/null || systemctl is-active --quiet sshd 2>/dev/null; then
            check_pass "OpenSSH server service is active"
        else
            check_fail "OpenSSH server service (ssh/sshd) is not active"
        fi
    elif [ "$OS" = "macos" ]; then
        if nc -z 127.0.0.1 "$SSH_PORT" >/dev/null 2>&1; then
            check_pass "SSH is listening on port $SSH_PORT"
        else
            check_fail "SSH (Remote Login) is not listening on port $SSH_PORT"
        fi
    fi

    if has_authorized_ssh_keys "$HOME/.ssh/authorized_keys"; then
        check_pass "$HOME/.ssh/authorized_keys contains at least one SSH key"
    elif [ -f "$HOME/.ssh/authorized_keys" ]; then
        check_warn "$HOME/.ssh/authorized_keys exists but has no keys yet"
    else
        check_warn "$HOME/.ssh/authorized_keys not created yet"
    fi

    check_sshd_password_auth_disabled

    # 3. Firewall & RDP exposure
    check_firewall_and_rdp_exposure

    # 4. Remote Desktop
    if [ "$RDP_ENABLED" = "true" ]; then
        if [ "$OS" = "linux" ]; then
            ensure_gnome_dbus_env
            if command -v grdctl >/dev/null 2>&1; then
                if systemctl --user is-active --quiet gnome-remote-desktop.service 2>/dev/null; then
                    check_pass "gnome-remote-desktop.service (user) is active"
                else
                    check_fail "gnome-remote-desktop.service (user) is not active"
                fi
                if grdctl status 2>/dev/null | grep -qi "Status: enabled"; then
                    check_pass "GNOME Remote Desktop RDP is enabled"
                else
                    check_warn "GNOME Remote Desktop RDP status could not be confirmed as enabled"
                fi
            else
                check_fail "grdctl (gnome-remote-desktop) is not installed"
            fi
        elif [ "$OS" = "macos" ]; then
            if launchctl print system/com.apple.screensharing >/dev/null 2>&1; then
                check_pass "macOS Screen Sharing service is loaded"
            else
                check_warn "macOS Screen Sharing does not appear to be enabled"
            fi
        fi
    fi

    # 5. T3 Code
    if [ "$T3_ENABLED" = "true" ]; then
        if command -v t3 >/dev/null 2>&1; then
            check_pass "t3 CLI installed ($(command -v t3))"
            if t3 status --json >/dev/null 2>&1; then
                check_pass "t3 status succeeded"
            else
                check_warn "t3 background service status could not be verified (run: t3 up --connect --no-lan --yes)"
            fi
        else
            check_fail "t3 CLI is not installed"
        fi
        check_t3_local_only_posture
    fi

    # 6. Strict file permissions
    check_host_file_permissions

    # 7. Cloudflare redirect credentials
    if [ -n "${CLOUDFLARE_ACCOUNT_ID:-}" ] && [ -n "${CLOUDFLARE_KV_NAMESPACE_ID:-}" ]; then
        local cf_token_file="$HOME/.config/remote-computer/cloudflare.token"
        if [ -n "${CLOUDFLARE_API_TOKEN:-}" ] || [ -s "$cf_token_file" ] || [ -f "$HOME/.config/.wrangler/config/default.toml" ]; then
            check_pass "Cloudflare redirect credentials available for ${REDIRECT_DOMAIN:-KV}"
        else
            check_warn "Cloudflare IDs set, but no token found in CLOUDFLARE_API_TOKEN, $cf_token_file, or Wrangler OAuth"
        fi
    fi

    if [ "$CHECK_FAILURES" -gt 0 ]; then
        log_err "Host check completed with $CHECK_FAILURES failure(s)."
        return 1
    fi
    log_ok "All critical host checks passed."
    return 0
}

harden_file_permissions() {
    log_info "Enforcing strict file permissions..."
    ensure_strict_file_perms "$CONFIG_PATH" 600
    if [ -d "$HOME/.ssh" ]; then
        ensure_strict_file_perms "$HOME/.ssh" 700
    fi
    if [ -f "$HOME/.ssh/authorized_keys" ]; then
        ensure_strict_file_perms "$HOME/.ssh/authorized_keys" 600
    fi
    if [ -f "$HOME/.ssh/config" ]; then
        ensure_strict_file_perms "$HOME/.ssh/config" 600
    fi
    local keyf
    for keyf in "$HOME/.ssh"/id_*; do
        [ -f "$keyf" ] || continue
        case "$keyf" in
            *.pub) continue ;;
        esac
        ensure_strict_file_perms "$keyf" 600
    done
    local cf_token_file="$HOME/.config/remote-computer/cloudflare.token"
    if [ -f "$cf_token_file" ]; then
        ensure_strict_file_perms "$(dirname "$cf_token_file")" 700
        ensure_strict_file_perms "$cf_token_file" 600
    fi
    local rdp_key="$HOME/.local/share/gnome-remote-desktop/rdp-tls.key"
    if [ -f "$rdp_key" ]; then
        ensure_strict_file_perms "$rdp_key" 600
    fi
    log_ok "Strict file permissions enforced."
}

harden_ssh_host() {
    log_info "Applying OpenSSH server hardening..."
    local ts_ipv4 ts_ipv6 disable_passwords="false"
    ts_ipv4="$(get_tailscale_ipv4)"
    ts_ipv6="$(get_tailscale_ipv6)"

    if [ -z "$ts_ipv4" ] && [ "$DRY_RUN" = "true" ]; then
        ts_ipv4="${HOST_ADDRESS:-100.64.0.10}"
    fi

    if has_authorized_ssh_keys "$HOME/.ssh/authorized_keys"; then
        disable_passwords="true"
    elif [ "$FORCE_KEY_ONLY" = "true" ]; then
        disable_passwords="true"
        log_warn "--force-key-only specified with no keys found in $HOME/.ssh/authorized_keys"
    else
        log_warn "$HOME/.ssh/authorized_keys has no keys; keeping PasswordAuthentication enabled to avoid lockout."
        log_warn "Install a client key first (remote-computer client --copy-key) or pass --force-key-only."
    fi

    if [ -z "$ts_ipv4" ]; then
        log_warn "Tailscale IPv4 not detected; omitting ListenAddress to avoid locking out SSH."
    fi

    local conf_dir="/etc/ssh/sshd_config.d"
    local conf_file="$conf_dir/99-remote-computer-hardening.conf"
    local rendered
    rendered="$(render_sshd_hardening_conf "$ts_ipv4" "$ts_ipv6" "$disable_passwords")"

    if [ "$DRY_RUN" = "true" ]; then
        log_dry "Would write $conf_file:"
        printf '%s\n' "$rendered" | sed 's/^/[dry-run]   /'
        log_dry "sudo sshd -t && reload ssh/sshd service"
        return 0
    fi

    if [ ! -d "$conf_dir" ]; then
        run_sudo mkdir -p "$conf_dir"
    fi

    local backup_file=""
    if [ -f "$conf_file" ]; then
        backup_file="$(mktemp)"
        cp "$conf_file" "$backup_file"
    fi

    local staged_file
    staged_file="$(mktemp)"
    printf '%s\n' "$rendered" > "$staged_file"
    chmod 644 "$staged_file"

    run_sudo cp "$staged_file" "$conf_file"
    rm -f "$staged_file"

    if ! run_sudo sshd -t; then
        log_err "sshd -t validation failed; rolling back $conf_file"
        if [ -n "$backup_file" ] && [ -f "$backup_file" ]; then
            run_sudo cp "$backup_file" "$conf_file"
            rm -f "$backup_file"
        else
            run_sudo rm -f "$conf_file"
        fi
        return 1
    fi
    if [ -n "$backup_file" ] && [ -f "$backup_file" ]; then
        rm -f "$backup_file"
    fi

    if [ "$OS" = "linux" ] && command -v systemctl >/dev/null 2>&1; then
        if systemctl is-active --quiet ssh.service 2>/dev/null; then
            run_sudo systemctl reload ssh.service
        elif systemctl is-active --quiet sshd.service 2>/dev/null; then
            run_sudo systemctl reload sshd.service
        fi
    elif [ "$OS" = "macos" ]; then
        run_sudo launchctl kickstart -k system/com.openssh.sshd || true
    fi
    log_ok "Validated with sshd -t and applied SSH hardening ($conf_file)"
}

harden_firewall_host() {
    if [ "$OS" != "linux" ]; then
        log_info "On macOS, verify Application Firewall is enabled in System Settings > Network > Firewall."
        return 0
    fi

    if ! command -v ufw >/dev/null 2>&1; then
        log_warn "ufw is not installed; configure your firewall manually to allow SSH ($SSH_PORT) and RDP ($RDP_PORT) only on tailscale0."
        return 0
    fi

    log_info "Hardening UFW firewall (restrict SSH/RDP to tailscale0, deny incoming elsewhere)..."
    if [ "$DRY_RUN" = "true" ]; then
        log_dry "sudo ufw default deny incoming"
        log_dry "sudo ufw default allow outgoing"
        log_dry "sudo ufw allow in on tailscale0 to any port $SSH_PORT proto tcp"
        if [ "$RDP_ENABLED" = "true" ]; then
            log_dry "sudo ufw allow in on tailscale0 to any port $RDP_PORT proto tcp"
        fi
        log_dry "Ensure port 3773 is NOT opened on LAN (T3_LOCAL_ONLY=${T3_LOCAL_ONLY:-true})"
        log_dry "sudo ufw --force enable (only when tailscale0 is connected)"
        return 0
    fi

    run_sudo ufw default deny incoming >/dev/null
    run_sudo ufw default allow outgoing >/dev/null
    run_sudo ufw allow in on tailscale0 to any port "$SSH_PORT" proto tcp >/dev/null
    if [ "$RDP_ENABLED" = "true" ]; then
        run_sudo ufw allow in on tailscale0 to any port "$RDP_PORT" proto tcp >/dev/null
    fi

    if tailscale status >/dev/null 2>&1; then
        run_sudo ufw --force enable >/dev/null
        log_ok "UFW enabled: default deny incoming; SSH ($SSH_PORT)$([ "$RDP_ENABLED" = "true" ] && printf ' and RDP (%s)' "$RDP_PORT") allowed only on tailscale0."
    else
        log_warn "Tailscale is not connected yet; added UFW rules for tailscale0 but did not enable UFW to prevent lockout."
    fi
}

run_harden_mode() {
    log_info "Running host security hardening on $OS (dry-run: $DRY_RUN)..."
    harden_file_permissions
    harden_ssh_host
    harden_firewall_host
    check_t3_local_only_posture
    log_ok "Security hardening complete."
}

if [ "$CHECK_ONLY" = "true" ]; then
    run_host_checks
    exit $?
fi

if [ "$HARDEN_ONLY" = "true" ]; then
    run_harden_mode
    exit $?
fi

log_info "Starting host setup on $OS (alias: $HOST_ALIAS, dry-run: $DRY_RUN)"

# Enforce strict permissions on config.env from the start
ensure_strict_file_perms "$CONFIG_PATH" 600

# 1. Base dependencies and Tailscale
if [ "$SKIP_INSTALL" != "true" ]; then
    for cmd in curl git; do
        if ! command -v "$cmd" >/dev/null 2>&1; then
            log_info "Installing missing tool: $cmd"
            install_pkg "$cmd" "$cmd" "$cmd" "$cmd" || true
        fi
    done
    ensure_tailscale_installed
fi

if command -v tailscale >/dev/null 2>&1; then
    if ! tailscale status >/dev/null 2>&1; then
        log_warn "Tailscale is not logged in yet. Run: sudo tailscale up"
    else
        log_ok "Tailscale is connected."
    fi
fi

# 2. SSH Server and authorized_keys
setup_ssh_host() {
    log_info "Configuring SSH host..."
    if [ "$OS" = "linux" ]; then
        if [ "$SKIP_INSTALL" != "true" ] && ! command -v sshd >/dev/null 2>&1; then
            install_pkg openssh-server openssh-server openssh openssh || true
        fi
        if command -v systemctl >/dev/null 2>&1; then
            if systemctl list-unit-files ssh.service >/dev/null 2>&1 && systemctl list-unit-files ssh.service | grep -q '^ssh\.service'; then
                run_sudo systemctl enable --now ssh.service
            else
                run_sudo systemctl enable --now sshd.service
            fi
        fi
    elif [ "$OS" = "macos" ]; then
        log_info "Enabling macOS Remote Login (SSH)..."
        if [ "$DRY_RUN" = "true" ]; then
            log_dry "sudo systemsetup -setremotelogin on"
        else
            run_sudo systemsetup -setremotelogin on || log_warn "Enable Remote Login in System Settings > General > Sharing > Remote Login."
        fi
    fi

    if [ "$DRY_RUN" = "true" ]; then
        log_dry "mkdir -p $HOME/.ssh && chmod 700 $HOME/.ssh && touch $HOME/.ssh/authorized_keys && chmod 600 $HOME/.ssh/authorized_keys"
    else
        mkdir -p "$HOME/.ssh"
        chmod 700 "$HOME/.ssh"
        touch "$HOME/.ssh/authorized_keys"
        chmod 600 "$HOME/.ssh/authorized_keys"
        log_ok "Prepared $HOME/.ssh/authorized_keys"
    fi
}

setup_ssh_host

# 3. Remote Desktop (GNOME Remote Desktop on Linux / Screen Sharing on macOS)
setup_rdp_host() {
    if [ "$RDP_ENABLED" != "true" ]; then
        log_info "RDP_ENABLED is false; skipping Remote Desktop setup."
        return 0
    fi

    if [ "$OS" = "linux" ]; then
        log_info "Configuring GNOME Remote Desktop (RDP with NLA on port $RDP_PORT)..."
        ensure_gnome_dbus_env

        if [ "$SKIP_INSTALL" != "true" ] && ! command -v grdctl >/dev/null 2>&1; then
            install_pkg gnome-remote-desktop gnome-remote-desktop gnome-remote-desktop gnome-remote-desktop || true
        fi

        if ! command -v grdctl >/dev/null 2>&1 && [ "$DRY_RUN" != "true" ]; then
            log_warn "grdctl not found (GNOME Remote Desktop unavailable). Install gnome-remote-desktop or xrdp manually."
            return 0
        fi

        local cert_dir="$HOME/.local/share/gnome-remote-desktop"
        local cert_file="$cert_dir/rdp-tls.crt"
        local key_file="$cert_dir/rdp-tls.key"
        local has_tls=false

        if [ "$DRY_RUN" != "true" ] && grdctl status 2>/dev/null | grep -qi "TLS certificate:"; then
            if ! grdctl status 2>/dev/null | grep -qi "TLS certificate:.*(empty)"; then
                has_tls=true
            fi
        fi

        if [ "$has_tls" != "true" ]; then
            if [ "$DRY_RUN" = "true" ]; then
                log_dry "Ensure self-signed TLS cert/key at $cert_file and configure via grdctl rdp set-tls-cert/set-tls-key"
            else
                if [ ! -f "$cert_file" ] || [ ! -f "$key_file" ]; then
                    mkdir -p "$cert_dir"
                    chmod 700 "$cert_dir"
                    if command -v openssl >/dev/null 2>&1; then
                        openssl req -new -newkey rsa:2048 -days 3650 -nodes -x509 \
                            -subj "/CN=${HOST_ALIAS}" \
                            -keyout "$key_file" -out "$cert_file" >/dev/null 2>&1
                        chmod 600 "$key_file"
                    else
                        log_warn "openssl not found; skipping self-signed RDP TLS certificate generation."
                    fi
                fi
                if [ -f "$cert_file" ] && [ -f "$key_file" ]; then
                    grdctl rdp set-tls-cert "$cert_file" || true
                    grdctl rdp set-tls-key "$key_file" || true
                fi
            fi
        fi

        run_cmd grdctl rdp enable
        if [ "$RDP_VIEW_ONLY" = "true" ]; then
            run_cmd grdctl rdp enable-view-only
        else
            run_cmd grdctl rdp disable-view-only
        fi

        if [ "$GENERATE_RDP_PASSWORD" = "true" ]; then
            if [ "$DRY_RUN" = "true" ]; then
                log_dry "Generate random RDP password via openssl rand -base64 18 and configure grdctl for $RDP_USER"
            else
                if ! command -v openssl >/dev/null 2>&1; then
                    log_err "openssl is required for --generate-rdp-password"
                    return 1
                fi
                local gen_pw
                gen_pw="$(openssl rand -base64 18)"
                grdctl rdp set-credentials "$RDP_USER" "$gen_pw"
                log_ok "Generated and applied new GNOME Remote Desktop password for user '$RDP_USER'."
                printf 'Generated RDP password (save in your password manager / Credential Manager, then clear terminal): %s\n' "$gen_pw"
                unset gen_pw
            fi
        elif [ -n "${RDP_PASSWORD:-}" ]; then
            if [ "$DRY_RUN" = "true" ]; then
                log_dry "Configure grdctl RDP credentials for $RDP_USER (password hidden)"
            else
                grdctl rdp set-credentials "$RDP_USER" "$RDP_PASSWORD"
                log_ok "Updated GNOME Remote Desktop credentials for user '$RDP_USER'"
            fi
        elif [ "$SET_RDP_PASSWORD" = "true" ]; then
            if [ "$DRY_RUN" = "true" ]; then
                log_dry "Prompt interactively for RDP password via grdctl rdp set-credentials $RDP_USER"
            else
                # Running grdctl without a password argument prompts directly without exposing the secret in argv
                if [ -t 0 ]; then
                    grdctl rdp set-credentials "$RDP_USER"
                    log_ok "Updated GNOME Remote Desktop credentials for user '$RDP_USER'"
                else
                    local entered_pw=""
                    read -r -s -p "Enter RDP password for user '$RDP_USER': " entered_pw
                    printf '\n'
                    if [ -n "$entered_pw" ]; then
                        grdctl rdp set-credentials "$RDP_USER" "$entered_pw"
                        unset entered_pw
                        log_ok "Updated GNOME Remote Desktop credentials for user '$RDP_USER'"
                    else
                        log_warn "Empty password skipped."
                    fi
                fi
            fi
        else
            log_info "Skipping RDP password change (pass --set-rdp-password or --generate-rdp-password to set/rotate it)."
        fi

        if command -v systemctl >/dev/null 2>&1; then
            run_cmd systemctl --user enable --now gnome-remote-desktop.service
        fi

        # Restrict firewall rules strictly to tailscale0 if ufw is active (never open port 3773 on LAN)
        if command -v ufw >/dev/null 2>&1; then
            if [ "$DRY_RUN" = "true" ]; then
                log_dry "If ufw is active: sudo ufw allow in on tailscale0 to any port $SSH_PORT proto tcp && sudo ufw allow in on tailscale0 to any port $RDP_PORT proto tcp"
            elif sudo -n ufw status 2>/dev/null | grep -qi "Status: active"; then
                run_sudo ufw allow in on tailscale0 to any port "$SSH_PORT" proto tcp >/dev/null || true
                run_sudo ufw allow in on tailscale0 to any port "$RDP_PORT" proto tcp >/dev/null || true
                log_ok "Allowed SSH ($SSH_PORT) and RDP ($RDP_PORT) on tailscale0 via ufw"
            else
                log_warn "UFW is not active; run 'remote-computer harden' to enable Tailscale-only firewall rules."
            fi
        fi

        log_ok "GNOME Remote Desktop configured (NLA enforced)."
    elif [ "$OS" = "macos" ]; then
        log_info "Configuring macOS Screen Sharing..."
        if [ "$DRY_RUN" = "true" ]; then
            log_dry "sudo launchctl enable system/com.apple.screensharing && sudo launchctl bootstrap system /System/Library/LaunchDaemons/com.apple.screensharing.plist"
        else
            log_info "To enable Screen Sharing on macOS, turn on System Settings > General > Sharing > Screen Sharing."
            log_info "Clients on Tailscale can connect via vnc://${HOST_ADDRESS}:5900 or Screen Sharing.app."
        fi
    fi
}

setup_rdp_host

# 4. T3 Code background service and pairing helper
setup_t3_host() {
    if [ "$T3_ENABLED" != "true" ]; then
        log_info "T3_ENABLED is false; skipping T3 Code setup."
        return 0
    fi

    log_info "Configuring T3 Code headless background service..."
    if [ "${T3_LOCAL_ONLY:-true}" = "true" ]; then
        case " ${T3_UP_ARGS:-} " in
            *" --lan "*)
                log_warn "T3_LOCAL_ONLY=true but T3_UP_ARGS contains --lan. Consider '--connect --no-lan --yes' to avoid LAN exposure."
                ;;
        esac
    fi

    if ! command -v t3 >/dev/null 2>&1 && [ "$DRY_RUN" != "true" ]; then
        log_warn "t3 CLI not found. Install T3 Code first, then re-run 'remote-computer host'."
        return 0
    fi

    local up_args=()
    if [ -n "${T3_UP_ARGS:-}" ]; then
        # shellcheck disable=SC2206
        up_args=($T3_UP_ARGS)
    fi
    run_cmd t3 up "${up_args[@]}"
}

setup_t3_host

# 5. Cloudflare redirect sync + background timer
setup_redirect_sync() {
    if [ -z "${CLOUDFLARE_ACCOUNT_ID:-}" ] || [ -z "${CLOUDFLARE_KV_NAMESPACE_ID:-}" ]; then
        log_info "Cloudflare redirect IDs not configured; skipping redirect sync."
        return 0
    fi

    log_info "Syncing Cloudflare redirect (${REDIRECT_DOMAIN:-KV})..."
    if [ "$DRY_RUN" = "true" ]; then
        "$REPO_DIR/scripts/sync-redirect.sh" --config "$CONFIG_PATH" --optional --dry-run
    else
        "$REPO_DIR/scripts/sync-redirect.sh" --config "$CONFIG_PATH" --optional || log_warn "Initial redirect sync failed; check Cloudflare credentials."
    fi

    if [ "$INSTALL_REDIRECT_TIMER" != "true" ]; then
        return 0
    fi

    if [ "$OS" = "linux" ] && command -v systemctl >/dev/null 2>&1; then
        local unit_dir="$HOME/.config/systemd/user"
        local svc_file="$unit_dir/remote-computer-redirect-sync.service"
        local timer_file="$unit_dir/remote-computer-redirect-sync.timer"
        if [ "$DRY_RUN" = "true" ]; then
            log_dry "Write systemd user units $svc_file and $timer_file, then enable timer"
        else
            mkdir -p "$unit_dir"
            cat > "$svc_file" <<EOF
[Unit]
Description=Sync ${REDIRECT_DOMAIN:-Cloudflare redirect} target to this host's Tailscale HTTPS origin
After=network-online.target tailscaled.service

[Service]
Type=oneshot
ExecStart=${REPO_DIR}/scripts/sync-redirect.sh --config ${CONFIG_PATH} --optional
EOF
            cat > "$timer_file" <<EOF
[Unit]
Description=Periodically sync ${REDIRECT_DOMAIN:-Cloudflare redirect} target

[Timer]
OnBootSec=1min
OnUnitActiveSec=5min
Persistent=true

[Install]
WantedBy=timers.target
EOF
            systemctl --user daemon-reload
            systemctl --user enable --now remote-computer-redirect-sync.timer
            log_ok "Installed and enabled systemd user timer: remote-computer-redirect-sync.timer"
        fi
    elif [ "$OS" = "macos" ]; then
        local plist_dir="$HOME/Library/LaunchAgents"
        local plist_file="$plist_dir/com.remote-computer.redirect-sync.plist"
        if [ "$DRY_RUN" = "true" ]; then
            log_dry "Write launchd plist $plist_file and load agent"
        else
            mkdir -p "$plist_dir"
            cat > "$plist_file" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>com.remote-computer.redirect-sync</string>
  <key>ProgramArguments</key>
  <array>
    <string>${REPO_DIR}/scripts/sync-redirect.sh</string>
    <string>--config</string>
    <string>${CONFIG_PATH}</string>
    <string>--optional</string>
  </array>
  <key>StartInterval</key>
  <integer>300</integer>
  <key>RunAtLoad</key>
  <true/>
</dict>
</plist>
EOF
            launchctl unload "$plist_file" >/dev/null 2>&1 || true
            launchctl load "$plist_file"
            log_ok "Installed and loaded launchd agent: $plist_file"
        fi
    fi
}

setup_redirect_sync

log_ok "Host setup complete."
log_info "Recommended next step: run 'remote-computer harden' after authorizing your client SSH key."
if [ "$T3_ENABLED" = "true" ]; then
    log_info "To pair a client device: remote-computer pair"
fi
