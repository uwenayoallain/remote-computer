<#
.SYNOPSIS
Configure or harden a Windows machine as your main remote computer over Tailscale.

.DESCRIPTION
Automates:
  1. Installing Tailscale via winget if missing
  2. Installing and enabling Windows OpenSSH Server with Tailscale-only firewall rules (100.64.0.0/10)
  3. Enabling Windows Remote Desktop (RDP) with NLA enforced and Tailscale-only firewall rules (100.64.0.0/10)
  4. Configuring T3 Code background service (`t3 up --connect --no-lan --yes`)
  5. Syncing optional Cloudflare redirect and registering a scheduled task
  6. Security hardening mode (-Harden): SSH key-only + Tailscale bind, Tailscale-only firewall rules,
     strict owner-only file ACLs, and T3 local-only checks

.EXAMPLE
.\setup-host.ps1 -DryRun

.EXAMPLE
.\setup-host.ps1 -Check

.EXAMPLE
.\setup-host.ps1 -Harden -DryRun
#>
[CmdletBinding()]
param(
    [string]$ConfigPath = (Join-Path $PSScriptRoot "config.env"),
    [switch]$DryRun,
    [switch]$Check,
    [switch]$Harden,
    [switch]$ForceKeyOnly,
    [switch]$SkipInstall,
    [switch]$NoRedirectTask
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

. (Join-Path $PSScriptRoot "lib\common.ps1")

$cfg = Import-RemoteConfig -ConfigPath $ConfigPath
$tailscaleCidr = "100.64.0.0/10"

function Set-TailscaleFirewallRules {
    param([switch]$DryRun)

    $sshRuleName = "OpenSSH-Server-In-TCP"
    $rdpRuleName = "RemoteComputer-RDP-Tailscale"

    if ($DryRun) {
        Write-Dry "Ensure inbound firewall rule '$sshRuleName' allows TCP port $($cfg['SSH_PORT']) ONLY from -RemoteAddress $tailscaleCidr"
        if ($cfg["RDP_ENABLED"] -eq "true") {
            Write-Dry "Disable broad 'Remote Desktop' firewall rules and ensure '$rdpRuleName' allows TCP port $($cfg['RDP_PORT']) ONLY from -RemoteAddress $tailscaleCidr"
        }
        return
    }

    $existingSsh = Get-NetFirewallRule -Name $sshRuleName -ErrorAction SilentlyContinue
    if ($existingSsh) {
        Set-NetFirewallRule -Name $sshRuleName -Enabled True -Action Allow | Out-Null
        $existingSsh | Get-NetFirewallAddressFilter | Set-NetFirewallAddressFilter -RemoteAddress $tailscaleCidr | Out-Null
    } else {
        New-NetFirewallRule `
            -Name $sshRuleName `
            -DisplayName "OpenSSH Server (Tailscale only)" `
            -Enabled True `
            -Direction Inbound `
            -Protocol TCP `
            -Action Allow `
            -LocalPort $cfg["SSH_PORT"] `
            -RemoteAddress $tailscaleCidr | Out-Null
    }
    Write-Ok "Restricted OpenSSH firewall rule ($sshRuleName) to $tailscaleCidr"

    if ($cfg["RDP_ENABLED"] -eq "true") {
        # Disable overly broad built-in Remote Desktop rules that accept RemoteAddress Any
        Get-NetFirewallRule -DisplayGroup "Remote Desktop" -ErrorAction SilentlyContinue | Disable-NetFirewallRule | Out-Null

        $existingRdp = Get-NetFirewallRule -Name $rdpRuleName -ErrorAction SilentlyContinue
        if ($existingRdp) {
            Set-NetFirewallRule -Name $rdpRuleName -Enabled True -Action Allow | Out-Null
            $existingRdp | Get-NetFirewallAddressFilter | Set-NetFirewallAddressFilter -RemoteAddress $tailscaleCidr | Out-Null
        } else {
            New-NetFirewallRule `
                -Name $rdpRuleName `
                -DisplayName "Remote Desktop (Tailscale only)" `
                -Enabled True `
                -Direction Inbound `
                -Protocol TCP `
                -Action Allow `
                -LocalPort $cfg["RDP_PORT"] `
                -RemoteAddress $tailscaleCidr | Out-Null
        }
        Write-Ok "Restricted RDP firewall rule ($rdpRuleName) to $tailscaleCidr"
    }
}

function Invoke-SshdHardening {
    param(
        [switch]$ForceKeyOnly,
        [switch]$DryRun
    )

    $sshdConfig = "C:\ProgramData\ssh\sshd_config"
    $keyCandidates = @(
        (Join-Path $env:USERPROFILE ".ssh\authorized_keys"),
        "C:\ProgramData\ssh\administrators_authorized_keys"
    )
    $hasKeys = Test-HasAuthorizedSshKeys -Paths $keyCandidates
    $disablePasswords = $hasKeys -or $ForceKeyOnly

    if (-not $disablePasswords) {
        Write-Warn "No authorized SSH keys found; keeping PasswordAuthentication enabled to avoid lockout. Copy a key first or pass -ForceKeyOnly."
    }

    $tsIp = Get-TailscaleIPv4
    if ([string]::IsNullOrWhiteSpace($tsIp) -and $DryRun) {
        $tsIp = if (-not [string]::IsNullOrWhiteSpace($cfg["HOST_ADDRESS"])) { $cfg["HOST_ADDRESS"] } else { "100.64.0.10" }
    }

    $blockLines = New-Object System.Collections.Generic.List[string]
    $blockLines.Add("# >>> remote-computer hardening >>>")
    if (-not [string]::IsNullOrWhiteSpace($tsIp)) {
        $blockLines.Add("ListenAddress $tsIp")
    }
    $blockLines.Add("PubkeyAuthentication yes")
    if ($disablePasswords) {
        $blockLines.Add("PasswordAuthentication no")
    }
    $blockLines.Add("MaxAuthTries 3")
    $blockLines.Add("AllowAgentForwarding no")
    $blockLines.Add("AllowTcpForwarding local")
    $blockLines.Add("# <<< remote-computer hardening <<<")

    if ($DryRun) {
        Write-Dry "Would harden $sshdConfig with:"
        foreach ($l in $blockLines) {
            Write-Dry "  $l"
        }
        Write-Dry "Validate via sshd.exe -t and restart sshd service"
        return
    }

    if (-not (Test-Path -LiteralPath $sshdConfig)) {
        Write-Warn "$sshdConfig not found; skipping sshd_config hardening."
        return
    }

    $backupPath = "$sshdConfig.remote-computer.bak"
    Copy-Item -LiteralPath $sshdConfig -Destination $backupPath -Force

    $kept = New-Object System.Collections.Generic.List[string]
    $skip = $false
    foreach ($line in (Get-Content -LiteralPath $sshdConfig)) {
        if ($line -eq "# >>> remote-computer hardening >>>") { $skip = $true; continue }
        if ($line -eq "# <<< remote-computer hardening <<<") { $skip = $false; continue }
        if (-not $skip) { $kept.Add($line) }
    }
    $newContent = (($blockLines -join "`r`n") + "`r`n`r`n" + ($kept -join "`r`n") + "`r`n")
    Set-Content -LiteralPath $sshdConfig -Value $newContent -Encoding utf8 -NoNewline

    $sshdExe = (Get-Command sshd.exe -ErrorAction SilentlyContinue)
    if ($sshdExe) {
        & $sshdExe.Source -t
        if ($LASTEXITCODE -ne 0) {
            Copy-Item -LiteralPath $backupPath -Destination $sshdConfig -Force
            Remove-Item -LiteralPath $backupPath -Force -ErrorAction SilentlyContinue
            throw "sshd.exe -t validation failed; restored backup of $sshdConfig"
        }
    }
    Remove-Item -LiteralPath $backupPath -Force -ErrorAction SilentlyContinue
    Restart-Service -Name sshd -ErrorAction SilentlyContinue
    Write-Ok "Hardened $sshdConfig and reloaded sshd."
}

function Invoke-FilePermissionHardening {
    param([switch]$DryRun)
    Set-StrictFilePermissions -Path $ConfigPath -DryRun:$DryRun
    $authKeys = Join-Path $env:USERPROFILE ".ssh\authorized_keys"
    if (Test-Path -LiteralPath $authKeys) {
        Set-StrictFilePermissions -Path $authKeys -DryRun:$DryRun
    }
    $sshCfg = Join-Path $env:USERPROFILE ".ssh\config"
    if (Test-Path -LiteralPath $sshCfg) {
        Set-StrictFilePermissions -Path $sshCfg -DryRun:$DryRun
    }
    $cfToken = Join-Path $env:USERPROFILE ".config\remote-computer\cloudflare.token"
    if (Test-Path -LiteralPath $cfToken) {
        Set-StrictFilePermissions -Path $cfToken -DryRun:$DryRun
    }
}

function Test-T3LocalOnlyPosture {
    if ($cfg["T3_ENABLED"] -ne "true" -or $cfg["T3_LOCAL_ONLY"] -ne "true") {
        return
    }
    if (" $($cfg['T3_UP_ARGS']) " -match '\s--lan\s') {
        Write-CheckWarn "T3_LOCAL_ONLY=true but T3_UP_ARGS contains --lan; prefer '--connect --no-lan --yes'"
    } else {
        Write-CheckPass "T3_UP_ARGS keeps T3 Code off LAN ($($cfg['T3_UP_ARGS']))"
    }
    try {
        $listeners = Get-NetTCPConnection -LocalPort 3773 -State Listen -ErrorAction SilentlyContinue | Where-Object {
            $_.LocalAddress -ne "127.0.0.1" -and $_.LocalAddress -ne "::1"
        }
        if ($listeners) {
            Write-CheckWarn "Port 3773 is listening on non-loopback address; run: t3 up --connect --no-lan --yes"
        } else {
            Write-CheckPass "Port 3773 is not exposed on non-loopback interfaces"
        }
    } catch {
        # Best-effort check
    }
}

function Invoke-HostChecks {
    Write-Info "Checking Windows host readiness and security posture (config: $ConfigPath)..."

    # 1. Tailscale
    if (Get-Command tailscale -ErrorAction SilentlyContinue) {
        Write-CheckPass "Tailscale CLI installed"
        & tailscale status *> $null
        if ($LASTEXITCODE -eq 0) {
            Write-CheckPass "Tailscale connected"
        } else {
            Write-CheckFail "Tailscale installed but not connected"
        }
    } else {
        Write-CheckFail "Tailscale is not installed"
    }

    # 2. OpenSSH Server & hardening
    $sshd = Get-Service -Name sshd -ErrorAction SilentlyContinue
    if ($sshd -and $sshd.Status -eq "Running") {
        Write-CheckPass "OpenSSH Server service (sshd) is running"
    } else {
        Write-CheckFail "OpenSSH Server service (sshd) is not running"
    }

    $sshdConfig = "C:\ProgramData\ssh\sshd_config"
    if (Test-Path -LiteralPath $sshdConfig) {
        $sshdText = Get-Content -LiteralPath $sshdConfig -Raw
        if ($sshdText -match '(?m)^\s*PasswordAuthentication\s+no\b') {
            Write-CheckPass "OpenSSH PasswordAuthentication is disabled"
        } else {
            Write-CheckWarn "OpenSSH PasswordAuthentication is not set to no; run 'remote-computer harden'"
        }
    }

    # 3. Windows Firewall posture
    try {
        $profiles = Get-NetFirewallProfile -ErrorAction SilentlyContinue
        $disabledProfiles = $profiles | Where-Object { -not $_.Enabled }
        if ($disabledProfiles) {
            Write-CheckWarn "Windows Firewall is disabled on profile(s): $(($disabledProfiles.Name) -join ', ')"
        } elseif ($profiles) {
            Write-CheckPass "Windows Firewall is enabled on all profiles"
        }

        $sshRule = Get-NetFirewallRule -Name "OpenSSH-Server-In-TCP" -ErrorAction SilentlyContinue
        if ($sshRule) {
            $addr = ($sshRule | Get-NetFirewallAddressFilter).RemoteAddress
            if ($addr -contains $tailscaleCidr -and -not ($addr -contains "Any")) {
                Write-CheckPass "OpenSSH firewall rule is restricted to $tailscaleCidr"
            } else {
                Write-CheckFail "OpenSSH firewall rule allows broad addresses ($($addr -join ',')); run 'remote-computer harden'"
            }
        }
    } catch {
        Write-CheckWarn "Could not inspect Windows Firewall rules"
    }

    # 4. Remote Desktop (RDP)
    if ($cfg["RDP_ENABLED"] -eq "true") {
        $tsKey = "HKLM:\System\CurrentControlSet\Control\Terminal Server"
        $nlaKey = "HKLM:\System\CurrentControlSet\Control\Terminal Server\WinStations\RDP-Tcp"
        $deny = (Get-ItemProperty -Path $tsKey -Name "fDenyTSConnections" -ErrorAction SilentlyContinue).fDenyTSConnections
        $nla = (Get-ItemProperty -Path $nlaKey -Name "UserAuthentication" -ErrorAction SilentlyContinue).UserAuthentication
        if ($deny -eq 0) {
            Write-CheckPass "Windows Remote Desktop is enabled (fDenyTSConnections=0)"
        } else {
            Write-CheckFail "Windows Remote Desktop is disabled (fDenyTSConnections=$deny)"
        }
        if ($nla -eq 1) {
            Write-CheckPass "RDP Network Level Authentication (NLA) is enforced"
        } else {
            Write-CheckFail "RDP NLA is not enforced (UserAuthentication=$nla)"
        }
    }

    # 5. T3 Code
    if ($cfg["T3_ENABLED"] -eq "true") {
        if (Get-Command t3 -ErrorAction SilentlyContinue) {
            Write-CheckPass "t3 CLI installed"
            & t3 status --json *> $null
            if ($LASTEXITCODE -eq 0) {
                Write-CheckPass "t3 status succeeded"
            } else {
                Write-CheckWarn "t3 background service status could not be verified (run: t3 up --connect --no-lan --yes)"
            }
        } else {
            Write-CheckFail "t3 CLI is not installed"
        }
        Test-T3LocalOnlyPosture
    }

    # 6. Strict file permissions
    Test-StrictFilePermissions -Path $ConfigPath -Label "config file ($ConfigPath)"
    $authKeys = Join-Path $env:USERPROFILE ".ssh\authorized_keys"
    if (Test-Path -LiteralPath $authKeys) {
        Test-StrictFilePermissions -Path $authKeys -Label $authKeys
    }

    if ($script:CheckFailures -gt 0) {
        Write-Err "Host check completed with $($script:CheckFailures) failure(s)."
        exit 1
    }
    Write-Ok "All critical Windows host checks passed."
    exit 0
}

if ($Check) {
    Invoke-HostChecks
}

if ($Harden) {
    Write-Info "Running Windows host security hardening (dry-run: $DryRun)..."
    if (-not $DryRun -and -not (Test-IsAdministrator)) {
        Write-Warn "Not running as Administrator. Firewall and sshd_config hardening requires an elevated PowerShell."
    }
    Invoke-FilePermissionHardening -DryRun:$DryRun
    Set-TailscaleFirewallRules -DryRun:$DryRun
    Invoke-SshdHardening -ForceKeyOnly:$ForceKeyOnly -DryRun:$DryRun
    Test-T3LocalOnlyPosture
    Write-Ok "Windows host security hardening complete."
    exit 0
}

Write-Info "Starting Windows host setup (alias: $($cfg['HOST_ALIAS']), dry-run: $DryRun)"

if (-not $DryRun -and -not (Test-IsAdministrator)) {
    Write-Warn "Not running as Administrator. Enabling OpenSSH Server, RDP registry keys, and firewall rules requires an elevated PowerShell."
}

Set-StrictFilePermissions -Path $ConfigPath -DryRun:$DryRun

# 1. Install Tailscale if missing
if (-not $SkipInstall) {
    if (-not (Get-Command tailscale -ErrorAction SilentlyContinue)) {
        Install-WingetPackage -PackageId "Tailscale.Tailscale" -DisplayName "Tailscale" -DryRun:$DryRun | Out-Null
    } else {
        Write-Ok "Tailscale is already installed."
    }
}

# 2. Enable OpenSSH Server and prepare authorized_keys
Write-Info "Configuring OpenSSH Server..."
if ($DryRun) {
    Write-Dry "Add-WindowsCapability -Online -Name OpenSSH.Server~~~~0.0.1.0"
    Write-Dry "Set-Service -Name sshd -StartupType Automatic; Start-Service sshd"
} else {
    $cap = Get-WindowsCapability -Online -Name "OpenSSH.Server~~~~0.0.1.0" -ErrorAction SilentlyContinue
    if ($cap -and $cap.State -ne "Installed") {
        Add-WindowsCapability -Online -Name "OpenSSH.Server~~~~0.0.1.0" | Out-Null
    }
    Set-Service -Name sshd -StartupType Automatic
    Start-Service sshd
    Write-Ok "OpenSSH Server enabled and running."
}

$sshDir = Join-Path $env:USERPROFILE ".ssh"
$authKeys = Join-Path $sshDir "authorized_keys"
if ($DryRun) {
    Write-Dry "Ensure $authKeys exists with owner-only permissions"
} else {
    if (-not (Test-Path -LiteralPath $sshDir)) {
        New-Item -ItemType Directory -Path $sshDir -Force | Out-Null
    }
    if (-not (Test-Path -LiteralPath $authKeys)) {
        New-Item -ItemType File -Path $authKeys -Force | Out-Null
    }
    Set-StrictFilePermissions -Path $authKeys
    Write-Ok "Prepared $authKeys (note: Windows Administrator accounts also check C:\ProgramData\ssh\administrators_authorized_keys)"
}

# 3. Enable Windows Remote Desktop (RDP) with NLA enforced
if ($cfg["RDP_ENABLED"] -eq "true") {
    Write-Info "Configuring Windows Remote Desktop (RDP with NLA)..."
    if ($DryRun) {
        Write-Dry "Set fDenyTSConnections=0 and UserAuthentication=1 (NLA)"
    } else {
        Set-ItemProperty -Path "HKLM:\System\CurrentControlSet\Control\Terminal Server" -Name "fDenyTSConnections" -Value 0
        Set-ItemProperty -Path "HKLM:\System\CurrentControlSet\Control\Terminal Server\WinStations\RDP-Tcp" -Name "UserAuthentication" -Value 1
        Write-Ok "Windows Remote Desktop enabled with NLA enforced."
    }
}

# Enforce Tailscale-only firewall rules (never RemoteAddress Any)
Set-TailscaleFirewallRules -DryRun:$DryRun

# 4. Configure T3 Code background service
if ($cfg["T3_ENABLED"] -eq "true") {
    Write-Info "Configuring T3 Code background service..."
    $t3Args = @()
    if (-not [string]::IsNullOrWhiteSpace($cfg["T3_UP_ARGS"])) {
        $t3Args = ($cfg["T3_UP_ARGS"] -split '\s+' | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
    }
    if ($DryRun) {
        Write-Dry "t3 up $($t3Args -join ' ')"
    } elseif (Get-Command t3 -ErrorAction SilentlyContinue) {
        & t3 up @t3Args
        Write-Ok "T3 Code background service configured."
    } else {
        Write-Warn "t3 CLI not found. Install T3 Code first, then re-run 'remote-computer host'."
    }
}

# 5. Optional Cloudflare redirect sync + Windows Scheduled Task
if (-not [string]::IsNullOrWhiteSpace($cfg["CLOUDFLARE_ACCOUNT_ID"]) -and -not [string]::IsNullOrWhiteSpace($cfg["CLOUDFLARE_KV_NAMESPACE_ID"])) {
    Sync-CloudflareRedirect -Config $cfg -Optional -DryRun:$DryRun | Out-Null

    if (-not $NoRedirectTask) {
        $taskName = "RemoteComputerRedirectSync"
        $syncCmd = "& { . '$PSScriptRoot\lib\common.ps1'; `$c = Import-RemoteConfig -ConfigPath '$ConfigPath'; Sync-CloudflareRedirect -Config `$c -Optional }"
        if ($DryRun) {
            Write-Dry "Register-ScheduledTask -TaskName '$taskName' running every 5 minutes"
        } else {
            $action = New-ScheduledTaskAction -Execute "powershell.exe" -Argument "-NoProfile -WindowStyle Hidden -Command `"$syncCmd`""
            $trigger = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(1) -RepetitionInterval (New-TimeSpan -Minutes 5)
            $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable
            Register-ScheduledTask -TaskName $taskName -Action $action -Trigger $trigger -Settings $settings -Force | Out-Null
            Write-Ok "Registered scheduled task: $taskName (runs every 5 minutes)"
        }
    }
}

Write-Ok "Windows host setup complete."
Write-Info "Recommended next step: run 'remote-computer harden' after authorizing your client SSH key."
if ($cfg["T3_ENABLED"] -eq "true") {
    Write-Info "To pair a client device: remote-computer pair"
}
