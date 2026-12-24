# Shared helper functions for remote-computer PowerShell scripts.

$script:CheckFailures = 0

function Write-Info {
    param([string]$Message)
    Write-Host "[info] $Message"
}

function Write-Ok {
    param([string]$Message)
    Write-Host "[ok]   $Message" -ForegroundColor Green
}

function Write-Warn {
    param([string]$Message)
    Write-Host "[warn] $Message" -ForegroundColor Yellow
}

function Write-Err {
    param([string]$Message)
    Write-Host "[err]  $Message" -ForegroundColor Red
}

function Write-Dry {
    param([string]$Message)
    Write-Host "[dry-run] $Message" -ForegroundColor Cyan
}

function Write-CheckPass {
    param([string]$Message)
    Write-Host "[PASS] $Message" -ForegroundColor Green
}

function Write-CheckWarn {
    param([string]$Message)
    Write-Host "[WARN] $Message" -ForegroundColor Yellow
}

function Write-CheckFail {
    param([string]$Message)
    Write-Host "[FAIL] $Message" -ForegroundColor Red
    $script:CheckFailures++
}

function Test-IsAdministrator {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object Security.Principal.WindowsPrincipal($identity)
    return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Expand-HomePath {
    param([string]$PathValue)
    if ($PathValue -eq "~") {
        return $env:USERPROFILE
    }
    if ($PathValue.StartsWith("~/") -or $PathValue.StartsWith("~\")) {
        $rel = $PathValue.Substring(2).Replace("/", "\")
        return Join-Path $env:USERPROFILE $rel
    }
    return $PathValue
}

function Set-StrictFilePermissions {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [switch]$DryRun
    )
    if (-not (Test-Path -LiteralPath $Path)) {
        return
    }
    $owner = [Security.Principal.WindowsIdentity]::GetCurrent().Name
    if ($DryRun) {
        Write-Dry "icacls `"$Path`" /inheritance:r /grant:r `"${owner}:(F)`""
        return
    }
    & icacls $Path /inheritance:r /grant:r "${owner}:(F)" | Out-Null
    if ($LASTEXITCODE -ne 0) {
        Write-Warn "icacls failed to restrict permissions on $Path"
    }
}

function Test-StrictFilePermissions {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [string]$Label = $Path
    )
    if (-not (Test-Path -LiteralPath $Path)) {
        return
    }
    try {
        $acl = Get-Acl -LiteralPath $Path
        $broad = $acl.Access | Where-Object {
            $_.AccessControlType -eq "Allow" -and
            ($_.IdentityReference.Value -match '^(Everyone|BUILTIN\\Users|NT AUTHORITY\\Authenticated Users)$')
        }
        if ($broad) {
            Write-CheckFail "Permissions on $Label allow broad local access. Run: icacls `"$Path`" /inheritance:r /grant:r `"$($env:USERNAME):(F)`""
        } else {
            Write-CheckPass "Permissions on $Label are restricted to owner/system"
        }
    } catch {
        Write-CheckWarn "Could not inspect ACL on $Label"
    }
}

function Test-HasAuthorizedSshKeys {
    param([string[]]$Paths)
    foreach ($p in $Paths) {
        if (-not [string]::IsNullOrWhiteSpace($p) -and (Test-Path -LiteralPath $p)) {
            $lines = Get-Content -LiteralPath $p -ErrorAction SilentlyContinue | Where-Object {
                -not [string]::IsNullOrWhiteSpace($_) -and -not $_.TrimStart().StartsWith("#")
            }
            if ($lines -and $lines.Count -gt 0) {
                return $true
            }
        }
    }
    return $false
}

function Get-TailscaleIPv4 {
    if (Get-Command tailscale -ErrorAction SilentlyContinue) {
        try {
            $ip = (& tailscale ip -4 2>$null | Select-Object -First 1)
            if ($ip) { return $ip.Trim() }
        } catch {
            return ""
        }
    }
    return ""
}

function Import-RemoteConfig {
    param([Parameter(Mandatory = $true)][string]$ConfigPath)

    $cfg = @{
        HOST_ALIAS                 = "main-pc"
        HOST_DISPLAY_NAME          = "MainPC"
        HOST_ADDRESS               = ""
        HOST_TAILSCALE_DNS         = ""

        SSH_USER                   = $env:USERNAME
        SSH_PORT                   = "22"
        SSH_KEY_PATH               = "~/.ssh/id_ed25519"
        SSH_FORWARD_ALIAS          = ""
        SSH_LOCAL_FORWARDS         = "4001 8080 8025"
        SSH_SERVER_ALIVE_INTERVAL  = "60"
        SSH_SERVER_ALIVE_COUNT_MAX = "3"

        RDP_ENABLED                = "true"
        RDP_PORT                   = "3389"
        RDP_USER                   = ""
        RDP_SCREEN_MODE            = "2"
        RDP_MULTIMON               = "1"
        RDP_DYNAMIC_RESOLUTION     = "1"
        RDP_WIDTH                  = "1600"
        RDP_HEIGHT                 = "900"
        RDP_VIEW_ONLY              = "false"
        RDP_ENABLE_NLA             = "1"
        RDP_AUTH_LEVEL             = "0"
        RDP_AUDIO_MODE             = "0"
        RDP_AUDIO_CAPTURE          = "1"
        RDP_REDIRECT_CLIPBOARD     = "1"

        T3_ENABLED                 = "true"
        T3_LOCAL_ONLY              = "true"
        T3_UP_ARGS                 = "--connect --no-lan --yes"
        T3_TAILSCALE_SERVE_PORT    = "443"

        REDIRECT_DOMAIN            = ""
        CLOUDFLARE_ACCOUNT_ID      = ""
        CLOUDFLARE_KV_NAMESPACE_ID = ""
        CLOUDFLARE_KV_KEY          = "target_origin"
    }

    if (-not (Test-Path -LiteralPath $ConfigPath)) {
        throw "Config file not found: $ConfigPath. Run 'remote-computer init' or copy config.example.env to config.env first."
    }

    foreach ($rawLine in (Get-Content -LiteralPath $ConfigPath)) {
        $line = $rawLine.Trim()
        if ([string]::IsNullOrWhiteSpace($line) -or $line.StartsWith("#")) {
            continue
        }
        $idx = $line.IndexOf("=")
        if ($idx -lt 1) {
            continue
        }
        $key = $line.Substring(0, $idx).Trim()
        $val = $line.Substring($idx + 1).Trim()
        if ($val.Length -ge 2) {
            if (($val.StartsWith('"') -and $val.EndsWith('"')) -or ($val.StartsWith("'") -and $val.EndsWith("'"))) {
                $val = $val.Substring(1, $val.Length - 2)
            }
        }
        if ($cfg.ContainsKey($key)) {
            $cfg[$key] = $val
        }
    }

    if ([string]::IsNullOrWhiteSpace($cfg["RDP_USER"])) {
        $cfg["RDP_USER"] = $cfg["SSH_USER"]
    }
    if ([string]::IsNullOrWhiteSpace($cfg["HOST_DISPLAY_NAME"])) {
        $cfg["HOST_DISPLAY_NAME"] = $cfg["HOST_ALIAS"]
    }
    if ([string]::IsNullOrWhiteSpace($cfg["HOST_ADDRESS"]) -and -not [string]::IsNullOrWhiteSpace($cfg["HOST_TAILSCALE_DNS"])) {
        $cfg["HOST_ADDRESS"] = $cfg["HOST_TAILSCALE_DNS"]
    }
    if ($cfg["RDP_ENABLE_NLA"] -ne "1") {
        Write-Warn "RDP_ENABLE_NLA is '$($cfg['RDP_ENABLE_NLA'])'; enforcing NLA (1) for security."
        $cfg["RDP_ENABLE_NLA"] = "1"
    }

    return $cfg
}

function Get-T3WebUrl {
    param([hashtable]$Config)
    if (-not [string]::IsNullOrWhiteSpace($Config["REDIRECT_DOMAIN"])) {
        $d = $Config["REDIRECT_DOMAIN"] -replace '^https?://', ''
        return "https://$d"
    }
    if (-not [string]::IsNullOrWhiteSpace($Config["HOST_TAILSCALE_DNS"])) {
        $d = $Config["HOST_TAILSCALE_DNS"] -replace '^https?://', ''
        return "https://$d"
    }
    if (-not [string]::IsNullOrWhiteSpace($Config["HOST_ADDRESS"])) {
        return "https://$($Config['HOST_ADDRESS'])"
    }
    return ""
}

function Format-LocalForward {
    param([string]$Spec)
    $parts = $Spec.Split(":")
    if ($parts.Count -ge 3) {
        $rest = ($parts[1..($parts.Count - 1)] -join ":")
        return "$($parts[0]) $rest"
    }
    if ($parts.Count -eq 2) {
        return "$($parts[0]) localhost:$($parts[1])"
    }
    return "$Spec localhost:$Spec"
}

function Get-SshConfigBlock {
    param([hashtable]$Config)
    $lines = New-Object System.Collections.Generic.List[string]
    $lines.Add("# >>> remote-computer managed block >>>")
    $lines.Add("Host $($Config['HOST_ALIAS'])")
    $lines.Add("    HostName $($Config['HOST_ADDRESS'])")
    $lines.Add("    User $($Config['SSH_USER'])")
    if (-not [string]::IsNullOrWhiteSpace($Config["SSH_PORT"]) -and $Config["SSH_PORT"] -ne "22") {
        $lines.Add("    Port $($Config['SSH_PORT'])")
    }
    $lines.Add("    IdentityFile $($Config['SSH_KEY_PATH'])")
    $lines.Add("    IdentitiesOnly yes")
    $lines.Add("    ForwardAgent no")
    $lines.Add("    StrictHostKeyChecking accept-new")
    $lines.Add("    HashKnownHosts yes")
    $lines.Add("    Ciphers chacha20-poly1305@openssh.com,aes256-gcm@openssh.com,aes128-gcm@openssh.com")
    $lines.Add("    MACs hmac-sha2-512-etm@openssh.com,hmac-sha2-256-etm@openssh.com")
    $lines.Add("    KexAlgorithms curve25519-sha256,curve25519-sha256@libssh.org,diffie-hellman-group16-sha512,diffie-hellman-group18-sha512")
    $lines.Add("    ServerAliveInterval $($Config['SSH_SERVER_ALIVE_INTERVAL'])")
    $lines.Add("    ServerAliveCountMax $($Config['SSH_SERVER_ALIVE_COUNT_MAX'])")

    if (-not [string]::IsNullOrWhiteSpace($Config["SSH_FORWARD_ALIAS"])) {
        $lines.Add("")
        $lines.Add("Host $($Config['SSH_FORWARD_ALIAS'])")
        $lines.Add("    HostName $($Config['HOST_ADDRESS'])")
        $lines.Add("    User $($Config['SSH_USER'])")
        if (-not [string]::IsNullOrWhiteSpace($Config["SSH_PORT"]) -and $Config["SSH_PORT"] -ne "22") {
            $lines.Add("    Port $($Config['SSH_PORT'])")
        }
        $lines.Add("    IdentityFile $($Config['SSH_KEY_PATH'])")
        $lines.Add("    IdentitiesOnly yes")
        $lines.Add("    ForwardAgent no")
        $lines.Add("    StrictHostKeyChecking accept-new")
        $lines.Add("    HashKnownHosts yes")
        $lines.Add("    Ciphers chacha20-poly1305@openssh.com,aes256-gcm@openssh.com,aes128-gcm@openssh.com")
        $lines.Add("    MACs hmac-sha2-512-etm@openssh.com,hmac-sha2-256-etm@openssh.com")
        $lines.Add("    KexAlgorithms curve25519-sha256,curve25519-sha256@libssh.org,diffie-hellman-group16-sha512,diffie-hellman-group18-sha512")
        $forwards = $Config["SSH_LOCAL_FORWARDS"] -split '\s+' | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }
        foreach ($spec in $forwards) {
            $formatted = Format-LocalForward -Spec $spec
            $lines.Add("    LocalForward $formatted")
        }
        $lines.Add("    ServerAliveInterval $($Config['SSH_SERVER_ALIVE_INTERVAL'])")
        $lines.Add("    ServerAliveCountMax $($Config['SSH_SERVER_ALIVE_COUNT_MAX'])")
    }

    $lines.Add("# <<< remote-computer managed block <<<")
    return ($lines -join "`r`n")
}

