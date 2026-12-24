#!/usr/bin/env bash
# Shared helper functions for remote-computer bash scripts.

# shellcheck disable=SC2034
DRY_RUN="${DRY_RUN:-false}"
CHECK_ONLY="${CHECK_ONLY:-false}"
CHECK_FAILURES=0

log_info() {
    printf '[info] %s\n' "$*"
}

log_ok() {
    printf '[ok]   %s\n' "$*"
}

log_warn() {
    printf '[warn] %s\n' "$*" >&2
}

log_err() {
    printf '[err]  %s\n' "$*" >&2
}

log_dry() {
    printf '[dry-run] %s\n' "$*"
}

check_pass() {
    printf '[PASS] %s\n' "$*"
}

check_fail() {
    printf '[FAIL] %s\n' "$*"
    CHECK_FAILURES=$((CHECK_FAILURES + 1))
}

check_warn() {
    printf '[WARN] %s\n' "$*"
}

run_cmd() {
    if [ "$DRY_RUN" = "true" ]; then
        log_dry "$*"
        return 0
    fi
    "$@"
}

run_sudo() {
    if [ "$DRY_RUN" = "true" ]; then
        log_dry "sudo $*"
        return 0
    fi
    if [ "$(id -u)" -eq 0 ]; then
        "$@"
    elif command -v sudo >/dev/null 2>&1; then
        sudo "$@"
    else
        log_err "Need root privileges (sudo not found) to run: $*"
        return 1
    fi
}

detect_os() {
    case "$(uname -s)" in
        Linux*)  printf 'linux' ;;
        Darwin*) printf 'macos' ;;
        *)       printf 'unknown' ;;
    esac
}

detect_pkg_manager() {
    local os
    os="$(detect_os)"
    if [ "$os" = "macos" ]; then
        if command -v brew >/dev/null 2>&1; then
            printf 'brew'
        else
            printf 'none'
        fi
        return 0
    fi

    if command -v apt-get >/dev/null 2>&1; then
        printf 'apt'
    elif command -v dnf >/dev/null 2>&1; then
        printf 'dnf'
    elif command -v pacman >/dev/null 2>&1; then
        printf 'pacman'
    elif command -v zypper >/dev/null 2>&1; then
        printf 'zypper'
    else
        printf 'none'
    fi
}

