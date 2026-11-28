# sign_windows.ps1 — Authenticode-sign a Windows PE binary or installer.
#
# Mirrors scripts/sign_and_notarize.sh: this is a clean NO-OP unless signing
# credentials are set in the environment, so the release pipeline works both
# with and without a Windows code-signing certificate:
#
#   * WITHOUT credentials  → prints a note and exits 0 (unsigned build ships)
#   * WITH credentials     → locates signtool.exe from Windows SDK, signs with
#                            SHA-256 + RFC 3161 timestamp, and verifies
#
# Required env vars to enable signing (both must be set):
#   LUX_WIN_SIGN_PFX        Path to the .pfx code-signing certificate
#   LUX_WIN_SIGN_PASSWORD   Password protecting the .pfx file
#
# Optional env vars:
#   LUX_WIN_SIGN_TIMESTAMP  RFC 3161 timestamp server URL
#                           (default: http://timestamp.digicert.com)
#   LUX_WIN_SIGN_DESC       Optional signature description (/d)
#   LUX_WIN_SIGN_URL        Optional publisher URL (/du)
#   LUX_WIN_SIGNTOOL        Explicit path to signtool.exe (overrides auto-detect)
#
# Usage:
#   powershell -NoProfile -ExecutionPolicy Bypass -File scripts\sign_windows.ps1 -Target path\to\app.exe
#   powershell -NoProfile -ExecutionPolicy Bypass -File scripts\sign_windows.ps1 path\to\app.exe
#
# Returns 0 on success OR when signing is disabled; non-zero only on a real
# signing/verification failure when credentials ARE present.

param(
    [Parameter(Position = 0)]
    [string]$Target
)

$ErrorActionPreference = "Stop"

if ([string]::IsNullOrWhiteSpace($Target)) {
    Write-Error "usage: sign_windows.ps1 [-Target] <path-to-binary>"
    exit 2
}

# ── Disabled path: no credentials → skip cleanly ──────────────────────────────
$pfxPath = $env:LUX_WIN_SIGN_PFX
$pfxPassword = $env:LUX_WIN_SIGN_PASSWORD

if ([string]::IsNullOrWhiteSpace($pfxPath) -or [string]::IsNullOrWhiteSpace($pfxPassword)) {
    Write-Host "# signing disabled (LUX_WIN_SIGN_PFX / LUX_WIN_SIGN_PASSWORD not set) — shipping unsigned"
    exit 0
}

if (-not (Test-Path -LiteralPath $Target)) {
    Write-Error "sign_windows.ps1: target binary not found: $Target"
    exit 1
}

if (-not (Test-Path -LiteralPath $pfxPath)) {
    Write-Error "sign_windows.ps1: PFX certificate not found: $pfxPath"
    exit 1
}

function Find-SignTool {
    if (-not [string]::IsNullOrWhiteSpace($env:LUX_WIN_SIGNTOOL) -and (Test-Path -LiteralPath $env:LUX_WIN_SIGNTOOL)) {
        return $env:LUX_WIN_SIGNTOOL
    }

    $inPath = Get-Command "signtool.exe" -ErrorAction SilentlyContinue
    if ($inPath -and (Test-Path -LiteralPath $inPath.Source)) {
        return $inPath.Source
    }

    $kitRoots = @(
        "${env:ProgramFiles(x86)}\Windows Kits\10\bin",
        "${env:ProgramFiles}\Windows Kits\10\bin",
        "${env:ProgramFiles(x86)}\Windows Kits\8.1\bin"
    )

    foreach ($arch in @("x64", "x86", "arm64")) {
        $candidates = @()
        foreach ($root in $kitRoots) {
            if (-not (Test-Path -LiteralPath $root)) { continue }
            $versioned = Get-ChildItem -Path $root -Directory -ErrorAction SilentlyContinue |
                Sort-Object Name -Descending
            foreach ($dir in $versioned) {
                $p = Join-Path $dir.FullName (Join-Path $arch "signtool.exe")
                if (Test-Path -LiteralPath $p) {
                    $candidates += $p
                }
            }
            $direct = Join-Path $root (Join-Path $arch "signtool.exe")
            if (Test-Path -LiteralPath $direct) {
                $candidates += $direct
            }
        }
        if ($candidates.Count -gt 0) {
            return $candidates[0]
        }
    }

    $ack = "${env:ProgramFiles(x86)}\Windows Kits\10\App Certification Kit\signtool.exe"
    if (Test-Path -LiteralPath $ack) {
        return $ack
    }

    return $null
}

$signtool = Find-SignTool
if ([string]::IsNullOrWhiteSpace($signtool)) {
    Write-Error "sign_windows.ps1: signtool.exe not found in PATH or Windows Kits SDK. Install the Windows 10/11 SDK Signing Tools or set LUX_WIN_SIGNTOOL."
    exit 1
}

$timestampUrl = $env:LUX_WIN_SIGN_TIMESTAMP
if ([string]::IsNullOrWhiteSpace($timestampUrl)) {
    $timestampUrl = "http://timestamp.digicert.com"
}

Write-Host "# signing $Target via $signtool (SHA-256 + RFC 3161: $timestampUrl)"

$signArgs = @(
    "sign",
    "/fd", "SHA256",
    "/tr", $timestampUrl,
    "/td", "SHA256",
    "/f", $pfxPath,
    "/p", $pfxPassword
)

if (-not [string]::IsNullOrWhiteSpace($env:LUX_WIN_SIGN_DESC)) {
    $signArgs += @("/d", $env:LUX_WIN_SIGN_DESC)
}
if (-not [string]::IsNullOrWhiteSpace($env:LUX_WIN_SIGN_URL)) {
    $signArgs += @("/du", $env:LUX_WIN_SIGN_URL)
}
$signArgs += $Target

& $signtool @signArgs
if ($LASTEXITCODE -ne 0) {
    Write-Error "sign_windows.ps1: signtool sign failed for $Target (exit=$LASTEXITCODE)"
    exit $LASTEXITCODE
}

& $signtool verify /pa $Target
if ($LASTEXITCODE -ne 0) {
    Write-Error "sign_windows.ps1: signtool verify failed for $Target (exit=$LASTEXITCODE)"
    exit $LASTEXITCODE
}

Write-Host "# signed and verified: $Target"
exit 0