function Update-SshConfigFile {
    param(
        [Parameter(Mandatory = $true)][string]$SshConfigPath,
        [Parameter(Mandatory = $true)][hashtable]$Config,
        [switch]$DryRun
    )

    if ($DryRun) {
        Write-Dry "Would update managed SSH config block in $SshConfigPath (Host $($Config['HOST_ALIAS']))"
        return
    }

    $sshDir = Split-Path -Parent $SshConfigPath
    if (-not (Test-Path -LiteralPath $sshDir)) {
        New-Item -ItemType Directory -Path $sshDir -Force | Out-Null
    }

    $startMarker = "# >>> remote-computer managed block >>>"
    $endMarker = "# <<< remote-computer managed block <<<"
    $kept = New-Object System.Collections.Generic.List[string]

    if (Test-Path -LiteralPath $SshConfigPath) {
        $skip = $false
        foreach ($line in (Get-Content -LiteralPath $SshConfigPath)) {
            if ($line -eq $startMarker) {
                $skip = $true
                continue
            }
            if ($line -eq $endMarker) {
                $skip = $false
                continue
            }
            if (-not $skip) {
                $kept.Add($line)
            }
        }
    }

    while ($kept.Count -gt 0 -and [string]::IsNullOrWhiteSpace($kept[$kept.Count - 1])) {
        $kept.RemoveAt($kept.Count - 1)
    }

    $block = Get-SshConfigBlock -Config $Config
    if ($kept.Count -gt 0) {
        $content = ($kept -join "`r`n") + "`r`n`r`n" + $block + "`r`n"
    } else {
        $content = $block + "`r`n"
    }

    Set-Content -LiteralPath $SshConfigPath -Value $content -Encoding ascii -NoNewline
    Set-StrictFilePermissions -Path $SshConfigPath
    Write-Ok "Updated SSH config: $SshConfigPath"
}

