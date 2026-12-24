<#
.SYNOPSIS
Install, update, or uninstall the remote-computer CLI on Windows.

.DESCRIPTION
Clones (via git) or downloads (via GitHub zip archive) the repository into
$env:USERPROFILE\.remote-computer and adds its bin folder to the User PATH.

.EXAMPLE
irm https://raw.githubusercontent.com/uwenayoallain/remote-computer/main/install.ps1 | iex

.EXAMPLE
.\install.ps1 -DryRun

.EXAMPLE
.\install.ps1 -Uninstall
#>
[CmdletBinding()]
param(
    [string]$InstallDir = $(if ($env:REMOTE_COMPUTER_HOME) { $env:REMOTE_COMPUTER_HOME } else { Join-Path $env:USERPROFILE ".remote-computer" }),
    [string]$Ref = "main",
    [string]$RepoUrl = $(if ($env:REMOTE_COMPUTER_REPO_URL) { $env:REMOTE_COMPUTER_REPO_URL } else { "https://github.com/uwenayoallain/remote-computer.git" }),
    [switch]$Uninstall,
    [switch]$DryRun
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

function Write-Info { param([string]$m) Write-Host "[info] $m" }
function Write-Ok   { param([string]$m) Write-Host "[ok]   $m" -ForegroundColor Green }
function Write-Warn { param([string]$m) Write-Host "[warn] $m" -ForegroundColor Yellow }
function Write-Dry  { param([string]$m) Write-Host "[dry-run] $m" -ForegroundColor Cyan }

$BinDir = Join-Path $InstallDir "bin"

function Update-UserPath {
    param(
        [string]$Entry,
        [switch]$Remove,
        [switch]$DryRun
    )
    $current = [Environment]::GetEnvironmentVariable("Path", "User")
    $parts = @()
    if (-not [string]::IsNullOrWhiteSpace($current)) {
        $parts = $current.Split(";") | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }
    }
    $normEntry = $Entry.TrimEnd("\")
    $filtered = @($parts | Where-Object { $_.TrimEnd("\") -ine $normEntry })

    if ($Remove) {
        if ($filtered.Count -eq $parts.Count) {
            Write-Info "$Entry was not in User PATH."
            return
        }
        $newPath = ($filtered -join ";")
        if ($DryRun) {
            Write-Dry "Remove $Entry from User PATH"
            return
        }
        [Environment]::SetEnvironmentVariable("Path", $newPath, "User")
        Write-Ok "Removed $Entry from User PATH."
    } else {
        if ($filtered.Count -lt $parts.Count) {
            Write-Ok "$Entry is already in User PATH."
            return
        }
        $newPath = if ($parts.Count -gt 0) { ($parts + $Entry) -join ";" } else { $Entry }
        if ($DryRun) {
            Write-Dry "Add $Entry to User PATH"
            return
        }
        [Environment]::SetEnvironmentVariable("Path", $newPath, "User")
        if ($env:Path -notlike "*$normEntry*") {
            $env:Path = "$Entry;$env:Path"
        }
        Write-Ok "Added $Entry to User PATH."
    }
}

if ($Uninstall) {
    Write-Info "Uninstalling remote-computer from $InstallDir..."
    Update-UserPath -Entry $BinDir -Remove -DryRun:$DryRun
    if ($DryRun) {
        Write-Dry "Remove install directory $InstallDir (if present)"
        exit 0
    }
    if (Test-Path -LiteralPath $InstallDir) {
        Remove-Item -LiteralPath $InstallDir -Recurse -Force
        Write-Ok "Removed $InstallDir"
    }
    Write-Ok "Uninstalled remote-computer."
    exit 0
}

Write-Info "Installing remote-computer (ref: $Ref) into $InstallDir"

$hasGit = [bool](Get-Command git -ErrorAction SilentlyContinue)

if ($DryRun) {
    if ($hasGit) {
        if (Test-Path -LiteralPath (Join-Path $InstallDir ".git")) {
            Write-Dry "git -C `"$InstallDir`" fetch --tags origin && checkout/pull $Ref"
        } else {
            Write-Dry "git clone `"$RepoUrl`" `"$InstallDir`" (ref: $Ref)"
        }
    } else {
        Write-Dry "Download zip archive for ref '$Ref' and extract into `"$InstallDir`""
    }
    Update-UserPath -Entry $BinDir -DryRun
    exit 0
}

if ($hasGit) {
    if (Test-Path -LiteralPath (Join-Path $InstallDir ".git")) {
        Write-Info "Updating existing git checkout..."
        & git -C $InstallDir fetch --tags origin
        & git -C $InstallDir checkout $Ref
        & git -C $InstallDir pull --ff-only origin $Ref 2>$null
    } else {
        if (Test-Path -LiteralPath $InstallDir) {
            throw "$InstallDir already exists and is not a git repository. Remove it or pass -InstallDir."
        }
        & git clone --branch $Ref $RepoUrl $InstallDir
        if ($LASTEXITCODE -ne 0) {
            & git clone $RepoUrl $InstallDir
            & git -C $InstallDir checkout $Ref
        }
    }
} else {
    $baseRepo = ($RepoUrl -replace '\.git$', '')
    $zipUrl = "$baseRepo/archive/$Ref.zip"
    $tmpZip = Join-Path $env:TEMP "remote-computer-$Ref.zip"
    $tmpExtract = Join-Path $env:TEMP "remote-computer-extract-$([guid]::NewGuid().ToString('N'))"
    try {
        Write-Info "git not found; downloading archive $zipUrl..."
        Invoke-WebRequest -Uri $zipUrl -OutFile $tmpZip -UseBasicParsing
        Expand-Archive -Path $tmpZip -DestinationPath $tmpExtract -Force
        $extractedRoot = Get-ChildItem -LiteralPath $tmpExtract -Directory | Select-Object -First 1
        if (-not $extractedRoot) {
            throw "Unexpected archive layout in $zipUrl"
        }
        if (Test-Path -LiteralPath $InstallDir) {
            $existingConfig = Join-Path $InstallDir "config.env"
            $savedConfig = $null
            if (Test-Path -LiteralPath $existingConfig) {
                $savedConfig = Get-Content -LiteralPath $existingConfig -Raw
            }
            Remove-Item -LiteralPath $InstallDir -Recurse -Force
            Move-Item -LiteralPath $extractedRoot.FullName -Destination $InstallDir
            if ($null -ne $savedConfig) {
                Set-Content -LiteralPath (Join-Path $InstallDir "config.env") -Value $savedConfig -Encoding utf8 -NoNewline
            }
        } else {
            Move-Item -LiteralPath $extractedRoot.FullName -Destination $InstallDir
        }
    } finally {
        Remove-Item -LiteralPath $tmpZip -Force -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath $tmpExtract -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Update-UserPath -Entry $BinDir

Write-Ok "Installation complete."
Write-Info "Restart your terminal (or use this session) and run:"
Write-Info "  1. remote-computer init"
Write-Info "  2. On main computer: remote-computer host && remote-computer harden"
Write-Info "  3. On client device: remote-computer client -CopyKey -StoreRdpCredentials"
