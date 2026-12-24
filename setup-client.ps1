<#
.SYNOPSIS
Configure a Windows client computer to connect to your main computer over Tailscale.

.DESCRIPTION
Automates:
  1. Installing Tailscale (and Git / OpenSSH Client if missing) via winget
  2. Generating an Ed25519 SSH key with owner-only ACLs and updating %USERPROFILE%\.ssh\config
     with hardened SSH options (IdentitiesOnly, ForwardAgent no, modern ciphers/MACs/Kex)
  3. Optionally installing the SSH public key onto the host's ~/.ssh/authorized_keys
  4. Generating a hardened .rdp profile (NLA enforced, unnecessary redirections disabled,
     full-screen multimon, dynamic resolution) on both the Desktop and repository folder
  5. Optionally storing RDP credentials in Windows Credential Manager via cmdkey
  6. Creating a Desktop shortcut to https://<REDIRECT_DOMAIN> (or Tailscale DNS)

.EXAMPLE
.\setup-client.ps1 -DryRun

.EXAMPLE
.\setup-client.ps1 -Check

.EXAMPLE
.\setup-client.ps1 -CopyKey -StoreRdpCredentials
#>
[CmdletBinding()]
param(
    [string]$ConfigPath = (Join-Path $PSScriptRoot "config.env"),
    [string]$OutputDir = $PSScriptRoot,
    [string]$DesktopDir = [Environment]::GetFolderPath("Desktop"),
    [switch]$DryRun,
    [switch]$Check,
    [switch]$SkipInstall,
    [switch]$CopyKey,
    [switch]$StoreRdpCredentials,
    [switch]$OpenWeb
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

. (Join-Path $PSScriptRoot "lib\common.ps1")

$cfg = Import-RemoteConfig -ConfigPath $ConfigPath
if ([string]::IsNullOrWhiteSpace($cfg["HOST_ADDRESS"])) {
    throw "HOST_ADDRESS (or HOST_TAILSCALE_DNS) must be set in $ConfigPath."
}

$keyPath = Expand-HomePath -PathValue $cfg["SSH_KEY_PATH"]
$pubKeyPath = "$keyPath.pub"
$sshConfigPath = Join-Path $env:USERPROFILE ".ssh\config"
$rdpFileName = "$($cfg['HOST_DISPLAY_NAME'])-Remote-Desktop.rdp"
$repoRdpPath = Join-Path $OutputDir $rdpFileName
$desktopRdpPath = if (-not [string]::IsNullOrWhiteSpace($DesktopDir)) { Join-Path $DesktopDir $rdpFileName } else { "" }
$webUrl = Get-T3WebUrl -Config $cfg

function Invoke-ClientChecks {
    Write-Info "Checking Windows client readiness and security posture (config: $ConfigPath)..."

    # 1. File permissions
    Test-StrictFilePermissions -Path $ConfigPath -Label "config file ($ConfigPath)"
    if (Test-Path -LiteralPath $keyPath) {
        Test-StrictFilePermissions -Path $keyPath -Label "SSH private key ($keyPath)"
    }
    if (Test-Path -LiteralPath $sshConfigPath) {
        Test-StrictFilePermissions -Path $sshConfigPath -Label $sshConfigPath
    }

    # 2. Tailscale
    if (Get-Command tailscale -ErrorAction SilentlyContinue) {
        Write-CheckPass "Tailscale CLI installed"
        & tailscale status *> $null
        if ($LASTEXITCODE -eq 0) {
            Write-CheckPass "Tailscale connected"
        } else {
            Write-CheckFail "Tailscale installed but not connected (open Tailscale or run: tailscale up)"
        }
    } else {
        Write-CheckFail "Tailscale is not installed"
    }

    # 3. SSH
    if ((Test-Path -LiteralPath $keyPath) -and (Test-Path -LiteralPath $pubKeyPath)) {
        Write-CheckPass "SSH key pair exists at $keyPath"
    } else {
        Write-CheckFail "SSH key pair missing at $keyPath"
    }

    if ((Test-Path -LiteralPath $sshConfigPath) -and ((Get-Content -LiteralPath $sshConfigPath -Raw) -match "(?m)^Host $([regex]::Escape($cfg['HOST_ALIAS']))\r?$")) {
        Write-CheckPass "$sshConfigPath contains Host $($cfg['HOST_ALIAS'])"
        $sshCfgRaw = Get-Content -LiteralPath $sshConfigPath -Raw
        if (($sshCfgRaw -match "IdentitiesOnly yes") -and ($sshCfgRaw -match "ForwardAgent no")) {
            Write-CheckPass "$sshConfigPath enforces IdentitiesOnly yes and ForwardAgent no"
        } else {
            Write-CheckWarn "$sshConfigPath is missing hardened directives; re-run 'remote-computer client'"
        }
    } else {
        Write-CheckFail "$sshConfigPath is missing Host $($cfg['HOST_ALIAS'])"
    }

    if (Get-Command ssh -ErrorAction SilentlyContinue) {
        & ssh -o BatchMode=yes -o ConnectTimeout=5 $cfg["HOST_ALIAS"] "true" *> $null
        if ($LASTEXITCODE -eq 0) {
            Write-CheckPass "Passwordless SSH to $($cfg['HOST_ALIAS']) works"
        } else {
            Write-CheckWarn "SSH to $($cfg['HOST_ALIAS']) failed non-interactively (run with -CopyKey or verify host is online)"
        }
    } else {
        Write-CheckFail "OpenSSH client (ssh.exe) not found"
    }

    # 4. RDP
    if ($cfg["RDP_ENABLED"] -eq "true") {
        if (Test-Path -LiteralPath $repoRdpPath) {
            $rdpContent = Get-Content -LiteralPath $repoRdpPath -Raw
            if (($rdpContent -match "enablecredsspsupport:i:1") -and ($rdpContent -match "redirectdrives:i:0")) {
                Write-CheckPass "Hardened RDP profile exists (NLA enabled, drives disabled): $repoRdpPath"
            } else {
                Write-CheckWarn "RDP profile at $repoRdpPath is missing hardening directives; re-run 'remote-computer client'"
            }
        } else {
            Write-CheckFail "RDP profile missing: $repoRdpPath"
        }

        if (-not [string]::IsNullOrWhiteSpace($desktopRdpPath) -and (Test-Path -LiteralPath $desktopRdpPath)) {
            Write-CheckPass "Desktop RDP profile exists: $desktopRdpPath"
        } elseif (-not [string]::IsNullOrWhiteSpace($desktopRdpPath)) {
            Write-CheckWarn "Desktop RDP profile missing: $desktopRdpPath"
        }

        $cmdkeyOut = (& cmdkey /list 2>$null | Out-String)
        $targetTerm = "TERMSRV/$($cfg['HOST_ADDRESS'])"
        if ($cmdkeyOut -match [regex]::Escape($targetTerm)) {
            Write-CheckPass "Windows Credential Manager entry present for $targetTerm"
        } else {
            Write-CheckWarn "No Credential Manager entry for $targetTerm (run with -StoreRdpCredentials to save)"
        }
    }

    # 5. Web URL
    if (-not [string]::IsNullOrWhiteSpace($webUrl)) {
        Write-CheckPass "T3 Code URL configured: $webUrl"
    }

    if ($script:CheckFailures -gt 0) {
        Write-Err "Client check completed with $($script:CheckFailures) failure(s)."
        exit 1
    }
    Write-Ok "All critical client checks passed."
    exit 0
}

if ($Check) {
    Invoke-ClientChecks
}

Write-Info "Starting Windows client setup (target: $($cfg['HOST_ALIAS']) -> $($cfg['HOST_ADDRESS']), dry-run: $DryRun)"

Set-StrictFilePermissions -Path $ConfigPath -DryRun:$DryRun

# 1. Install missing dependencies
if (-not $SkipInstall) {
    if (-not (Get-Command tailscale -ErrorAction SilentlyContinue)) {
        Install-WingetPackage -PackageId "Tailscale.Tailscale" -DisplayName "Tailscale" -DryRun:$DryRun | Out-Null
    } else {
        Write-Ok "Tailscale is already installed."
    }

    if (-not (Get-Command git -ErrorAction SilentlyContinue)) {
        Install-WingetPackage -PackageId "Git.Git" -DisplayName "Git" -DryRun:$DryRun | Out-Null
    } else {
        Write-Ok "Git is already installed."
    }

    if (-not (Get-Command ssh -ErrorAction SilentlyContinue)) {
        if ($DryRun) {
            Write-Dry "Add-WindowsCapability -Online -Name OpenSSH.Client~~~~0.0.1.0"
        } elseif (Test-IsAdministrator) {
            Write-Info "Installing Windows OpenSSH Client capability..."
            Add-WindowsCapability -Online -Name "OpenSSH.Client~~~~0.0.1.0" | Out-Null
        } else {
            Write-Warn "OpenSSH Client missing; re-run in an elevated PowerShell or install via Settings > Optional Features."
        }
    } else {
        Write-Ok "OpenSSH Client is already installed."
    }
}

# 2. Generate Ed25519 SSH key if missing
if ((Test-Path -LiteralPath $keyPath) -and (Test-Path -LiteralPath $pubKeyPath)) {
    Set-StrictFilePermissions -Path $keyPath -DryRun:$DryRun
    Write-Ok "SSH key already exists: $keyPath"
} else {
    $sshDir = Split-Path -Parent $keyPath
    if ($DryRun) {
        Write-Dry "Create $sshDir and run: ssh-keygen -t ed25519 -N `"`" -f `"$keyPath`" (with owner-only ACL)"
    } else {
        if (-not (Test-Path -LiteralPath $sshDir)) {
            New-Item -ItemType Directory -Path $sshDir -Force | Out-Null
        }
        $comment = "$($env:USERNAME)@$($env:COMPUTERNAME)"
        & ssh-keygen -t ed25519 -N "" -C $comment -f $keyPath
        if ($LASTEXITCODE -ne 0) {
            throw "ssh-keygen failed with exit code $LASTEXITCODE"
        }
        Set-StrictFilePermissions -Path $keyPath
        Write-Ok "Generated Ed25519 SSH key: $keyPath"
    }
}

# 3. Update %USERPROFILE%\.ssh\config idempotently
Update-SshConfigFile -SshConfigPath $sshConfigPath -Config $cfg -DryRun:$DryRun

# 4. Optionally authorize SSH public key on host
if ($CopyKey) {
    if ($DryRun) {
        Write-Dry "Copy $pubKeyPath into $($cfg['SSH_USER'])@$($cfg['HOST_ADDRESS']):~/.ssh/authorized_keys"
    } else {
        $pubKey = (Get-Content -LiteralPath $pubKeyPath -Raw).Trim()
        $escapedKey = $pubKey.Replace("'", "'""'""'")
        $remoteCmd = "umask 077; mkdir -p ~/.ssh; touch ~/.ssh/authorized_keys; chmod 700 ~/.ssh; chmod 600 ~/.ssh/authorized_keys; grep -qxF '$escapedKey' ~/.ssh/authorized_keys || printf '%s\n' '$escapedKey' >> ~/.ssh/authorized_keys"
        Write-Info "Installing SSH public key on $($cfg['SSH_USER'])@$($cfg['HOST_ADDRESS']) (enter remote password if prompted)..."
        & ssh -p $cfg["SSH_PORT"] "$($cfg['SSH_USER'])@$($cfg['HOST_ADDRESS'])" $remoteCmd
        if ($LASTEXITCODE -eq 0) {
            Write-Ok "SSH public key installed on host."
        } else {
            Write-Warn "Could not install SSH public key automatically (exit code $LASTEXITCODE)."
        }
    }
} else {
    Write-Info "To authorize your SSH key on the host, run: remote-computer client -CopyKey"
}

# 5. Generate .rdp file on Desktop and in repository/output folder
if ($cfg["RDP_ENABLED"] -eq "true") {
    Write-RdpProfileFile -TargetPath $repoRdpPath -Config $cfg -DryRun:$DryRun
    if (-not [string]::IsNullOrWhiteSpace($desktopRdpPath) -and (Test-Path -LiteralPath $DesktopDir)) {
        Write-RdpProfileFile -TargetPath $desktopRdpPath -Config $cfg -DryRun:$DryRun
    }

    # 6. Optionally store RDP credentials in Windows Credential Manager via cmdkey
    if ($StoreRdpCredentials) {
        $targetTerm = "TERMSRV/$($cfg['HOST_ADDRESS'])"
        if ($DryRun) {
            Write-Dry "cmdkey /generic:$targetTerm /user:$($cfg['RDP_USER']) /pass:<hidden>"
        } else {
            $plainPass = $env:RDP_PASSWORD
            if ([string]::IsNullOrWhiteSpace($plainPass)) {
                $securePass = Read-Host "Enter RDP password for $($cfg['RDP_USER'])@$($cfg['HOST_ADDRESS'])" -AsSecureString
                $bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($securePass)
                try {
                    $plainPass = [Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstr)
                } finally {
                    [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr)
                }
            }

            if (-not [string]::IsNullOrWhiteSpace($plainPass)) {
                & cmdkey "/generic:$targetTerm" "/user:$($cfg['RDP_USER'])" "/pass:$plainPass" | Out-Null
                if ($LASTEXITCODE -eq 0) {
                    Write-Ok "Stored RDP credentials in Windows Credential Manager ($targetTerm)"
                } else {
                    Write-Err "cmdkey failed with exit code $LASTEXITCODE"
                }
            } else {
                Write-Warn "Empty password skipped; Credential Manager was not modified."
            }
        }
    } else {
        Write-Info "To save RDP login in Windows Credential Manager, run: remote-computer client -StoreRdpCredentials"
    }
}

# 7. Create Desktop shortcut to T3 Code web URL
if (-not [string]::IsNullOrWhiteSpace($webUrl)) {
    $shortcutName = "$($cfg['HOST_DISPLAY_NAME'])-T3-Code.url"
    $repoShortcut = Join-Path $OutputDir $shortcutName
    Write-UrlShortcutFile -TargetPath $repoShortcut -Url $webUrl -DryRun:$DryRun
    if (-not [string]::IsNullOrWhiteSpace($DesktopDir) -and (Test-Path -LiteralPath $DesktopDir)) {
        $desktopShortcut = Join-Path $DesktopDir $shortcutName
        Write-UrlShortcutFile -TargetPath $desktopShortcut -Url $webUrl -DryRun:$DryRun
    }

    if ($OpenWeb) {
        if ($DryRun) {
            Write-Dry "Start-Process `"$webUrl`""
        } else {
            Start-Process $webUrl
        }
    }
}

Write-Ok "Windows client setup complete."
$forwardHint = if (-not [string]::IsNullOrWhiteSpace($cfg["SSH_FORWARD_ALIAS"])) { " (or remote-computer ssh forward)" } else { "" }
Write-Info "SSH: remote-computer ssh$forwardHint"
if ($cfg["RDP_ENABLED"] -eq "true") {
    Write-Info "RDP: remote-computer rdp (or double-click $rdpFileName on your Desktop)"
}
if (-not [string]::IsNullOrWhiteSpace($webUrl)) {
    Write-Info "T3 Code: remote-computer web ($webUrl)"
}