function Get-RdpProfileContent {
    param([hashtable]$Config)
    $lines = @(
        "full address:s:$($Config['HOST_ADDRESS']):$($Config['RDP_PORT'])"
        "username:s:$($Config['RDP_USER'])"
        "screen mode id:i:$($Config['RDP_SCREEN_MODE'])"
        "use multimon:i:$($Config['RDP_MULTIMON'])"
        "dynamic resolution:i:$($Config['RDP_DYNAMIC_RESOLUTION'])"
        "desktopwidth:i:$($Config['RDP_WIDTH'])"
        "desktopheight:i:$($Config['RDP_HEIGHT'])"
        "session bpp:i:32"
        "audiomode:i:$($Config['RDP_AUDIO_MODE'])"
        "audiocapturemode:i:$($Config['RDP_AUDIO_CAPTURE'])"
        "redirectclipboard:i:$($Config['RDP_REDIRECT_CLIPBOARD'])"
        "redirectdrives:i:0"
        "drivestoredirect:s:"
        "redirectprinters:i:0"
        "redirectcomports:i:0"
        "redirectsmartcards:i:0"
        "redirectposdevices:i:0"
        "redirectwebauthn:i:0"
        "authentication level:i:$($Config['RDP_AUTH_LEVEL'])"
        "enablecredsspsupport:i:1"
    )
    return ($lines -join "`r`n") + "`r`n"
}