# Resolve symlinks portably on both Linux and macOS.
resolve_script_path() {
    local src="$1"
    local dir target
    while [ -L "$src" ]; do
        dir="$(cd -P "$(dirname "$src")" && pwd)"
        target="$(readlink "$src")"
        case "$target" in
            /*) src="$target" ;;
            *)  src="$dir/$target" ;;
        esac
    done
    dir="$(cd -P "$(dirname "$src")" && pwd)"
    printf '%s/%s' "$dir" "$(basename "$src")"
}

trim_whitespace() {
    local s="$1"
    s="${s#"${s%%[![:space:]]*}"}"
    s="${s%"${s##*[![:space:]]}"}"
    printf '%s' "$s"
}

expand_tilde() {
    local p="$1"
    # shellcheck disable=SC2088
    case "$p" in
        "~")   printf '%s' "$HOME" ;;
        "~/"*) printf '%s/%s' "$HOME" "${p#\~/}" ;;
        *)     printf '%s' "$p" ;;
    esac
}

get_file_mode() {
    local target="$1"
    if [ ! -e "$target" ]; then
        printf ''
        return 1
    fi
    if stat -L -c '%a' "$target" >/dev/null 2>&1; then
        stat -L -c '%a' "$target"
    elif stat -L -f '%Lp' "$target" >/dev/null 2>&1; then
        stat -L -f '%Lp' "$target"
    else
        printf ''
        return 1
    fi
}

ensure_strict_file_perms() {
    local target="$1"
    local mode="${2:-600}"
    if [ ! -e "$target" ]; then
        return 0
    fi
    if [ "$DRY_RUN" = "true" ]; then
        log_dry "chmod $mode $target"
        return 0
    fi
    chmod "$mode" "$target"
}

# Verify a sensitive file or directory has no group/other permissions.
check_strict_perms() {
    local target="$1"
    local expected_mode="$2"
    local label="${3:-$target}"
    if [ ! -e "$target" ]; then
        return 0
    fi
    local actual_mode
    actual_mode="$(get_file_mode "$target" || true)"
    if [ -z "$actual_mode" ]; then
        check_warn "Could not inspect permissions on $label"
        return 0
    fi
    if [ "$actual_mode" = "$expected_mode" ]; then
        check_pass "Permissions on $label are $actual_mode"
        return 0
    fi
    # Check whether group or world bits are non-zero (last two octal digits)
    local last_two="${actual_mode: -2}"
    if [ "$last_two" = "00" ]; then
        check_pass "Permissions on $label are owner-only ($actual_mode)"
    else
        check_fail "Permissions on $label are too broad ($actual_mode; expected $expected_mode). Run: chmod $expected_mode $target"
    fi
}

has_authorized_ssh_keys() {
    local auth_file="${1:-$HOME/.ssh/authorized_keys}"
    if [ ! -f "$auth_file" ]; then
        return 1
    fi
    awk '
        /^[[:space:]]*$/ { next }
        /^[[:space:]]*#/ { next }
        { found = 1; exit }
        END { exit(found ? 0 : 1) }
    ' "$auth_file"
}

get_tailscale_ipv4() {
    if command -v tailscale >/dev/null 2>&1; then
        tailscale ip -4 2>/dev/null | head -n 1 || true
    fi
}

get_tailscale_ipv6() {
    if command -v tailscale >/dev/null 2>&1; then
        tailscale ip -6 2>/dev/null | head -n 1 || true
    fi
}

# Safe line-by-line KEY=VALUE parser (never executes arbitrary shell from config).
load_config() {
    local config_path="$1"

    # Defaults
    HOST_ALIAS="main-pc"
    HOST_DISPLAY_NAME="MainPC"
    HOST_ADDRESS=""
    HOST_TAILSCALE_DNS=""

    SSH_USER="${USER:-$(id -un)}"
    SSH_PORT="22"
    # shellcheck disable=SC2088
    SSH_KEY_PATH="~/.ssh/id_ed25519"
    SSH_FORWARD_ALIAS=""
    SSH_LOCAL_FORWARDS="4001 8080 8025"
    SSH_SERVER_ALIVE_INTERVAL="60"
    SSH_SERVER_ALIVE_COUNT_MAX="3"

    RDP_ENABLED="true"
    RDP_PORT="3389"
    RDP_USER=""
    RDP_SCREEN_MODE="2"
    RDP_MULTIMON="1"
    RDP_DYNAMIC_RESOLUTION="1"
    RDP_WIDTH="1600"
    RDP_HEIGHT="900"
    RDP_VIEW_ONLY="false"
    RDP_ENABLE_NLA="1"
    RDP_AUTH_LEVEL="0"
    RDP_AUDIO_MODE="0"
    RDP_AUDIO_CAPTURE="1"
    RDP_REDIRECT_CLIPBOARD="1"

    T3_ENABLED="true"
    T3_LOCAL_ONLY="true"
    T3_UP_ARGS="--connect --no-lan --yes"
    T3_TAILSCALE_SERVE_PORT="443"

    REDIRECT_DOMAIN=""
    CLOUDFLARE_ACCOUNT_ID=""
    CLOUDFLARE_KV_NAMESPACE_ID=""
    CLOUDFLARE_KV_KEY="target_origin"

    if [ ! -f "$config_path" ]; then
        log_err "Config file not found: $config_path"
        log_err "Run 'remote-computer init' or copy config.example.env to config.env first."
        return 1
    fi

    local line key val
    while IFS= read -r line || [ -n "$line" ]; do
        line="${line%$'\r'}"
        line="$(trim_whitespace "$line")"
        [ -z "$line" ] && continue
        case "$line" in
            \#*) continue ;;
        esac
        case "$line" in
            *=*)
                key="$(trim_whitespace "${line%%=*}")"
                val="$(trim_whitespace "${line#*=}")"
                # Strip optional matching surrounding quotes
                if [ "${#val}" -ge 2 ]; then
                    if [ "${val#\"}" != "$val" ] && [ "${val%\"}" != "$val" ]; then
                        val="${val#\"}"
                        val="${val%\"}"
                    elif [ "${val#\'}" != "$val" ] && [ "${val%\'}" != "$val" ]; then
                        val="${val#\'}"
                        val="${val%\'}"
                    fi
                fi
                case "$key" in
                    HOST_ALIAS|HOST_DISPLAY_NAME|HOST_ADDRESS|HOST_TAILSCALE_DNS|\
                    SSH_USER|SSH_PORT|SSH_KEY_PATH|SSH_FORWARD_ALIAS|SSH_LOCAL_FORWARDS|\
                    SSH_SERVER_ALIVE_INTERVAL|SSH_SERVER_ALIVE_COUNT_MAX|\
                    RDP_ENABLED|RDP_PORT|RDP_USER|RDP_SCREEN_MODE|RDP_MULTIMON|\
                    RDP_DYNAMIC_RESOLUTION|RDP_WIDTH|RDP_HEIGHT|RDP_VIEW_ONLY|\
                    RDP_ENABLE_NLA|RDP_AUTH_LEVEL|RDP_AUDIO_MODE|RDP_AUDIO_CAPTURE|\
                    RDP_REDIRECT_CLIPBOARD|\
                    T3_ENABLED|T3_LOCAL_ONLY|T3_UP_ARGS|T3_TAILSCALE_SERVE_PORT|\
                    REDIRECT_DOMAIN|CLOUDFLARE_ACCOUNT_ID|CLOUDFLARE_KV_NAMESPACE_ID|CLOUDFLARE_KV_KEY)
                        printf -v "$key" '%s' "$val"
                        ;;
                esac
                ;;
        esac
    done < "$config_path"

    if [ -z "$RDP_USER" ]; then
        RDP_USER="$SSH_USER"
    fi
    if [ -z "$HOST_DISPLAY_NAME" ]; then
        HOST_DISPLAY_NAME="$HOST_ALIAS"
    fi
    if [ -z "$HOST_ADDRESS" ] && [ -n "$HOST_TAILSCALE_DNS" ]; then
        HOST_ADDRESS="$HOST_TAILSCALE_DNS"
    fi
    if [ "${RDP_ENABLE_NLA:-1}" != "1" ]; then
        log_warn "RDP_ENABLE_NLA is set to '$RDP_ENABLE_NLA'; enforcing NLA (1) for security."
        RDP_ENABLE_NLA="1"
    fi
    return 0
}

get_t3_web_url() {
    if [ -n "${REDIRECT_DOMAIN:-}" ]; then
        printf 'https://%s' "${REDIRECT_DOMAIN#https://}"
    elif [ -n "${HOST_TAILSCALE_DNS:-}" ]; then
        printf 'https://%s' "${HOST_TAILSCALE_DNS#https://}"
    elif [ -n "${HOST_ADDRESS:-}" ]; then
        printf 'https://%s' "$HOST_ADDRESS"
    else
        printf ''
    fi
}

install_pkg() {
    local pkg_apt="$1"
    local pkg_dnf="${2:-$1}"
    local pkg_pacman="${3:-$1}"
    local pkg_brew="${4:-$1}"
    local pm
    pm="$(detect_pkg_manager)"

    case "$pm" in
        apt)
            run_sudo apt-get update -qq
            run_sudo apt-get install -y "$pkg_apt"
            ;;
        dnf)
            run_sudo dnf install -y "$pkg_dnf"
            ;;
        pacman)
            run_sudo pacman -Sy --noconfirm --needed "$pkg_pacman"
            ;;
        zypper)
            run_sudo zypper --non-interactive install "$pkg_dnf"
            ;;
        brew)
            run_cmd brew install "$pkg_brew"
            ;;
        *)
            log_warn "No supported package manager found; please install '$pkg_apt' manually."
            return 1
            ;;
    esac
}

ensure_tailscale_installed() {
    if command -v tailscale >/dev/null 2>&1; then
        log_ok "Tailscale is already installed ($(command -v tailscale))"
        return 0
    fi

    local os
    os="$(detect_os)"
    log_info "Installing Tailscale..."
    if [ "$os" = "macos" ]; then
        if command -v brew >/dev/null 2>&1; then
            run_cmd brew install --cask tailscale
        else
            log_warn "Homebrew not found. Install Tailscale from https://tailscale.com/download/mac"
            return 1
        fi
    elif [ "$os" = "linux" ]; then
        if [ "$DRY_RUN" = "true" ]; then
            log_dry "curl -fsSL https://tailscale.com/install.sh | sh"
            log_dry "sudo systemctl enable --now tailscaled"
        else
            curl -fsSL https://tailscale.com/install.sh | sh
            if command -v systemctl >/dev/null 2>&1; then
                run_sudo systemctl enable --now tailscaled || true
            fi
        fi
    else
        log_warn "Unsupported OS for automatic Tailscale install."
        return 1
    fi
}

# Format one forward spec ("4001" or "4001:localhost:4001" or "4001:127.0.0.1:4001")
# into SSH LocalForward arguments ("4001 localhost:4001").
format_local_forward() {
    local spec="$1"
    local local_port rest
    case "$spec" in
        *:*:*)
            local_port="${spec%%:*}"
            rest="${spec#*:}"
            printf '%s %s' "$local_port" "$rest"
            ;;
        *:*)
            local_port="${spec%%:*}"
            rest="${spec#*:}"
            printf '%s localhost:%s' "$local_port" "$rest"
            ;;
        *)
            printf '%s localhost:%s' "$spec" "$spec"
            ;;
    esac
}

# Render /etc/ssh/sshd_config.d/99-remote-computer-hardening.conf contents.
render_sshd_hardening_conf() {
    local ts_ipv4="${1:-}"
    local ts_ipv6="${2:-}"
    local disable_passwords="${3:-false}"

    printf '# Managed by remote-computer (security hardening)\n'
    if [ -n "$ts_ipv4" ]; then
        printf 'ListenAddress %s\n' "$ts_ipv4"
    fi
    if [ -n "$ts_ipv6" ]; then
        printf 'ListenAddress %s\n' "$ts_ipv6"
    fi
    printf 'PermitRootLogin no\n'
    printf 'PubkeyAuthentication yes\n'
    if [ "$disable_passwords" = "true" ]; then
        printf 'PasswordAuthentication no\n'
        printf 'KbdInteractiveAuthentication no\n'
        printf 'AuthenticationMethods publickey\n'
    fi
    printf 'MaxAuthTries 3\n'
    printf 'X11Forwarding no\n'
    printf 'AllowAgentForwarding no\n'
    printf 'AllowTcpForwarding local\n'
}

# Render the hardened, managed SSH client config block to stdout.
render_ssh_config_block() {
    local start_marker="# >>> remote-computer managed block >>>"
    local end_marker="# <<< remote-computer managed block <<<"
    local forward_spec formatted

    printf '%s\n' "$start_marker"
    printf 'Host %s\n' "$HOST_ALIAS"
    printf '    HostName %s\n' "$HOST_ADDRESS"
    printf '    User %s\n' "$SSH_USER"
    if [ -n "${SSH_PORT:-}" ] && [ "$SSH_PORT" != "22" ]; then
        printf '    Port %s\n' "$SSH_PORT"
    fi
    printf '    IdentityFile %s\n' "$SSH_KEY_PATH"
    printf '    IdentitiesOnly yes\n'
    printf '    ForwardAgent no\n'
    printf '    StrictHostKeyChecking accept-new\n'
    printf '    HashKnownHosts yes\n'
    printf '    Ciphers chacha20-poly1305@openssh.com,aes256-gcm@openssh.com,aes128-gcm@openssh.com\n'
    printf '    MACs hmac-sha2-512-etm@openssh.com,hmac-sha2-256-etm@openssh.com\n'
    printf '    KexAlgorithms curve25519-sha256,curve25519-sha256@libssh.org,diffie-hellman-group16-sha512,diffie-hellman-group18-sha512\n'
    printf '    ServerAliveInterval %s\n' "$SSH_SERVER_ALIVE_INTERVAL"
    printf '    ServerAliveCountMax %s\n' "$SSH_SERVER_ALIVE_COUNT_MAX"

    if [ -n "${SSH_FORWARD_ALIAS:-}" ]; then
        printf '\n'
        printf 'Host %s\n' "$SSH_FORWARD_ALIAS"
        printf '    HostName %s\n' "$HOST_ADDRESS"
        printf '    User %s\n' "$SSH_USER"
        if [ -n "${SSH_PORT:-}" ] && [ "$SSH_PORT" != "22" ]; then
            printf '    Port %s\n' "$SSH_PORT"
        fi
        printf '    IdentityFile %s\n' "$SSH_KEY_PATH"
        printf '    IdentitiesOnly yes\n'
        printf '    ForwardAgent no\n'
        printf '    StrictHostKeyChecking accept-new\n'
        printf '    HashKnownHosts yes\n'
        printf '    Ciphers chacha20-poly1305@openssh.com,aes256-gcm@openssh.com,aes128-gcm@openssh.com\n'
        printf '    MACs hmac-sha2-512-etm@openssh.com,hmac-sha2-256-etm@openssh.com\n'
        printf '    KexAlgorithms curve25519-sha256,curve25519-sha256@libssh.org,diffie-hellman-group16-sha512,diffie-hellman-group18-sha512\n'
        for forward_spec in $SSH_LOCAL_FORWARDS; do
            formatted="$(format_local_forward "$forward_spec")"
            printf '    LocalForward %s\n' "$formatted"
        done
        printf '    ServerAliveInterval %s\n' "$SSH_SERVER_ALIVE_INTERVAL"
        printf '    ServerAliveCountMax %s\n' "$SSH_SERVER_ALIVE_COUNT_MAX"
    fi
    printf '%s\n' "$end_marker"
}

# Idempotently upsert the managed block into an SSH config file.
upsert_ssh_config() {
    local ssh_config_file="$1"
    local start_marker="# >>> remote-computer managed block >>>"
    local end_marker="# <<< remote-computer managed block <<<"
    local ssh_dir
    ssh_dir="$(dirname "$ssh_config_file")"

    if [ "$DRY_RUN" = "true" ]; then
        log_dry "Would update managed SSH config block in $ssh_config_file (Host $HOST_ALIAS${SSH_FORWARD_ALIAS:+, Host $SSH_FORWARD_ALIAS})"
        return 0
    fi

    mkdir -p "$ssh_dir"
    chmod 700 "$ssh_dir"

    local tmp_file
    tmp_file="$(mktemp)"

    if [ -f "$ssh_config_file" ]; then
        awk -v start="$start_marker" -v end="$end_marker" '
            $0 == start { skip = 1; next }
            $0 == end   { skip = 0; next }
            !skip       { print }
        ' "$ssh_config_file" > "$tmp_file"
    fi

    # Ensure trailing blank line separator if existing file has non-empty content
    if [ -s "$tmp_file" ]; then
        local trimmed_tmp
        trimmed_tmp="$(mktemp)"
        awk '
            { lines[NR] = $0 }
            END {
                last = NR
                while (last > 0 && lines[last] ~ /^[[:space:]]*$/) last--
                for (i = 1; i <= last; i++) print lines[i]
            }
        ' "$tmp_file" > "$trimmed_tmp"
        mv "$trimmed_tmp" "$tmp_file"
        if [ -s "$tmp_file" ]; then
            printf '\n' >> "$tmp_file"
        fi
    fi

    render_ssh_config_block >> "$tmp_file"
    mv "$tmp_file" "$ssh_config_file"
    chmod 600 "$ssh_config_file"
    log_ok "Updated SSH config: $ssh_config_file"
}

# Render a hardened .rdp profile (NLA enforced, unnecessary redirections disabled).
render_rdp_profile() {
    printf 'full address:s:%s:%s\n' "$HOST_ADDRESS" "$RDP_PORT"
    printf 'username:s:%s\n' "$RDP_USER"
    printf 'screen mode id:i:%s\n' "$RDP_SCREEN_MODE"
    printf 'use multimon:i:%s\n' "$RDP_MULTIMON"
    printf 'dynamic resolution:i:%s\n' "$RDP_DYNAMIC_RESOLUTION"
    printf 'desktopwidth:i:%s\n' "$RDP_WIDTH"
    printf 'desktopheight:i:%s\n' "$RDP_HEIGHT"
    printf 'session bpp:i:32\n'
    printf 'audiomode:i:%s\n' "$RDP_AUDIO_MODE"
    printf 'audiocapturemode:i:%s\n' "$RDP_AUDIO_CAPTURE"
    printf 'redirectclipboard:i:%s\n' "$RDP_REDIRECT_CLIPBOARD"
    printf 'redirectdrives:i:0\n'
    printf 'drivestoredirect:s:\n'
    printf 'redirectprinters:i:0\n'
    printf 'redirectcomports:i:0\n'
    printf 'redirectsmartcards:i:0\n'
    printf 'redirectposdevices:i:0\n'
    printf 'redirectwebauthn:i:0\n'
    printf 'authentication level:i:%s\n' "$RDP_AUTH_LEVEL"
    printf 'enablecredsspsupport:i:1\n'
}

write_rdp_profile() {
    local target_file="$1"
    local parent_dir
    parent_dir="$(dirname "$target_file")"

    if [ "$DRY_RUN" = "true" ]; then
        log_dry "Would write RDP profile to $target_file"
        return 0
    fi

    mkdir -p "$parent_dir"
    render_rdp_profile > "$target_file"
    chmod 600 "$target_file"
    log_ok "Wrote RDP profile: $target_file"
}

# Render a hardened Remmina .remmina profile for Linux desktop users.
render_remmina_profile() {
    local viewmode="1"
    if [ "${RDP_SCREEN_MODE:-2}" = "2" ]; then
        viewmode="4"
    fi

    cat <<EOF
[remmina]
name=${HOST_DISPLAY_NAME} (${HOST_ALIAS})
protocol=RDP
server=${HOST_ADDRESS}:${RDP_PORT}
username=${RDP_USER}
colordepth=32
security=nla
ignore-tls-errors=1
dynamic_resolution_update=${RDP_DYNAMIC_RESOLUTION}
multimon=${RDP_MULTIMON}
viewmode=${viewmode}
window_width=${RDP_WIDTH}
window_height=${RDP_HEIGHT}
disableclipboard=$([ "${RDP_REDIRECT_CLIPBOARD:-1}" = "1" ] && printf '0' || printf '1')
sound=$([ "${RDP_AUDIO_MODE:-0}" = "0" ] && printf 'local' || printf 'off')
shareprinter=0
sharesmartcard=0
sharefolder=
EOF
}

write_remmina_profile() {
    local target_file="$1"
    local parent_dir
    parent_dir="$(dirname "$target_file")"

    if [ "$DRY_RUN" = "true" ]; then
        log_dry "Would write Remmina profile to $target_file"
        return 0
    fi

    mkdir -p "$parent_dir"
    render_remmina_profile > "$target_file"
    chmod 600 "$target_file"
    log_ok "Wrote Remmina profile: $target_file"
}
