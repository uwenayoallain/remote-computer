#!/usr/bin/env bash
set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PASS_COUNT=0
FAIL_COUNT=0

pass() {
    printf '[PASS] %s\n' "$*"
    PASS_COUNT=$((PASS_COUNT + 1))
}

fail() {
    printf '[FAIL] %s\n' "$*" >&2
    FAIL_COUNT=$((FAIL_COUNT + 1))
}

assert_eq() {
    local actual="$1"
    local expected="$2"
    local msg="$3"
    if [ "$actual" = "$expected" ]; then
        pass "$msg"
    else
        fail "$msg (expected='$expected', actual='$actual')"
    fi
}

assert_contains() {
    local file="$1"
    local pattern="$2"
    local msg="$3"
    if grep -Fq -- "$pattern" "$file"; then
        pass "$msg"
    else
        fail "$msg (missing '$pattern' in $file)"
    fi
}

assert_not_contains() {
    local file="$1"
    local pattern="$2"
    local msg="$3"
    if grep -Fq -- "$pattern" "$file"; then
        fail "$msg (unexpected '$pattern' in $file)"
    else
        pass "$msg"
    fi
}

TMP_ROOT="$(mktemp -d)"
cleanup() {
    rm -rf "$TMP_ROOT"
}
trap cleanup EXIT

# ---------------------------------------------------------------------------
# 1. Bash syntax checks (bash -n) and shellcheck
# ---------------------------------------------------------------------------
SH_FILES=(
    "$REPO_DIR/bin/remote-computer"
    "$REPO_DIR/install.sh"
    "$REPO_DIR/lib/common.sh"
    "$REPO_DIR/setup-host.sh"
    "$REPO_DIR/setup-client.sh"
    "$REPO_DIR/scripts/sync-redirect.sh"
    "$REPO_DIR/scripts/pair-t3.sh"
    "$REPO_DIR/scripts/rdp-connect.sh"
    "$REPO_DIR/tests/run.sh"
)

for f in "${SH_FILES[@]}"; do
    if bash -n "$f"; then
        pass "bash -n: ${f#"$REPO_DIR"/}"
    else
        fail "bash -n: ${f#"$REPO_DIR"/}"
    fi
done

if command -v shellcheck >/dev/null 2>&1; then
    if (cd "$REPO_DIR" && shellcheck -x -P SCRIPTDIR "${SH_FILES[@]}"); then
        pass "shellcheck clean on all bash scripts"
    else
        fail "shellcheck reported issues"
    fi
fi

# ---------------------------------------------------------------------------
# 2. PowerShell syntax / static checks & security invariants
# ---------------------------------------------------------------------------
PS_FILES=(
    "$REPO_DIR/bin/remote-computer.ps1"
    "$REPO_DIR/install.ps1"
    "$REPO_DIR/lib/common.ps1"
    "$REPO_DIR/setup-host.ps1"
    "$REPO_DIR/setup-client.ps1"
)

if command -v pwsh >/dev/null 2>&1; then
    for f in "${PS_FILES[@]}"; do
        if pwsh -NoProfile -Command "\$e=\$null; [void][System.Management.Automation.Language.Parser]::ParseFile('$f', [ref]\$null, [ref]\$e); if (\$e.Count -gt 0) { \$e | ForEach-Object { Write-Error \$_.Message }; exit 1 }"; then
            pass "pwsh AST parse: ${f#"$REPO_DIR"/}"
        else
            fail "pwsh AST parse: ${f#"$REPO_DIR"/}"
        fi
    done
else
    if python3 - "${PS_FILES[@]}" <<'PY'
import sys

for path in sys.argv[1:]:
    text = open(path, encoding="utf-8").read()
    stack = []
    pairs = {")": "(", "}": "{", "]": "["}
    in_single = False
    in_double = False
    in_block_comment = False
    in_here_double = False
    in_here_single = False
    i = 0
    n = len(text)
    while i < n:
        ch = text[i]
        nxt = text[i + 1] if i + 1 < n else ""
        if in_block_comment:
            if ch == "#" and nxt == ">":
                in_block_comment = False
                i += 2
                continue
            i += 1
            continue
        if in_here_double:
            if (i == 0 or text[i - 1] == "\n") and ch == '"' and nxt == "@":
                in_here_double = False
                i += 2
                continue
            i += 1
            continue
        if in_here_single:
            if (i == 0 or text[i - 1] == "\n") and ch == "'" and nxt == "@":
                in_here_single = False
                i += 2
                continue
            i += 1
            continue
        if not in_single and not in_double and ch == "<" and nxt == "#":
            in_block_comment = True
            i += 2
            continue
        if not in_single and not in_double and ch == "@":
            if nxt == '"' and (i + 2 < n and text[i + 2] in ("\n", "\r")):
                in_here_double = True
                i += 2
                continue
            if nxt == "'" and (i + 2 < n and text[i + 2] in ("\n", "\r")):
                in_here_single = True
                i += 2
                continue
        if not in_single and not in_double and ch == "#":
            while i < n and text[i] != "\n":
                i += 1
            continue
        if in_single:
            if ch == "'" and nxt == "'":
                i += 2
                continue
            if ch == "'":
                in_single = False
            i += 1
            continue
        if in_double:
            if ch == "`" and i + 1 < n:
                i += 2
                continue
            if ch == '"':
                in_double = False
            i += 1
            continue
        if ch == "'":
            in_single = True
        elif ch == '"':
            in_double = True
        elif ch in "({[":
            stack.append(ch)
        elif ch in ")}]":
            if not stack or stack[-1] != pairs[ch]:
                print(f"Unbalanced '{ch}' in {path} at offset {i}", file=sys.stderr)
                sys.exit(1)
            stack.pop()
        i += 1
    if in_single or in_double or in_block_comment or in_here_double or in_here_single or stack:
        print(
            f"Unclosed token in {path}: single={in_single} double={in_double} "
            f"block={in_block_comment} here_d={in_here_double} here_s={in_here_single} stack={stack}",
            file=sys.stderr,
        )
        sys.exit(1)