function Write-RdpProfileFile {
    param(
        [Parameter(Mandatory = $true)][string]$TargetPath,
        [Parameter(Mandatory = $true)][hashtable]$Config,
        [switch]$DryRun
    )

    if ($DryRun) {
        Write-Dry "Would write RDP profile to $TargetPath"
        return
    }

    $parent = Split-Path -Parent $TargetPath
    if (-not [string]::IsNullOrWhiteSpace($parent) -and -not (Test-Path -LiteralPath $parent)) {
        New-Item -ItemType Directory -Path $parent -Force | Out-Null
    }
    $content = Get-RdpProfileContent -Config $Config
    Set-Content -LiteralPath $TargetPath -Value $content -Encoding ascii -NoNewline
    Write-Ok "Wrote RDP profile: $TargetPath"
}

function Write-UrlShortcutFile {
    param(
        [Parameter(Mandatory = $true)][string]$TargetPath,
        [Parameter(Mandatory = $true)][string]$Url,
        [switch]$DryRun
    )

    if ($DryRun) {
        Write-Dry "Would write web shortcut $TargetPath -> $Url"
        return
    }

    $parent = Split-Path -Parent $TargetPath
    if (-not [string]::IsNullOrWhiteSpace($parent) -and -not (Test-Path -LiteralPath $parent)) {
        New-Item -ItemType Directory -Path $parent -Force | Out-Null
    }
    $body = "[InternetShortcut]`r`nURL=$Url`r`n"
    Set-Content -LiteralPath $TargetPath -Value $body -Encoding ascii -NoNewline
    Write-Ok "Wrote web shortcut: $TargetPath -> $Url"
}

