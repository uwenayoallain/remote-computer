# remote-computer

A cross-platform, security-hardened, config-driven toolkit under one unified `remote-computer` command to connect any number of client devices (Linux, macOS, Windows) to your main computer (host) over Tailscale for:

1. **T3 Code remote access**: headless background service bound to localhost (`t3 up --connect --no-lan --yes`), Tailscale Serve HTTPS, optional hardened Cloudflare redirect sync (`computer.example.com`), and one-command pairing (`remote-computer pair`).
2. **Hardened SSH access**: Ed25519 key generation, idempotent `~/.ssh/config` generation with strict client defaults (`IdentitiesOnly yes`, `ForwardAgent no`, `StrictHostKeyChecking accept-new`, `HashKnownHosts yes`, modern ciphers/MACs/Kex), configurable local port forwards, and host-side `sshd` hardening.
3. **Hardened Remote Desktop (RDP) access**:
   - Linux host: GNOME Remote Desktop (`gnome-remote-desktop` / `grdctl`) with NLA enforced and firewall restricted to `tailscale0`.
   - Windows host: built-in Windows Remote Desktop with NLA enforced and Windows Firewall rules scoped strictly to Tailscale CGNAT (`100.64.0.0/10`).
   - macOS host: Remote Login (SSH) and Screen Sharing guidance.
   - Clients (Windows, Linux, macOS): hardened `.rdp` profiles (`enablecredsspsupport:i:1`, unnecessary drive/printer/COM/smartcard/POS/WebAuthn redirections disabled, fullscreen multi-monitor, dynamic resolution), Windows Credential Manager storage via `cmdkey`, and desktop/web shortcuts.

## One-line install

### Linux & macOS

```bash
curl -fsSL https://raw.githubusercontent.com/uwenayoallain/remote-computer/main/install.sh | bash
```

Installer options (when running locally or passing args via `bash -s --`):

```bash
curl -fsSL https://raw.githubusercontent.com/uwenayoallain/remote-computer/main/install.sh | bash -s -- --dir ~/.remote-computer --ref main
```

Supported flags: `--dir <path>`, `--bin-dir <path>`, `--ref <branch|tag|commit>`, `--dry-run`, `--uninstall`.

### Windows (PowerShell)

```powershell
irm https://raw.githubusercontent.com/uwenayoallain/remote-computer/main/install.ps1 | iex
```

Installer options (when running locally):

```powershell
.\install.ps1 -InstallDir "$env:USERPROFILE\.remote-computer" -Ref main
.\install.ps1 -DryRun
.\install.ps1 -Uninstall
```

The Windows installer clones (or downloads a zip archive if `git` is not installed) into `%USERPROFILE%\.remote-computer` and adds `%USERPROFILE%\.remote-computer\bin` to your User `PATH`, making `remote-computer` available in both PowerShell and Command Prompt.

## Quick start

### 1. Initialize configuration

Run the interactive wizard on both your host and client machines (writes `config.env` with `chmod 600` on Linux/macOS or owner-only `icacls` ACL on Windows):

```bash
remote-computer init
```

Or copy `config.example.env` to `config.env`, edit it, and restrict its permissions (`chmod 600 config.env`). Never commit `config.env` or store passwords/API tokens inside it.

### 2. Set up and harden the main computer (Host)

Preview first:

```bash
remote-computer host --dry-run
```

Apply setup (on Linux, optionally set or generate a strong GNOME Remote Desktop password):

```bash
remote-computer host --set-rdp-password
# or generate a random password via openssl:
remote-computer host --generate-rdp-password
```

On Windows, run from an **Administrator PowerShell**:

```powershell
remote-computer host --dry-run
remote-computer host
```

After authorizing at least one client SSH public key, run host security hardening:

```bash
remote-computer harden --dry-run
remote-computer harden
```

Verify readiness and security posture:

```bash
remote-computer check --host
```

Pair a device with T3 Code over Tailscale Serve HTTPS (also syncs Cloudflare KV if configured):

```bash
remote-computer pair
```

### 3. Set up a client computer

Preview first:

```bash
remote-computer client --dry-run
```

Apply setup and install your SSH public key onto the host:

```bash
# Linux / macOS
remote-computer client --copy-key

# Windows PowerShell (also stores RDP credentials in Windows Credential Manager)
remote-computer client -CopyKey -StoreRdpCredentials
```

Verify readiness and security posture:

```bash
remote-computer check --client
```

Connect anytime using the unified CLI:

```bash
remote-computer ssh            # SSH to HOST_ALIAS
remote-computer ssh forward    # SSH to SSH_FORWARD_ALIAS with local port forwards
remote-computer rdp            # Launch Remote Desktop
remote-computer web            # Open T3 Code HTTPS URL in default browser
```

## Command reference

| Command | Description |
| --- | --- |
| `remote-computer init` | Interactive wizard to create or update `config.env` with strict owner-only permissions |
| `remote-computer host [flags]` | Configure this machine as the main remote computer (`setup-host.sh` / `setup-host.ps1`) |
| `remote-computer client [flags]` | Configure this machine as a client (`setup-client.sh` / `setup-client.ps1`) |
| `remote-computer harden [flags]` | Apply host security hardening (SSH key-only + Tailscale bind, firewall, strict perms, T3 local-only check) |
| `remote-computer check [--host\|--client]` | Run connectivity and security posture checks (auto-detects host vs client when omitted) |
| `remote-computer pair [flags]` | Sync Cloudflare redirect (if configured) and mint a short-lived `t3 pair --tailscale` link |
| `remote-computer sync [flags]` | Sync this host's active `https://*.ts.net` origin to Cloudflare KV |
| `remote-computer rdp [flags]` | Launch Remote Desktop (`xfreerdp`/`remmina`/Windows App on Unix, `mstsc` on Windows) |
| `remote-computer ssh [forward]` | Connect via SSH (`HOST_ALIAS`, or `SSH_FORWARD_ALIAS` when `forward` is passed) |
| `remote-computer web` | Open `https://<REDIRECT_DOMAIN>` (or `https://<HOST_TAILSCALE_DNS>`) in the default browser |
| `remote-computer update` | Safely fast-forward the local checkout (`git pull --ff-only`) |
| `remote-computer help` | Display usage help |

## Repository layout

- `bin/remote-computer`: Linux/macOS unified CLI entrypoint.
- `bin/remote-computer.ps1` + `bin/remote-computer.cmd`: Windows PowerShell & CMD unified CLI entrypoint.
- `install.sh` / `install.ps1`: one-line hosted installers for Linux/macOS and Windows.
- `config.example.env`: documented template (100% generic, safe for public hosting). Copy to `config.env` (gitignored).
- `setup-host.sh` / `setup-host.ps1`: host setup, `--check`, and `--harden` implementation.
- `setup-client.sh` / `setup-client.ps1`: client setup and `--check` implementation.
- `lib/common.sh` / `lib/common.ps1`: shared config parser, hardened SSH/RDP renderers, strict permission helpers, and Cloudflare KV sync.
- `scripts/sync-redirect.sh`, `scripts/pair-t3.sh`, `scripts/rdp-connect.sh`: Unix helper scripts.
- `cloudflare/redirect-worker/`: hardened Cloudflare Worker template redirecting `https://<REDIRECT_DOMAIN>` to the active `https://*.ts.net` origin in KV.
- `tests/run.sh`: isolated test suite validating syntax, CLI routing, security invariants, Cloudflare Worker behavior, and zero personal info leaks.

## Security architecture

1. **SSH host hardening (`remote-computer harden`)**:
   - Linux: writes `/etc/ssh/sshd_config.d/99-remote-computer-hardening.conf` binding `ListenAddress` to your Tailscale IPv4 (and IPv6 if available), disabling root login, X11 forwarding, and agent forwarding, limiting `MaxAuthTries 3`, and restricting forwarding to `AllowTcpForwarding local`. Validates with `sshd -t` before reloading and automatically rolls back on failure. Disables `PasswordAuthentication` and `KbdInteractiveAuthentication` (setting `AuthenticationMethods publickey`) only when `~/.ssh/authorized_keys` already contains a key (or `--force-key-only` is passed) to prevent lockouts.
   - Windows: updates `C:\ProgramData\ssh\sshd_config` (validated via `sshd.exe -t` with rollback) and scopes OpenSSH (`22`) and RDP (`3389`) Windows Firewall rules strictly to Tailscale CGNAT (`100.64.0.0/10`), disabling broad `RemoteAddress Any` rules.
2. **Firewall hardening**:
   - Linux (`ufw`): sets default deny incoming, allows SSH and RDP only on `tailscale0`, and never opens port `3773` on LAN when using Tailscale Serve (`T3_LOCAL_ONLY="true"`). `remote-computer check` warns clearly if `ufw` is disabled or if RDP is exposed outside Tailscale.