PY
    then
        pass "PowerShell static delimiter/quote checks passed for all .ps1 files"
    else
        fail "PowerShell static check failed"
    fi
fi

assert_contains "$REPO_DIR/bin/remote-computer.cmd" "remote-computer.ps1" "Windows CMD shim delegates to remote-computer.ps1"
assert_contains "$REPO_DIR/lib/common.ps1" "enablecredsspsupport:i:1" "common.ps1 enforces NLA RDP directive"
assert_contains "$REPO_DIR/lib/common.ps1" "redirectdrives:i:0" "common.ps1 disables RDP drive redirection"
assert_contains "$REPO_DIR/lib/common.ps1" "redirectwebauthn:i:0" "common.ps1 disables RDP WebAuthn redirection"
assert_contains "$REPO_DIR/lib/common.ps1" "IdentitiesOnly yes" "common.ps1 enforces SSH IdentitiesOnly yes"
assert_contains "$REPO_DIR/lib/common.ps1" "ForwardAgent no" "common.ps1 enforces SSH ForwardAgent no"
assert_contains "$REPO_DIR/lib/common.ps1" "icacls" "common.ps1 enforces owner-only ACLs via icacls"
assert_contains "$REPO_DIR/setup-host.ps1" "100.64.0.0/10" "setup-host.ps1 restricts Windows firewall rules to Tailscale CGNAT"
assert_contains "$REPO_DIR/setup-host.ps1" "PasswordAuthentication no" "setup-host.ps1 supports sshd_config key-only hardening"
assert_contains "$REPO_DIR/setup-host.ps1" "UserAuthentication" "setup-host.ps1 enforces Windows RDP NLA"
assert_contains "$REPO_DIR/setup-client.ps1" "cmdkey" "setup-client.ps1 supports Windows Credential Manager (cmdkey)"
assert_contains "$REPO_DIR/install.ps1" "uwenayoallain/remote-computer" "install.ps1 points to GitHub repo"

# ---------------------------------------------------------------------------
# 3. Repository hygiene & personal-info leak checks
# ---------------------------------------------------------------------------
if python3 - "$REPO_DIR" <<'PY'
import hashlib
import os
import re
import sys

root = sys.argv[1]

# SHA-256 digests of forbidden personal tokens (kept as hashes so zero personal strings exist in repo)
FORBIDDEN_HASHES = {
    "cc701838385c10a41d1538c2022c94d2d58ab9f491ce18a0f7edae83ab7f7e4c",
    "6f1fe95f524020f8214a3db9411afd9c7912b98f65751aef05bbfb02e92cfb56",
    "9d90e43fa7e71c3a511924463cb004449244c7e2b87b0cbb79345af65303ebb3",
    "85637eb2c3dc95e74f983d1257c6aa72020bb604d17f2e8d3f2520c22aa5d0c3",
    "00981d641b4d41d8837adeb0e351229b8f044c69e37785342c393f61e4aff371",
    "84dac9bc87bab38f315a52227b047442ad5e26da0aba10bd52d904ca2f87c195",
    "42e20caa494de7b5aad75f34999e68cbbf40f92bcbdb04ad0ffa4db8fdb19311",
    "84c1a70cebfdecdb32e0caeb2f7085d99b0ac135370c84181ba3f61cd242bb79",
    "aed3893adc158e5152f990a243d05e1faf97d2e407673a129cafbd14f101b06d",
    "9b7f5b1287ac54818ca570bcc3fc52715c674c1b46636962773e0c5e6946f1b9",
}

ALLOWED_IPV4 = {
    "100.64.0.0",
    "100.64.0.10",
    "100.64.0.20",
    "127.0.0.1",
    "0.0.0.0",
    "0.0.1.0",  # OpenSSH Windows capability version suffix (~~~~0.0.1.0)
}

ALLOWED_TS_HOSTS = {
    "my-host.tailnet.ts.net",
    "workstation.tailnet.ts.net",
    "host.tailnet.ts.net",
    "evil.ts.net",
}