function Install-WingetPackage {
    param(
        [Parameter(Mandatory = $true)][string]$PackageId,
        [Parameter(Mandatory = $true)][string]$DisplayName,
        [switch]$DryRun
    )

    if ($DryRun) {
        Write-Dry "winget install --id $PackageId --exact --accept-package-agreements --accept-source-agreements"
        return $true
    }

    if (-not (Get-Command winget -ErrorAction SilentlyContinue)) {
        Write-Warn "winget is not available; please install $DisplayName ($PackageId) manually."
        return $false
    }

    Write-Info "Installing $DisplayName via winget ($PackageId)..."
    & winget install --id $PackageId --exact --accept-package-agreements --accept-source-agreements
    return ($LASTEXITCODE -eq 0)
}

function Get-CloudflareToken {
    if (-not [string]::IsNullOrWhiteSpace($env:CLOUDFLARE_API_TOKEN)) {
        return $env:CLOUDFLARE_API_TOKEN.Trim()
    }

    $tokenFile = Join-Path $env:USERPROFILE ".config\remote-computer\cloudflare.token"
    if (Test-Path -LiteralPath $tokenFile) {
        $fileToken = (Get-Content -LiteralPath $tokenFile -Raw).Trim()
        if (-not [string]::IsNullOrWhiteSpace($fileToken)) {
            return $fileToken
        }
    }

    $wranglerCfg = Join-Path $env:USERPROFILE ".config\.wrangler\config\default.toml"
    if (Test-Path -LiteralPath $wranglerCfg) {
        $raw = Get-Content -LiteralPath $wranglerCfg -Raw
        if ($raw -match 'oauth_token\s*=\s*"([^"]+)"') {
            return $Matches[1]
        }
    }

    return ""
}

