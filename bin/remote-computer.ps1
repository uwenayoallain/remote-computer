<#
.SYNOPSIS
Unified Windows CLI entrypoint for remote-computer.

.DESCRIPTION
Provides the same subcommands as the Linux/macOS CLI:
  init, host, client, pair, sync, rdp, ssh, web, check, harden, update, help
#>
[CmdletBinding()]
param(
    [Parameter(Position = 0)]
    [string]$Command = "help",

    [Parameter(ValueFromRemainingArguments = $true)]
    [string[]]$RestArgs = @()
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$RepoDir = Split-Path -Parent $PSScriptRoot
. (Join-Path $RepoDir "lib\common.ps1")

$DefaultConfigPath = if (-not [string]::IsNullOrWhiteSpace($env:REMOTE_COMPUTER_CONFIG)) {
    $env:REMOTE_COMPUTER_CONFIG
} else {
    Join-Path $RepoDir "config.env"
}

function Show-Usage {
    @"
Usage: remote-computer <command> [options]

Unified CLI for managing your remote computer over Tailscale (SSH, RDP, T3 Code).

Commands:
  init       Interactive wizard to create/update config.env (owner-only ACL)
  host       Set up this machine as the main host (setup-host.ps1)
  client     Set up this machine as a client (setup-client.ps1)
  pair       Sync Cloudflare redirect (if configured) and run t3 pair --tailscale
  sync       Sync this host's Tailscale HTTPS origin to Cloudflare KV
  rdp        Launch Remote Desktop (mstsc) to the configured host
  ssh        Connect via SSH (pass 'forward' for SSH_FORWARD_ALIAS)
  web        Open the configured T3 Code HTTPS URL in your default browser
  check      Run connectivity and security posture checks (--host or --client)
  harden     Run host security hardening (SSH key-only + Tailscale firewall)
  update     Safely update this toolkit checkout (git pull --ff-only)
  help       Show this help message

Examples:
  remote-computer init
  remote-computer host --dry-run
  remote-computer harden --dry-run
  remote-computer client -CopyKey -StoreRdpCredentials
  remote-computer check
  remote-computer ssh
  remote-computer ssh forward
  remote-computer rdp
  remote-computer web
  remote-computer pair
"@ | Write-Host
}

function Read-PromptDefault {
    param(
        [string]$Label,
        [string]$DefaultValue,
        [switch]$NonInteractive
    )
    if ($NonInteractive) {
        return $DefaultValue
    }
    $prompt = if ([string]::IsNullOrWhiteSpace($DefaultValue)) { "$Label" } else { "$Label [$DefaultValue]" }
    $val = Read-Host $prompt
    if ([string]::IsNullOrWhiteSpace($val)) {
        return $DefaultValue
    }
    return $val.Trim()
}

function Convert-ForwardArgs {
    param([string[]]$RawArgs)
    $mapped = New-Object System.Collections.Generic.List[string]
    $hasConfig = $false
    for ($i = 0; $i -lt $RawArgs.Count; $i++) {
        $a = $RawArgs[$i]
        switch ($a) {
            "--config" {
                $hasConfig = $true
                $mapped.Add("-ConfigPath")
            }
            "-ConfigPath" {
                $hasConfig = $true
                $mapped.Add($a)
            }
            "--dry-run" { $mapped.Add("-DryRun") }
            "--check" { $mapped.Add("-Check") }
            "--harden" { $mapped.Add("-Harden") }
            "--force-key-only" { $mapped.Add("-ForceKeyOnly") }
            "--skip-install" { $mapped.Add("-SkipInstall") }
            "--copy-key" { $mapped.Add("-CopyKey") }
            "--store-rdp-credentials" { $mapped.Add("-StoreRdpCredentials") }
            "--open-web" { $mapped.Add("-OpenWeb") }
            "--no-redirect-timer" { $mapped.Add("-NoRedirectTask") }
            "--no-redirect-task" { $mapped.Add("-NoRedirectTask") }
            "--output-dir" { $mapped.Add("-OutputDir") }
            "--desktop-dir" { $mapped.Add("-DesktopDir") }
            default { $mapped.Add($a) }
        }
    }
    if (-not $hasConfig) {
        $mapped.Insert(0, $DefaultConfigPath)
        $mapped.Insert(0, "-ConfigPath")
    }
    return ,$mapped.ToArray()
}

function Invoke-InitCommand {
    param([string[]]$SubArgs)
    $configPath = $DefaultConfigPath
    $dryRun = $false
    $nonInteractive = $false

    for ($i = 0; $i -lt $SubArgs.Count; $i++) {
        switch ($SubArgs[$i]) {
            "--config" { $configPath = $SubArgs[++$i] }
            "-ConfigPath" { $configPath = $SubArgs[++$i] }
            "--dry-run" { $dryRun = $true }
            "-DryRun" { $dryRun = $true }
            "--yes" { $nonInteractive = $true }
            "-Yes" { $nonInteractive = $true }
            "-h" { Write-Host "Usage: remote-computer init [--config <path>] [--yes] [--dry-run]"; return }
            "--help" { Write-Host "Usage: remote-computer init [--config <path>] [--yes] [--dry-run]"; return }
            default { throw "Unknown option for init: $($SubArgs[$i])" }
        }
    }

    $cur = @{
        HOST_ALIAS                 = "main-pc"
        HOST_DISPLAY_NAME          = "MainPC"
        HOST_ADDRESS               = ""
        HOST_TAILSCALE_DNS         = ""
        SSH_USER                   = $env:USERNAME
        SSH_PORT                   = "22"
        SSH_KEY_PATH               = "~/.ssh/id_ed25519"
        SSH_FORWARD_ALIAS          = "main-fwd"
        SSH_LOCAL_FORWARDS         = "4001 8080 8025"
        RDP_ENABLED                = "true"
        RDP_USER                   = $env:USERNAME
        RDP_PORT                   = "3389"
        T3_ENABLED                 = "true"
        T3_LOCAL_ONLY              = "true"
        T3_UP_ARGS                 = "--connect --no-lan --yes"
        REDIRECT_DOMAIN            = ""
        CLOUDFLARE_ACCOUNT_ID      = ""
        CLOUDFLARE_KV_NAMESPACE_ID = ""
        CLOUDFLARE_KV_KEY          = "target_origin"
    }

    if (Test-Path -LiteralPath $configPath) {
        $loaded = Import-RemoteConfig -ConfigPath $configPath
        foreach ($k in $cur.Keys) {
            if ($loaded.ContainsKey($k) -and -not [string]::IsNullOrWhiteSpace($loaded[$k])) {
                $cur[$k] = $loaded[$k]
            }
        }
    }

    if ([string]::IsNullOrWhiteSpace($cur["HOST_ADDRESS"])) {
        $detectedIp = Get-TailscaleIPv4
        $cur["HOST_ADDRESS"] = if (-not [string]::IsNullOrWhiteSpace($detectedIp)) { $detectedIp } else { "100.64.0.10" }
    }
    if ([string]::IsNullOrWhiteSpace($cur["HOST_TAILSCALE_DNS"])) {
        $cur["HOST_TAILSCALE_DNS"] = "my-host.tailnet.ts.net"
    }

    Write-Info "Configuring remote-computer ($configPath)"
    $vAlias = Read-PromptDefault -Label "Host SSH alias" -DefaultValue $cur["HOST_ALIAS"] -NonInteractive:$nonInteractive
    $vDisplay = Read-PromptDefault -Label "Host display name" -DefaultValue $cur["HOST_DISPLAY_NAME"] -NonInteractive:$nonInteractive
    $vAddr = Read-PromptDefault -Label "Host Tailscale IPv4 or MagicDNS" -DefaultValue $cur["HOST_ADDRESS"] -NonInteractive:$nonInteractive
    $vDns = Read-PromptDefault -Label "Host Tailscale MagicDNS (for HTTPS)" -DefaultValue $cur["HOST_TAILSCALE_DNS"] -NonInteractive:$nonInteractive
    $vSshUser = Read-PromptDefault -Label "SSH username on host" -DefaultValue $cur["SSH_USER"] -NonInteractive:$nonInteractive
    $vSshPort = Read-PromptDefault -Label "SSH port" -DefaultValue $cur["SSH_PORT"] -NonInteractive:$nonInteractive
    $vFwdAlias = Read-PromptDefault -Label "SSH port-forward alias (blank to omit)" -DefaultValue $cur["SSH_FORWARD_ALIAS"] -NonInteractive:$nonInteractive
    $vFwdPorts = Read-PromptDefault -Label "SSH local forward ports" -DefaultValue $cur["SSH_LOCAL_FORWARDS"] -NonInteractive:$nonInteractive
    $vRdpEnabled = Read-PromptDefault -Label "Enable Remote Desktop (true/false)" -DefaultValue $cur["RDP_ENABLED"] -NonInteractive:$nonInteractive
    $vRdpUser = Read-PromptDefault -Label "RDP username on host" -DefaultValue $cur["RDP_USER"] -NonInteractive:$nonInteractive
    $vRdpPort = Read-PromptDefault -Label "RDP port" -DefaultValue $cur["RDP_PORT"] -NonInteractive:$nonInteractive
    $vT3Enabled = Read-PromptDefault -Label "Enable T3 Code (true/false)" -DefaultValue $cur["T3_ENABLED"] -NonInteractive:$nonInteractive
    $vT3Args = Read-PromptDefault -Label "T3 Code 't3 up' arguments" -DefaultValue $cur["T3_UP_ARGS"] -NonInteractive:$nonInteractive
    $vRedirect = Read-PromptDefault -Label "Optional Cloudflare redirect domain (blank to skip)" -DefaultValue $cur["REDIRECT_DOMAIN"] -NonInteractive:$nonInteractive
    $vCfAccount = Read-PromptDefault -Label "Optional Cloudflare Account ID (blank to skip)" -DefaultValue $cur["CLOUDFLARE_ACCOUNT_ID"] -NonInteractive:$nonInteractive
    $vCfKv = Read-PromptDefault -Label "Optional Cloudflare KV Namespace ID (blank to skip)" -DefaultValue $cur["CLOUDFLARE_KV_NAMESPACE_ID"] -NonInteractive:$nonInteractive

    if ($dryRun) {
        Write-Dry "Would write $configPath with owner-only ACL (HOST_ALIAS=$vAlias, HOST_ADDRESS=$vAddr)"
        return
    }

    $parent = Split-Path -Parent $configPath
    if (-not [string]::IsNullOrWhiteSpace($parent) -and -not (Test-Path -LiteralPath $parent)) {
        New-Item -ItemType Directory -Path $parent -Force | Out-Null
    }

    $body = @"
# Remote Computer Toolkit Configuration (generated by remote-computer init)
# Never commit this file or store passwords/API tokens here.

HOST_ALIAS="$vAlias"
HOST_DISPLAY_NAME="$vDisplay"
HOST_ADDRESS="$vAddr"
HOST_TAILSCALE_DNS="$vDns"

SSH_USER="$vSshUser"
SSH_PORT="$vSshPort"
SSH_KEY_PATH="$($cur['SSH_KEY_PATH'])"
SSH_FORWARD_ALIAS="$vFwdAlias"
SSH_LOCAL_FORWARDS="$vFwdPorts"
SSH_SERVER_ALIVE_INTERVAL="60"
SSH_SERVER_ALIVE_COUNT_MAX="3"

RDP_ENABLED="$vRdpEnabled"
RDP_PORT="$vRdpPort"
RDP_USER="$vRdpUser"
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

T3_ENABLED="$vT3Enabled"
T3_LOCAL_ONLY="$($cur['T3_LOCAL_ONLY'])"
T3_UP_ARGS="$vT3Args"
T3_TAILSCALE_SERVE_PORT="443"

REDIRECT_DOMAIN="$vRedirect"
CLOUDFLARE_ACCOUNT_ID="$vCfAccount"
CLOUDFLARE_KV_NAMESPACE_ID="$vCfKv"
CLOUDFLARE_KV_KEY="$($cur['CLOUDFLARE_KV_KEY'])"
"@
    Set-Content -LiteralPath $configPath -Value $body -Encoding utf8
    Set-StrictFilePermissions -Path $configPath
    Write-Ok "Wrote $configPath with owner-only permissions (icacls)."
}

function Invoke-PairCommand {
    param([string[]]$SubArgs)
    $configPath = $DefaultConfigPath
    $dryRun = $false
    $extra = New-Object System.Collections.Generic.List[string]

    for ($i = 0; $i -lt $SubArgs.Count; $i++) {
        switch ($SubArgs[$i]) {
            "--config" { $configPath = $SubArgs[++$i] }
            "-ConfigPath" { $configPath = $SubArgs[++$i] }
            "--dry-run" { $dryRun = $true }
            "-DryRun" { $dryRun = $true }
            default { $extra.Add($SubArgs[$i]) }
        }
    }

    $serveArgs = @()
    if (Test-Path -LiteralPath $configPath) {
        $cfg = Import-RemoteConfig -ConfigPath $configPath
        if (-not [string]::IsNullOrWhiteSpace($cfg["CLOUDFLARE_ACCOUNT_ID"]) -and -not [string]::IsNullOrWhiteSpace($cfg["CLOUDFLARE_KV_NAMESPACE_ID"])) {
            Sync-CloudflareRedirect -Config $cfg -Optional -DryRun:$dryRun | Out-Null
        }
        if (-not [string]::IsNullOrWhiteSpace($cfg["T3_TAILSCALE_SERVE_PORT"]) -and $cfg["T3_TAILSCALE_SERVE_PORT"] -ne "443") {
            $serveArgs += @("--tailscale-serve-port", $cfg["T3_TAILSCALE_SERVE_PORT"])
        }
    }

    $allArgs = @("pair", "--tailscale") + $serveArgs + $extra.ToArray()
    if ($dryRun) {
        Write-Dry "t3 $($allArgs -join ' ')"
        return
    }
    if (-not (Get-Command t3 -ErrorAction SilentlyContinue)) {
        throw "t3 CLI not found in PATH."
    }
    & t3 @allArgs
    exit $LASTEXITCODE
}

function Invoke-SyncCommand {
    param([string[]]$SubArgs)
    $configPath = $DefaultConfigPath
    $dryRun = $false
    $force = $false
    $optional = $false

    for ($i = 0; $i -lt $SubArgs.Count; $i++) {
        switch ($SubArgs[$i]) {
            "--config" { $configPath = $SubArgs[++$i] }
            "-ConfigPath" { $configPath = $SubArgs[++$i] }
            "--dry-run" { $dryRun = $true }
            "-DryRun" { $dryRun = $true }
            "--force" { $force = $true }
            "-Force" { $force = $true }
            "--optional" { $optional = $true }
            "-Optional" { $optional = $true }
            default { throw "Unknown option for sync: $($SubArgs[$i])" }
        }
    }

    $cfg = Import-RemoteConfig -ConfigPath $configPath
    $ok = Sync-CloudflareRedirect -Config $cfg -Force:$force -Optional:$optional -DryRun:$dryRun
    if (-not $ok) { exit 1 }
}

function Invoke-RdpCommand {
    param([string[]]$SubArgs)
    $configPath = $DefaultConfigPath
    $dryRun = $false

    for ($i = 0; $i -lt $SubArgs.Count; $i++) {
        switch ($SubArgs[$i]) {
            "--config" { $configPath = $SubArgs[++$i] }
            "-ConfigPath" { $configPath = $SubArgs[++$i] }
            "--dry-run" { $dryRun = $true }
            "-DryRun" { $dryRun = $true }
            default { throw "Unknown option for rdp: $($SubArgs[$i])" }
        }
    }

    $cfg = Import-RemoteConfig -ConfigPath $configPath
    $rdpFile = Join-Path $RepoDir "$($cfg['HOST_DISPLAY_NAME'])-Remote-Desktop.rdp"
    if (-not (Test-Path -LiteralPath $rdpFile)) {
        Write-RdpProfileFile -TargetPath $rdpFile -Config $cfg -DryRun:$dryRun
    }
    if ($dryRun) {
        Write-Dry "mstsc `"$rdpFile`""
        return
    }
    Start-Process -FilePath "mstsc.exe" -ArgumentList "`"$rdpFile`""
}

function Invoke-SshCommand {
    param([string[]]$SubArgs)
    $configPath = $DefaultConfigPath
    $dryRun = $false
    $useForward = $false
    $extra = New-Object System.Collections.Generic.List[string]

    for ($i = 0; $i -lt $SubArgs.Count; $i++) {
        switch ($SubArgs[$i]) {
            "--config" { $configPath = $SubArgs[++$i] }
            "-ConfigPath" { $configPath = $SubArgs[++$i] }
            "--dry-run" { $dryRun = $true }
            "-DryRun" { $dryRun = $true }
            "forward" { $useForward = $true }
            default { $extra.Add($SubArgs[$i]) }
        }
    }

    $cfg = Import-RemoteConfig -ConfigPath $configPath
    $target = if ($useForward) {
        if ([string]::IsNullOrWhiteSpace($cfg["SSH_FORWARD_ALIAS"])) {
            throw "SSH_FORWARD_ALIAS is not set in $configPath."
        }
        $cfg["SSH_FORWARD_ALIAS"]
    } else {
        $cfg["HOST_ALIAS"]
    }

    $sshArgs = @($target) + $extra.ToArray()
    if ($dryRun) {
        Write-Dry "ssh $($sshArgs -join ' ')"
        return
    }
    & ssh @sshArgs
    exit $LASTEXITCODE
}

function Invoke-WebCommand {
    param([string[]]$SubArgs)
    $configPath = $DefaultConfigPath
    $dryRun = $false

    for ($i = 0; $i -lt $SubArgs.Count; $i++) {
        switch ($SubArgs[$i]) {
            "--config" { $configPath = $SubArgs[++$i] }
            "-ConfigPath" { $configPath = $SubArgs[++$i] }
            "--dry-run" { $dryRun = $true }
            "-DryRun" { $dryRun = $true }
            default { throw "Unknown option for web: $($SubArgs[$i])" }
        }
    }

    $cfg = Import-RemoteConfig -ConfigPath $configPath
    $url = Get-T3WebUrl -Config $cfg
    if ([string]::IsNullOrWhiteSpace($url)) {
        throw "No REDIRECT_DOMAIN, HOST_TAILSCALE_DNS, or HOST_ADDRESS configured in $configPath."
    }
    if ($dryRun) {
        Write-Dry "Start-Process `"$url`""
        return
    }
    Start-Process $url
}

function Invoke-CheckCommand {
    param([string[]]$SubArgs)
    $mode = "auto"
    $configPath = $DefaultConfigPath

    for ($i = 0; $i -lt $SubArgs.Count; $i++) {
        switch ($SubArgs[$i]) {
            "--host" { $mode = "host" }
            "-HostMode" { $mode = "host" }
            "--client" { $mode = "client" }
            "-ClientMode" { $mode = "client" }
            "--config" { $configPath = $SubArgs[++$i] }
            "-ConfigPath" { $configPath = $SubArgs[++$i] }
            default { throw "Unknown option for check: $($SubArgs[$i])" }
        }
    }

    if ($mode -eq "auto") {
        $cfg = Import-RemoteConfig -ConfigPath $configPath
        $localIp = Get-TailscaleIPv4
        if (-not [string]::IsNullOrWhiteSpace($localIp) -and $localIp -eq $cfg["HOST_ADDRESS"]) {
            $mode = "host"
        } else {
            $mode = "client"
        }
        Write-Info "Auto-detected check mode: $mode (use --host or --client to override)"
    }

    if ($mode -eq "host") {
        & (Join-Path $RepoDir "setup-host.ps1") -ConfigPath $configPath -Check
    } else {
        & (Join-Path $RepoDir "setup-client.ps1") -ConfigPath $configPath -Check
    }
    exit $LASTEXITCODE
}

function Invoke-UpdateCommand {
    param([string[]]$SubArgs)
    $dryRun = $false
    foreach ($a in $SubArgs) {
        if ($a -eq "--dry-run" -or $a -eq "-DryRun") { $dryRun = $true }
    }
    if (-not (Test-Path -LiteralPath (Join-Path $RepoDir ".git"))) {
        throw "$RepoDir is not a git repository; re-run install.ps1 to update."
    }
    if ($dryRun) {
        Write-Dry "git -C `"$RepoDir`" pull --ff-only"
        return
    }
    & git -C $RepoDir pull --ff-only
    exit $LASTEXITCODE
}

switch ($Command.ToLowerInvariant()) {
    "init" { Invoke-InitCommand -SubArgs $RestArgs }
    "host" {
        $fwd = Convert-ForwardArgs -RawArgs $RestArgs
        & (Join-Path $RepoDir "setup-host.ps1") @fwd
        exit $LASTEXITCODE
    }
    "client" {
        $fwd = Convert-ForwardArgs -RawArgs $RestArgs
        & (Join-Path $RepoDir "setup-client.ps1") @fwd
        exit $LASTEXITCODE
    }
    "pair" { Invoke-PairCommand -SubArgs $RestArgs }
    "sync" { Invoke-SyncCommand -SubArgs $RestArgs }
    "rdp" { Invoke-RdpCommand -SubArgs $RestArgs }
    "ssh" { Invoke-SshCommand -SubArgs $RestArgs }
    "web" { Invoke-WebCommand -SubArgs $RestArgs }
    "check" { Invoke-CheckCommand -SubArgs $RestArgs }
    "harden" {
        $fwd = Convert-ForwardArgs -RawArgs $RestArgs
        & (Join-Path $RepoDir "setup-host.ps1") -Harden @fwd
        exit $LASTEXITCODE
    }
    "update" { Invoke-UpdateCommand -SubArgs $RestArgs }
    "help" { Show-Usage }
    "-h" { Show-Usage }
    "--help" { Show-Usage }
    default {
        Write-Err "Unknown command: $Command"
        Show-Usage
        exit 1
    }
}