errors = []
for dirpath, dirnames, filenames in os.walk(root):
    dirnames[:] = [d for d in dirnames if d not in (".git", "node_modules", ".wrangler")]
    for name in filenames:
        if name in ("config.env", "wrangler.jsonc") or name.endswith((".rdp", ".remmina", ".token")):
            continue
        p = os.path.join(dirpath, name)
        rel = os.path.relpath(p, root)
        try:
            data = open(p, encoding="utf-8").read()
        except Exception:
            continue

        # 1. Zero em dashes (U+2014)
        if "\u2014" in data:
            errors.append(f"{rel}: contains em dash (U+2014)")

        # 2. Zero AI attribution
        if re.search(r"Co-Authored-By:\s*(Claude|GPT|Gemini|Copilot|OpenAI|Anthropic|AI)", data, re.I):
            errors.append(f"{rel}: contains AI Co-Authored-By attribution")

        # 3. Forbidden personal token hashes
        for tok in re.findall(r"[A-Za-z0-9][A-Za-z0-9._-]*", data):
            h = hashlib.sha256(tok.lower().encode("utf-8")).hexdigest()
            if h in FORBIDDEN_HASHES:
                errors.append(f"{rel}: matched forbidden personal token hash ({h[:12]}...)")
                break

        # 4. Real IPv4 addresses (only RFC/CGNAT doc examples allowed)
        for ip in re.findall(r"\b(?:\d{1,3}\.){3}\d{1,3}\b", data):
            if ip not in ALLOWED_IPV4:
                errors.append(f"{rel}: unexpected IPv4 address '{ip}'")

        # 5. Real *.ts.net hostnames
        for host in re.findall(r"\b[a-z0-9-]+\.[a-z0-9.-]+\.ts\.net\b", data, re.I):
            if host.lower() not in ALLOWED_TS_HOSTS:
                errors.append(f"{rel}: unexpected Tailscale hostname '{host}'")

        # 6. 32-hex Cloudflare Account/KV IDs (excluding 64-hex SHA-256 digests)
        for hex32 in re.findall(r"(?<![0-9a-fA-F])[0-9a-fA-F]{32}(?![0-9a-fA-F])", data):
            errors.append(f"{rel}: possible 32-hex Cloudflare/secret ID '{hex32}'")

        # 7. Private keys or hardcoded non-empty tokens
        if ("BEGIN " + "OPENSSH PRIVATE KEY") in data or ("BEGIN " + "RSA PRIVATE KEY") in data:
            errors.append(f"{rel}: contains private key material")

if errors:
    for e in errors:
        print(f"HYGIENE/LEAK ERROR: {e}", file=sys.stderr)
    sys.exit(1)
PY
then
    pass "Zero personal IPs/hostnames/Cloudflare IDs, zero em dashes, zero AI attribution"
else
    fail "Repository hygiene or personal-info leak check failed"
fi

# ---------------------------------------------------------------------------
# 4. Cloudflare Worker syntax & security tests via node
# ---------------------------------------------------------------------------
if command -v node >/dev/null 2>&1; then
    if node --check "$REPO_DIR/cloudflare/redirect-worker/src/index.js"; then
        pass "node --check: cloudflare/redirect-worker/src/index.js"
    else
        fail "node --check: cloudflare/redirect-worker/src/index.js"
    fi

    if node --input-type=module - "$REPO_DIR/cloudflare/redirect-worker/src/index.js" <<'JS'
import assert from "node:assert/strict";
import { pathToFileURL } from "node:url";

const workerMod = await import(pathToFileURL(process.argv[2]).href);
const worker = workerMod.default;

function assertSecHeaders(res, label) {
  assert.equal(
    res.headers.get("strict-transport-security"),
    "max-age=31536000; includeSubDomains",
    `${label}: HSTS`
  );
  assert.equal(res.headers.get("x-content-type-options"), "nosniff", `${label}: nosniff`);
  assert.equal(res.headers.get("x-frame-options"), "DENY", `${label}: X-Frame-Options`);
  assert.equal(res.headers.get("referrer-policy"), "no-referrer", `${label}: Referrer-Policy`);
  assert.equal(
    res.headers.get("x-robots-tag"),
    "noindex, nofollow, noarchive",
    `${label}: X-Robots-Tag`
  );
  assert.equal(res.headers.get("cache-control"), "no-store", `${label}: Cache-Control`);
}

const makeEnv = (kvVal, defVal = "") => ({
  REDIRECT_KV: {
    async get(key) {
      assert.equal(key, "target_origin");
      return kvVal;
    },
  },
  DEFAULT_TARGET_ORIGIN: defVal,
});

// 1. Valid GET redirect
{
  const res = await worker.fetch(
    new Request("https://computer.example.com/sessions?id=42", { method: "GET" }),
    makeEnv("https://my-host.tailnet.ts.net")
  );
  assert.equal(res.status, 302);
  assert.equal(res.headers.get("location"), "https://my-host.tailnet.ts.net/sessions?id=42");
  assertSecHeaders(res, "GET valid");
}

// 2. Valid HEAD redirect
{
  const res = await worker.fetch(
    new Request("https://computer.example.com/", { method: "HEAD" }),
    makeEnv("https://my-host.tailnet.ts.net/")
  );
  assert.equal(res.status, 302);
  assert.equal(res.headers.get("location"), "https://my-host.tailnet.ts.net/");
  assertSecHeaders(res, "HEAD valid");
}