function Sync-CloudflareRedirect {
    param(
        [Parameter(Mandatory = $true)][hashtable]$Config,
        [switch]$Force,
        [switch]$Optional,
        [switch]$DryRun
    )

    if ([string]::IsNullOrWhiteSpace($Config["CLOUDFLARE_ACCOUNT_ID"]) -or [string]::IsNullOrWhiteSpace($Config["CLOUDFLARE_KV_NAMESPACE_ID"])) {
        if ($Optional) {
            Write-Info "Cloudflare redirect IDs not configured; skipping redirect sync."
            return $true
        }
        Write-Err "CLOUDFLARE_ACCOUNT_ID and CLOUDFLARE_KV_NAMESPACE_ID must be set in config.env."
        return $false
    }

    $origin = ""
    if (Get-Command tailscale -ErrorAction SilentlyContinue) {
        try {
            $serveRaw = & tailscale serve status --json 2>$null
            if ($serveRaw) {
                $serveObj = $serveRaw | ConvertFrom-Json
                if ($serveObj.Web) {
                    foreach ($prop in $serveObj.Web.PSObject.Properties) {
                        $hostOnly = ($prop.Name.Split(":")[0]).TrimEnd(".")
                        if ($hostOnly.EndsWith(".ts.net")) {
                            $origin = "https://$hostOnly"
                            break
                        }
                    }
                }
            }
        } catch {
            # Fallback to tailscale status below
        }

        if ([string]::IsNullOrWhiteSpace($origin)) {
            try {
                $statusRaw = & tailscale status --json 2>$null
                if ($statusRaw) {
                    $statusObj = $statusRaw | ConvertFrom-Json
                    $dns = ($statusObj.Self.DNSName).TrimEnd(".")
                    if (-not [string]::IsNullOrWhiteSpace($dns)) {
                        $origin = "https://$dns"
                    }
                }
            } catch {
                # Handled below
            }
        }
    }

    if ([string]::IsNullOrWhiteSpace($origin) -and $DryRun -and -not [string]::IsNullOrWhiteSpace($Config["HOST_TAILSCALE_DNS"])) {
        $d = $Config["HOST_TAILSCALE_DNS"] -replace '^https?://', ''
        $origin = "https://$d"
    }

    if ([string]::IsNullOrWhiteSpace($origin)) {
        Write-Warn "Could not determine Tailscale HTTPS origin for Cloudflare redirect sync."
        return $false
    }

    $stateDir = Join-Path $env:LOCALAPPDATA "remote-computer"
    $stateFile = Join-Path $stateDir "last-redirect-origin.txt"
    $kvKey = if ([string]::IsNullOrWhiteSpace($Config["CLOUDFLARE_KV_KEY"])) { "target_origin" } else { $Config["CLOUDFLARE_KV_KEY"] }

    if (-not $Force -and (Test-Path -LiteralPath $stateFile)) {
        $lastOrigin = (Get-Content -LiteralPath $stateFile -Raw).Trim()
        if ($lastOrigin -eq $origin) {
            Write-Ok "Cloudflare redirect already synced -> $origin"
            return $true
        }
    }

    if ($DryRun) {
        Write-Dry "Would PUT $origin to Cloudflare KV (account=$($Config['CLOUDFLARE_ACCOUNT_ID']), namespace=$($Config['CLOUDFLARE_KV_NAMESPACE_ID']), key=$kvKey)"
        return $true
    }

    $token = Get-CloudflareToken
    if ([string]::IsNullOrWhiteSpace($token)) {
        Write-Warn "Missing CLOUDFLARE_API_TOKEN, ~/.config/remote-computer/cloudflare.token, and Wrangler OAuth config; skipping Cloudflare KV update."
        return $false
    }

    $url = "https://api.cloudflare.com/client/v4/accounts/$($Config['CLOUDFLARE_ACCOUNT_ID'])/storage/kv/namespaces/$($Config['CLOUDFLARE_KV_NAMESPACE_ID'])/values/$kvKey"
    try {
        $headers = @{
            Authorization  = "Bearer $token"
            "Content-Type" = "text/plain; charset=utf-8"
        }
        Invoke-RestMethod -Method Put -Uri $url -Headers $headers -Body $origin | Out-Null
        if (-not (Test-Path -LiteralPath $stateDir)) {
            New-Item -ItemType Directory -Path $stateDir -Force | Out-Null
        }
        Set-Content -LiteralPath $stateFile -Value $origin -Encoding ascii -NoNewline
        Write-Ok "Synced $($Config['REDIRECT_DOMAIN']) -> $origin"
        return $true
    } catch {
        Write-Err "Cloudflare KV update failed: $($_.Exception.Message)"
        return $false
    }
}