3. **SSH client hardening**:
   - Generated `~/.ssh/config` blocks enforce `IdentitiesOnly yes`, `ForwardAgent no`, `StrictHostKeyChecking accept-new`, `HashKnownHosts yes`, and modern AEAD/ETM ciphers, MACs, and Curve25519/DH-SHA512 key exchange algorithms.
   - `config.env`, SSH private keys, `~/.ssh/config`, and `~/.ssh/authorized_keys` are locked to owner-only permissions (`chmod 600` on Linux/macOS, owner-only `icacls` ACL on Windows).
4. **RDP hardening**:
   - Always enforces Network Level Authentication (`enablecredsspsupport:i:1`).
   - Explicitly disables unnecessary device redirections (`redirectdrives:i:0`, `drivestoredirect:s:`, `redirectprinters:i:0`, `redirectcomports:i:0`, `redirectsmartcards:i:0`, `redirectposdevices:i:0`, `redirectwebauthn:i:0`).
   - Supports `--generate-rdp-password` (`openssl rand -base64 18`) and interactive `grdctl` prompts without logging secrets. Windows clients store credentials in Windows Credential Manager (`cmdkey`), never in `.rdp` files.
5. **T3 Code exposure hardening**:
   - Defaults to `T3_LOCAL_ONLY="true"` and `T3_UP_ARGS="--connect --no-lan --yes"` so port `3773` stays on loopback while Tailscale Serve provides authenticated HTTPS inside your Tailnet.
   - Pairing links are always minted short-lived via `remote-computer pair` (`t3 pair --tailscale`) and never stored in public redirects.
6. **Hardened Cloudflare Worker & least-privilege tokens**:
   - `cloudflare/redirect-worker/src/index.js` permits only `GET`/`HEAD`, serves `/robots.txt` (`Disallow: /`), strictly validates that the KV target is an `https://*.ts.net` origin, normalizes paths and asserts destination origin equality to block open-redirect tricks, and attaches `Strict-Transport-Security`, `X-Content-Type-Options: nosniff`, `X-Frame-Options: DENY`, `Referrer-Policy: no-referrer`, `X-Robots-Tag: noindex, nofollow, noarchive`, and `Cache-Control: no-store` to every response.
   - `scripts/sync-redirect.sh` reads a narrow KV-only API token from `~/.config/remote-computer/cloudflare.token` (`chmod 600`) or `CLOUDFLARE_API_TOKEN` before falling back to Wrangler OAuth, and passes the `Authorization` header to `curl` over stdin (`curl -K -`) so tokens never appear in process arguments.
7. **Zero personal info in tracked files**:
   - `config.env`, `*.token`, `*.rdp`, `*.remmina`, `*.url`, `*.webloc`, `*.desktop`, and `cloudflare/redirect-worker/wrangler.jsonc` are gitignored. The test suite verifies zero personal IPs, hostnames, domains, secrets, or Cloudflare IDs exist in tracked files.

## Switching to a new main computer

1. Run `remote-computer init` (or edit `config.env`) to update `HOST_ALIAS`, `HOST_DISPLAY_NAME`, `HOST_ADDRESS`, `HOST_TAILSCALE_DNS`, `SSH_USER`, and `RDP_USER`.
2. Run `remote-computer host` and `remote-computer harden` on the new main computer. If Cloudflare redirect sync is configured, `https://<REDIRECT_DOMAIN>` updates automatically to the new host's Tailscale HTTPS origin.
3. Re-run `remote-computer client` on each client computer to update `~/.ssh/config` and `.rdp` profiles cleanly in place.

## Troubleshooting

### Windows RDP fails with error `0xb09` against Ubuntu / GNOME 46+ / GNOME 50

Modern `gnome-remote-desktop` servers require Network Level Authentication (NLA) and log `server supports only NLA Security` if CredSSP is disabled. Generated `.rdp` profiles always enforce:

```text
enablecredsspsupport:i:1
authentication level:i:0
```

`authentication level:i:0` allows GNOME's self-signed TLS certificate while keeping traffic inside your encrypted Tailscale tailnet.

### Rotating the RDP password

Linux host:

```bash
remote-computer host --skip-install --no-redirect-timer --generate-rdp-password
# or prompt interactively:
remote-computer host --skip-install --no-redirect-timer --set-rdp-password
```

Windows client (update Windows Credential Manager):

```powershell
remote-computer client -SkipInstall -StoreRdpCredentials
```

### Checking GNOME Remote Desktop status over SSH

When running `grdctl` over SSH on Linux, export the user D-Bus session first:

```bash
export XDG_RUNTIME_DIR="/run/user/$(id -u)"
export DBUS_SESSION_BUS_ADDRESS="unix:path=$XDG_RUNTIME_DIR/bus"
grdctl status
```

## Running tests

```bash
./tests/run.sh
```