// 3. Disallowed HTTP methods -> 405
for (const method of ["POST", "PUT", "DELETE", "PATCH"]) {
  const res = await worker.fetch(
    new Request("https://computer.example.com/", { method }),
    makeEnv("https://my-host.tailnet.ts.net")
  );
  assert.equal(res.status, 405, `${method} must be 405`);
  assert.equal(res.headers.get("allow"), "GET, HEAD");
  assertSecHeaders(res, method);
}

// 4. /robots.txt
{
  const res = await worker.fetch(
    new Request("https://computer.example.com/robots.txt", { method: "GET" }),
    makeEnv("https://my-host.tailnet.ts.net")
  );
  assert.equal(res.status, 200);
  const body = await res.text();
  assert.match(body, /Disallow:\s*\//);
  assertSecHeaders(res, "robots.txt");
}

// 5. Reject non-*.ts.net or non-HTTPS origins -> 503
for (const badOrigin of [
  "",
  "http://my-host.tailnet.ts.net",
  "https://evil.example.com",
  "https://ts.net",
  "https://user:pass@my-host.tailnet.ts.net",
  "https://my-host.tailnet.ts.net/extra",
  "javascript:alert(1)",
]) {
  const res = await worker.fetch(
    new Request("https://computer.example.com/", { method: "GET" }),
    makeEnv(badOrigin)
  );
  assert.equal(res.status, 503, `bad origin '${badOrigin}' must return 503`);
  assertSecHeaders(res, `bad origin ${badOrigin}`);
}

// 6. Open-redirect path hardening
for (const badPath of ["//evil.example.com/pwn", "///evil.example.com", "/\\evil.example.com", "/%5cevil.example.com"]) {
  const res = await worker.fetch(
    new Request(`https://computer.example.com${badPath}`, { method: "GET" }),
    makeEnv("https://my-host.tailnet.ts.net")
  );
  assertSecHeaders(res, `open-redirect ${badPath}`);
  if (res.status === 302) {
    const loc = new URL(res.headers.get("location"));
    assert.equal(loc.origin, "https://my-host.tailnet.ts.net", `origin locked for ${badPath}`);
  } else {
    assert.equal(res.status, 400, `rejected bad path ${badPath} with 400`);
  }
}
JS
    then
        pass "Cloudflare Worker method, robots.txt, *.ts.net origin, open-redirect, and security header tests passed"
    else
        fail "Cloudflare Worker security tests failed"
    fi
fi

# ---------------------------------------------------------------------------
# 5. Config loading & SSH hardening config rendering unit tests
# ---------------------------------------------------------------------------
TEST_CFG="$TMP_ROOT/config.env"
cat > "$TEST_CFG" <<'EOF'
HOST_ALIAS="main-pc"
HOST_DISPLAY_NAME="MainPC"
HOST_ADDRESS="100.64.0.10"
HOST_TAILSCALE_DNS="my-host.tailnet.ts.net"
SSH_USER="alice"
SSH_PORT="22"
SSH_KEY_PATH="~/.ssh/id_ed25519"
SSH_FORWARD_ALIAS="main-fwd"
SSH_LOCAL_FORWARDS="4001 8080 8025"
RDP_ENABLED="true"
RDP_PORT="3389"
RDP_USER="alice"
RDP_SCREEN_MODE="2"
RDP_MULTIMON="1"
RDP_DYNAMIC_RESOLUTION="1"
RDP_WIDTH="1600"
RDP_HEIGHT="900"
RDP_ENABLE_NLA="1"
RDP_AUTH_LEVEL="0"
T3_ENABLED="true"
T3_LOCAL_ONLY="true"
T3_UP_ARGS="--connect --no-lan --yes"
REDIRECT_DOMAIN="computer.example.com"
CLOUDFLARE_ACCOUNT_ID="acct_test_123"
CLOUDFLARE_KV_NAMESPACE_ID="kv_test_456"
CLOUDFLARE_KV_KEY="target_origin"
EOF
chmod 600 "$TEST_CFG"

if (
    # shellcheck source=../lib/common.sh
    source "$REPO_DIR/lib/common.sh"
    load_config "$TEST_CFG"
    [ "$HOST_ALIAS" = "main-pc" ]
    [ "$HOST_ADDRESS" = "100.64.0.10" ]
    [ "$SSH_FORWARD_ALIAS" = "main-fwd" ]
    [ "$RDP_ENABLE_NLA" = "1" ]
    [ "$T3_LOCAL_ONLY" = "true" ]
    [ "$(get_t3_web_url)" = "https://computer.example.com" ]
); then
    pass "load_config parses config values and web URL correctly"
else
    fail "load_config failed"
fi

# Test render_sshd_hardening_conf with and without key-only lockout protection
SSHD_CONF_KEYONLY="$TMP_ROOT/sshd-keyonly.conf"
SSHD_CONF_SAFE="$TMP_ROOT/sshd-safe.conf"
(
    # shellcheck source=../lib/common.sh
    source "$REPO_DIR/lib/common.sh"
    render_sshd_hardening_conf "100.64.0.10" "fd7a:115c:a1e0::1" "true" > "$SSHD_CONF_KEYONLY"
    render_sshd_hardening_conf "100.64.0.10" "" "false" > "$SSHD_CONF_SAFE"
)

assert_contains "$SSHD_CONF_KEYONLY" "ListenAddress 100.64.0.10" "sshd hardening binds Tailscale IPv4"
assert_contains "$SSHD_CONF_KEYONLY" "ListenAddress fd7a:115c:a1e0::1" "sshd hardening binds Tailscale IPv6 when available"
assert_contains "$SSHD_CONF_KEYONLY" "PasswordAuthentication no" "sshd hardening disables PasswordAuthentication when keys exist"
assert_contains "$SSHD_CONF_KEYONLY" "KbdInteractiveAuthentication no" "sshd hardening disables KbdInteractiveAuthentication"
assert_contains "$SSHD_CONF_KEYONLY" "AuthenticationMethods publickey" "sshd hardening sets AuthenticationMethods publickey"
assert_contains "$SSHD_CONF_KEYONLY" "PermitRootLogin no" "sshd hardening disables PermitRootLogin"
assert_contains "$SSHD_CONF_KEYONLY" "MaxAuthTries 3" "sshd hardening limits MaxAuthTries 3"
assert_contains "$SSHD_CONF_KEYONLY" "X11Forwarding no" "sshd hardening disables X11Forwarding"
assert_contains "$SSHD_CONF_KEYONLY" "AllowAgentForwarding no" "sshd hardening disables AllowAgentForwarding"
assert_contains "$SSHD_CONF_KEYONLY" "AllowTcpForwarding local" "sshd hardening restricts AllowTcpForwarding local"
assert_not_contains "$SSHD_CONF_SAFE" "PasswordAuthentication no" "sshd hardening avoids lockout when no authorized_keys exist"

# ---------------------------------------------------------------------------
# 6. Unified CLI routing & dry-run tests in isolated HOME
# ---------------------------------------------------------------------------
CLI="$REPO_DIR/bin/remote-computer"
DRY_HOME="$TMP_ROOT/dry-home"
mkdir -p "$DRY_HOME/Desktop" "$DRY_HOME/.ssh"

if "$CLI" help >/dev/null && "$CLI" --help >/dev/null; then
    pass "remote-computer help / --help exits 0"
else
    fail "remote-computer help / --help failed"
fi

# init wizard (non-interactive) creates chmod 600 config.env
INIT_CFG="$TMP_ROOT/init-config.env"
if HOME="$DRY_HOME" "$CLI" init --config "$INIT_CFG" --yes >/dev/null; then
    INIT_MODE="$(stat -c '%a' "$INIT_CFG" 2>/dev/null || stat -f '%Lp' "$INIT_CFG")"
    assert_eq "$INIT_MODE" "600" "remote-computer init creates config.env with chmod 600"
    assert_contains "$INIT_CFG" 'T3_UP_ARGS="--connect --no-lan --yes"' "remote-computer init sets T3 no-lan default"
else
    fail "remote-computer init failed"
fi

if HOME="$DRY_HOME" "$CLI" host --config "$TEST_CFG" --dry-run --skip-install >/dev/null; then
    pass "remote-computer host --dry-run exits 0"
else
    fail "remote-computer host --dry-run failed"
fi

if HOME="$DRY_HOME" "$CLI" client --config "$TEST_CFG" --dry-run --skip-install --output-dir "$TMP_ROOT/dry-out" --desktop-dir "$DRY_HOME/Desktop" >/dev/null; then
    pass "remote-computer client --dry-run exits 0"
else
    fail "remote-computer client --dry-run failed"
fi

if HOME="$DRY_HOME" "$CLI" sync --config "$TEST_CFG" --dry-run >/dev/null; then
    pass "remote-computer sync --dry-run exits 0"
else
    fail "remote-computer sync --dry-run failed"
fi

if HOME="$DRY_HOME" "$CLI" pair --config "$TEST_CFG" --dry-run >/dev/null; then
    pass "remote-computer pair --dry-run exits 0"
else
    fail "remote-computer pair --dry-run failed"
fi

if HOME="$DRY_HOME" "$CLI" ssh --config "$TEST_CFG" --dry-run | grep -Fq "ssh main-pc"; then
    pass "remote-computer ssh --dry-run targets HOST_ALIAS"
else
    fail "remote-computer ssh --dry-run failed"
fi

if HOME="$DRY_HOME" "$CLI" ssh forward --config "$TEST_CFG" --dry-run | grep -Fq "ssh main-fwd"; then
    pass "remote-computer ssh forward --dry-run targets SSH_FORWARD_ALIAS"
else
    fail "remote-computer ssh forward --dry-run failed"
fi

if HOME="$DRY_HOME" "$CLI" web --config "$TEST_CFG" --dry-run | grep -Fq "https://computer.example.com"; then
    pass "remote-computer web --dry-run targets REDIRECT_DOMAIN"
else
    fail "remote-computer web --dry-run failed"
fi

# Harden dry-run lockout protection vs authorized_keys present vs --force-key-only
HARDEN_NO_KEY_OUT="$TMP_ROOT/harden-no-key.out"
HOME="$DRY_HOME" "$CLI" harden --config "$TEST_CFG" --dry-run > "$HARDEN_NO_KEY_OUT" 2>&1
assert_not_contains "$HARDEN_NO_KEY_OUT" "PasswordAuthentication no" "remote-computer harden --dry-run keeps PasswordAuthentication when authorized_keys is empty"

HARDEN_FORCE_OUT="$TMP_ROOT/harden-force.out"
HOME="$DRY_HOME" "$CLI" harden --config "$TEST_CFG" --dry-run --force-key-only > "$HARDEN_FORCE_OUT" 2>&1
assert_contains "$HARDEN_FORCE_OUT" "PasswordAuthentication no" "remote-computer harden --force-key-only emits PasswordAuthentication no"

printf 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAITestKeyExampleOnly alice@laptop\n' > "$DRY_HOME/.ssh/authorized_keys"
chmod 600 "$DRY_HOME/.ssh/authorized_keys"
HARDEN_WITH_KEY_OUT="$TMP_ROOT/harden-with-key.out"
HOME="$DRY_HOME" "$CLI" harden --config "$TEST_CFG" --dry-run > "$HARDEN_WITH_KEY_OUT" 2>&1
assert_contains "$HARDEN_WITH_KEY_OUT" "PasswordAuthentication no" "remote-computer harden emits PasswordAuthentication no when authorized_keys has a key"
assert_contains "$HARDEN_WITH_KEY_OUT" "ufw allow in on tailscale0" "remote-computer harden restricts UFW to tailscale0"

if [ ! -e "$DRY_HOME/.ssh/config" ] && [ ! -e "$TMP_ROOT/dry-out" ]; then
    pass "--dry-run leaves isolated HOME and output dir untouched"
else
    fail "--dry-run unexpectedly created files"
fi

# ---------------------------------------------------------------------------
# 7. Installer dry-run + local git install/symlink/uninstall test
# ---------------------------------------------------------------------------
if HOME="$DRY_HOME" "$REPO_DIR/install.sh" --dry-run >/dev/null; then
    pass "install.sh --dry-run exits 0"
else
    fail "install.sh --dry-run failed"
fi

if HOME="$DRY_HOME" "$REPO_DIR/install.sh" --uninstall --dry-run >/dev/null; then
    pass "install.sh --uninstall --dry-run exits 0"
else
    fail "install.sh --uninstall --dry-run failed"
fi

# Build a temporary local git origin from REPO_DIR to test install.sh end-to-end
FAKE_ORIGIN="$TMP_ROOT/fake-origin"
mkdir -p "$FAKE_ORIGIN"
cp -R "$REPO_DIR"/. "$FAKE_ORIGIN"/
rm -rf "$FAKE_ORIGIN/.git"
git -C "$FAKE_ORIGIN" init -q -b main
git -C "$FAKE_ORIGIN" config user.email "test@example.com"
git -C "$FAKE_ORIGIN" config user.name "Test User"
git -C "$FAKE_ORIGIN" add -A
git -C "$FAKE_ORIGIN" commit -q -m "test snapshot"

INST_DIR="$TMP_ROOT/installed-rc"
INST_BIN="$TMP_ROOT/installed-bin"
if REMOTE_COMPUTER_REPO_URL="$FAKE_ORIGIN" "$REPO_DIR/install.sh" --dir "$INST_DIR" --bin-dir "$INST_BIN" --ref main >/dev/null; then
    if [ -L "$INST_BIN/remote-computer" ] && "$INST_BIN/remote-computer" help >/dev/null; then
        pass "install.sh clones repo, symlinks remote-computer, and symlinked CLI runs"
    else
        fail "installed remote-computer symlink did not execute cleanly"
    fi
    if "$REPO_DIR/install.sh" --dir "$INST_DIR" --bin-dir "$INST_BIN" --uninstall >/dev/null && [ ! -e "$INST_BIN/remote-computer" ] && [ ! -e "$INST_DIR" ]; then
        pass "install.sh --uninstall cleanly removes symlink and install directory"
    else
        fail "install.sh --uninstall left files behind"
    fi
else
    fail "install.sh local git install failed"
fi

# ---------------------------------------------------------------------------
# 8. Isolated client setup: hardened SSH config, Ed25519 key, hardened .rdp
# ---------------------------------------------------------------------------
CLIENT_HOME="$TMP_ROOT/client-home"
CLIENT_OUT="$TMP_ROOT/client-out"
CLIENT_DESKTOP="$CLIENT_HOME/Desktop"
mkdir -p "$CLIENT_HOME/.ssh" "$CLIENT_OUT" "$CLIENT_DESKTOP"
chmod 700 "$CLIENT_HOME/.ssh"

cat > "$CLIENT_HOME/.ssh/config" <<'EOF'
Host github.com
    HostName github.com
    User git
EOF
chmod 600 "$CLIENT_HOME/.ssh/config"

if HOME="$CLIENT_HOME" "$CLI" client \
    --config "$TEST_CFG" \
    --skip-install \
    --output-dir "$CLIENT_OUT" \
    --desktop-dir "$CLIENT_DESKTOP" >/dev/null; then
    pass "remote-computer client succeeds in isolated HOME"
else
    fail "remote-computer client failed in isolated HOME"
fi

SSH_CFG="$CLIENT_HOME/.ssh/config"
REPO_RDP="$CLIENT_OUT/MainPC-Remote-Desktop.rdp"
DESK_RDP="$CLIENT_DESKTOP/MainPC-Remote-Desktop.rdp"
REMMINA_FILE="$CLIENT_HOME/.local/share/remmina/remote-computer-main-pc.remmina"
WEB_SHORTCUT="$CLIENT_DESKTOP/MainPC-T3-Code.desktop"

if [ -f "$CLIENT_HOME/.ssh/id_ed25519" ] && [ -f "$CLIENT_HOME/.ssh/id_ed25519.pub" ]; then
    KEY_MODE="$(stat -c '%a' "$CLIENT_HOME/.ssh/id_ed25519" 2>/dev/null || stat -f '%Lp' "$CLIENT_HOME/.ssh/id_ed25519")"
    assert_eq "$KEY_MODE" "600" "Ed25519 SSH private key generated with chmod 600"
else
    fail "Ed25519 SSH key pair missing"
fi

assert_contains "$SSH_CFG" "Host github.com" "Pre-existing SSH Host github.com preserved"
assert_contains "$SSH_CFG" "Host main-pc" "Managed SSH Host main-pc generated"
assert_contains "$SSH_CFG" "HostName 100.64.0.10" "Managed SSH HostName set"
assert_contains "$SSH_CFG" "User alice" "Managed SSH User set"
assert_contains "$SSH_CFG" "IdentitiesOnly yes" "SSH client config enforces IdentitiesOnly yes"
assert_contains "$SSH_CFG" "ForwardAgent no" "SSH client config enforces ForwardAgent no"
assert_contains "$SSH_CFG" "StrictHostKeyChecking accept-new" "SSH client config enforces StrictHostKeyChecking accept-new"
assert_contains "$SSH_CFG" "HashKnownHosts yes" "SSH client config enforces HashKnownHosts yes"
assert_contains "$SSH_CFG" "Host main-fwd" "Managed SSH forward alias main-fwd generated"
assert_contains "$SSH_CFG" "LocalForward 4001 localhost:4001" "LocalForward 4001 generated"
assert_contains "$SSH_CFG" "LocalForward 8080 localhost:8080" "LocalForward 8080 generated"
assert_contains "$SSH_CFG" "LocalForward 8025 localhost:8025" "LocalForward 8025 generated"

if command -v ssh >/dev/null 2>&1; then
    if HOME="$CLIENT_HOME" ssh -G -F "$SSH_CFG" main-pc >/dev/null 2>&1; then
        pass "OpenSSH parser (ssh -G) validates generated hardened SSH config"
    else
        fail "OpenSSH parser (ssh -G) rejected generated SSH config"
    fi
fi

assert_contains "$REPO_RDP" "full address:s:100.64.0.10:3389" ".rdp has host and port"
assert_contains "$REPO_RDP" "username:s:alice" ".rdp has username"
assert_contains "$REPO_RDP" "enablecredsspsupport:i:1" ".rdp enforces NLA (CredSSP)"
assert_contains "$REPO_RDP" "authentication level:i:0" ".rdp sets authentication level 0 for self-signed TLS"
assert_contains "$REPO_RDP" "screen mode id:i:2" ".rdp enables fullscreen mode"
assert_contains "$REPO_RDP" "use multimon:i:1" ".rdp enables multi-monitor span"
assert_contains "$REPO_RDP" "dynamic resolution:i:1" ".rdp enables dynamic resolution"
assert_contains "$REPO_RDP" "redirectdrives:i:0" ".rdp disables drive redirection"
assert_contains "$REPO_RDP" "drivestoredirect:s:" ".rdp clears drivestoredirect"
assert_contains "$REPO_RDP" "redirectprinters:i:0" ".rdp disables printer redirection"
assert_contains "$REPO_RDP" "redirectcomports:i:0" ".rdp disables COM port redirection"
assert_contains "$REPO_RDP" "redirectsmartcards:i:0" ".rdp disables smartcard redirection"
assert_contains "$REPO_RDP" "redirectposdevices:i:0" ".rdp disables POS device redirection"
assert_contains "$REPO_RDP" "redirectwebauthn:i:0" ".rdp disables WebAuthn redirection"

if cmp -s "$REPO_RDP" "$DESK_RDP"; then
    pass "Desktop .rdp file matches repo output .rdp file"
else
    fail "Desktop .rdp file missing or differs from repo output .rdp file"
fi

assert_contains "$REMMINA_FILE" "security=nla" "Remmina profile uses NLA"
assert_contains "$REMMINA_FILE" "multimon=1" "Remmina profile enables multimon"
assert_contains "$WEB_SHORTCUT" "URL=https://computer.example.com" "Desktop web shortcut points to https://computer.example.com"

# Verify config.env permission check catches 644 and passes 600
PERM_CFG="$TMP_ROOT/perm-check.env"
cp "$TEST_CFG" "$PERM_CFG"
chmod 644 "$PERM_CFG"
PERM_FAIL_OUT="$TMP_ROOT/perm-fail.out"
HOME="$CLIENT_HOME" "$CLI" check --client --config "$PERM_CFG" > "$PERM_FAIL_OUT" 2>&1 || true
assert_contains "$PERM_FAIL_OUT" "[FAIL] Permissions on config file" "check --client flags overly broad (644) config.env"

chmod 600 "$PERM_CFG"
PERM_PASS_OUT="$TMP_ROOT/perm-pass.out"
HOME="$CLIENT_HOME" "$CLI" check --client --config "$PERM_CFG" > "$PERM_PASS_OUT" 2>&1 || true
assert_contains "$PERM_PASS_OUT" "[PASS] Permissions on config file" "check --client passes chmod 600 config.env"

# Verify host check outputs security posture lines
HOST_CHECK_OUT="$TMP_ROOT/host-check.out"
HOME="$CLIENT_HOME" "$CLI" check --host --config "$PERM_CFG" > "$HOST_CHECK_OUT" 2>&1 || true
assert_contains "$HOST_CHECK_OUT" "Permissions on config file" "check --host inspects config.env permissions"

# ---------------------------------------------------------------------------
# 9. Idempotency test: re-running client setup produces identical output
# ---------------------------------------------------------------------------
SSH_CFG_BEFORE="$(cat "$SSH_CFG")"
PUB_KEY_BEFORE="$(cat "$CLIENT_HOME/.ssh/id_ed25519.pub")"

HOME="$CLIENT_HOME" "$CLI" client \
    --config "$TEST_CFG" \
    --skip-install \
    --output-dir "$CLIENT_OUT" \
    --desktop-dir "$CLIENT_DESKTOP" >/dev/null

SSH_CFG_AFTER="$(cat "$SSH_CFG")"
PUB_KEY_AFTER="$(cat "$CLIENT_HOME/.ssh/id_ed25519.pub")"
BLOCK_COUNT="$(grep -c '^# >>> remote-computer managed block >>>$' "$SSH_CFG")"

assert_eq "$SSH_CFG_AFTER" "$SSH_CFG_BEFORE" "Re-running client setup keeps ~/.ssh/config byte-for-byte identical"
assert_eq "$PUB_KEY_AFTER" "$PUB_KEY_BEFORE" "Re-running client setup preserves existing Ed25519 key"
assert_eq "$BLOCK_COUNT" "1" "Managed SSH config block appears exactly once"

# ---------------------------------------------------------------------------
# 10. Host switch test & NLA enforcement override test
# ---------------------------------------------------------------------------
SWITCH_CFG="$TMP_ROOT/config-new-host.env"
cat > "$SWITCH_CFG" <<'EOF'
HOST_ALIAS="workstation"
HOST_DISPLAY_NAME="Workstation"
HOST_ADDRESS="100.64.0.20"
HOST_TAILSCALE_DNS="workstation.tailnet.ts.net"
SSH_USER="bob"
SSH_PORT="2222"
SSH_KEY_PATH="~/.ssh/id_ed25519"
SSH_FORWARD_ALIAS="work-dev"
SSH_LOCAL_FORWARDS="3000 9000:127.0.0.1:9001"
RDP_ENABLED="true"
RDP_PORT="3389"
RDP_USER="bob"
RDP_SCREEN_MODE="2"
RDP_MULTIMON="1"
RDP_DYNAMIC_RESOLUTION="1"
RDP_ENABLE_NLA="0"
REDIRECT_DOMAIN=""
EOF
chmod 600 "$SWITCH_CFG"

HOME="$CLIENT_HOME" "$CLI" client \
    --config "$SWITCH_CFG" \
    --skip-install \
    --output-dir "$CLIENT_OUT" \
    --desktop-dir "$CLIENT_DESKTOP" >/dev/null 2>&1

assert_contains "$SSH_CFG" "Host github.com" "Host switch preserves unrelated SSH hosts"
assert_not_contains "$SSH_CFG" "Host main-pc" "Host switch removes old managed host alias"
assert_contains "$SSH_CFG" "Host workstation" "Host switch writes new host alias"
assert_contains "$SSH_CFG" "Port 2222" "Host switch includes custom SSH port"
assert_contains "$SSH_CFG" "LocalForward 9000 127.0.0.1:9001" "Host switch supports explicit local:host:port forward"
assert_contains "$CLIENT_OUT/Workstation-Remote-Desktop.rdp" "enablecredsspsupport:i:1" "NLA remains enforced even when config sets RDP_ENABLE_NLA=0"
assert_contains "$CLIENT_DESKTOP/Workstation-T3-Code.desktop" "URL=https://workstation.tailnet.ts.net" "Web URL falls back to HOST_TAILSCALE_DNS when REDIRECT_DOMAIN is empty"

printf '\nSummary: %d passed, %d failed\n' "$PASS_COUNT" "$FAIL_COUNT"
[ "$FAIL_COUNT" -eq 0 ]
