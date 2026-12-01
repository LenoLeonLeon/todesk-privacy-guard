<#
.SYNOPSIS
    Build the release zip for ToDesk Privacy Guard.

.DESCRIPTION
    Stages a clean package tree in a temporary folder, writes a VERSION.txt with
    a SHA256 manifest, compresses it, then re-extracts the zip and verifies every
    hash. Nothing outside -OutputDir is written.

    Package layout (this is what makes install\*.cmd work - they resolve
    "<package root>\tools" from %~dp0 at run time, so tools\ must sit next to
    the three .cmd files, NOT inside install\):

        ToDesk-Privacy-<version>\
            install.cmd / uninstall.cmd / status.cmd   (the three .cmd files,
                                                        copied verbatim from install\)
            README.md
            README.en.md
            LICENSE
            VERSION.txt        (version + build time + SHA256 of every other file)
            tools\             (the nine production scripts, copied verbatim)

    The three .cmd files keep their Chinese file names; their CONTENT is pure
    ASCII and CRLF on purpose (cmd.exe parses a .cmd in the OEM code page).
    They are copied byte-for-byte - this script never rewrites them.

.PARAMETER Version
    Version string used for the folder and zip names. "v1.0.0" and "1.0.0"
    both produce ToDesk-Privacy-v1.0.0.

.PARAMETER OutputDir
    Where the zip is written. Defaults to <repo>\dist. Created if missing.

.PARAMETER KeepStaging
    Keep the staging folder for inspection instead of deleting it.

.EXAMPLE
    pwsh -File scripts/build-package.ps1 -Version v1.0.0

.EXAMPLE
    pwsh -File scripts/build-package.ps1 -Version v1.0.0 -OutputDir dist -KeepStaging
#>
[CmdletBinding()]
param(
    [string]$Version = 'v1.0.0',
    [string]$OutputDir = '',
    [switch]$KeepStaging
)

$ErrorActionPreference = 'Stop'

# ---- paths ----------------------------------------------------------------
$repoRoot = Split-Path -Parent $PSScriptRoot
if ([string]::IsNullOrWhiteSpace($OutputDir)) { $OutputDir = Join-Path $repoRoot 'dist' }

$toolsDir   = Join-Path $repoRoot 'tools'
$installDir = Join-Path $repoRoot 'install'

if (-not (Test-Path -LiteralPath $toolsDir))   { throw "tools directory not found: $toolsDir" }
if (-not (Test-Path -LiteralPath $installDir)) { throw "install directory not found: $installDir" }

# ---- normalise the version into a folder name ------------------------------
$plain = $Version.Trim()
if ($plain.StartsWith('refs/tags/')) { $plain = $plain.Substring(10) }
if (-not $plain.StartsWith('v'))     { $plain = "v$plain" }
if ($plain -notmatch '^v\d+\.\d+\.\d+([-.][0-9A-Za-z.\-]+)?$') {
    throw "unexpected version '$Version' - expected something like v1.0.0"
}
$packageName = "ToDesk-Privacy-$plain"

# ---- the nine production scripts: exactly these, nothing else --------------
$scriptNames = @(
    'todesk-privacy.ps1',
    'sessiondetect.ps1',
    'inputlock.ps1',
    'watchdog.ps1',
    'overlay.ps1',
    'install.ps1',
    'run-guard.cmd',
    'check-clean.ps1',
    'emergency-unlock.ps1'
)

# ---- the three cmd entry points: discovered, never hard-coded --------------
# Their file names are Chinese (install / uninstall / status); this script stays
# pure ASCII on purpose, so it globs them instead of spelling them out, and
# fails loudly if the count is not the expected three.
$cmdFiles = @(Get-ChildItem -LiteralPath $installDir -Filter '*.cmd' -File | Sort-Object Name)
if ($cmdFiles.Count -ne 3) {
    throw "expected exactly 3 .cmd entry points in $installDir, found $($cmdFiles.Count)"
}
$cmdNames = @($cmdFiles | ForEach-Object { $_.Name })

Write-Host "[build] repo root   : $repoRoot"
Write-Host "[build] version     : $plain"
Write-Host "[build] package     : $packageName"
Write-Host "[build] output dir  : $OutputDir"

# ---- staging --------------------------------------------------------------
$staging = Join-Path $env:TEMP ("tdpg-build-" + [guid]::NewGuid().ToString('N').Substring(0, 8))
$packageRoot = Join-Path $staging $packageName
$packageTools = Join-Path $packageRoot 'tools'
New-Item -ItemType Directory -Path $packageTools -Force | Out-Null

try {
    # 1) production scripts, byte-for-byte
    foreach ($n in $scriptNames) {
        $src = Join-Path $toolsDir $n
        if (-not (Test-Path -LiteralPath $src)) { throw "missing production script: $src" }
        Copy-Item -LiteralPath $src -Destination (Join-Path $packageTools $n)
    }

    # 2) the three .cmd entry points, byte-for-byte, into the PACKAGE ROOT
    foreach ($n in $cmdNames) {
        $src = Join-Path $installDir $n
        if (-not (Test-Path -LiteralPath $src)) { throw "missing entry point: $src" }
        Copy-Item -LiteralPath $src -Destination (Join-Path $packageRoot $n)
    }

    # 3) docs that travel with the package
    foreach ($n in @('README.md', 'README.en.md', 'LICENSE')) {
        $src = Join-Path $repoRoot $n
        if (Test-Path -LiteralPath $src) { Copy-Item -LiteralPath $src -Destination (Join-Path $packageRoot $n) }
    }

    # 4) VERSION.txt + SHA256 manifest over everything else in the package
    $files = @(Get-ChildItem -LiteralPath $packageRoot -Recurse -File | Sort-Object FullName)
    $manifest = [System.Collections.Generic.List[string]]::new()
    foreach ($f in $files) {
        # Path-agnostic: never rely on Substring over the staging root. On some hosts
        # (e.g. GitHub runners whose TEMP lives on D:\a\_temp) the provider can hand
        # back FullName strings whose prefix length does not match $packageRoot.Length,
        # which silently truncates the manifest path (observed: "0.0\tools\...") and
        # makes every later hash check fail. GetRelativePath has no such assumption.
        $rel = [System.IO.Path]::GetRelativePath($packageRoot, $f.FullName)
        $hash = (Get-FileHash -LiteralPath $f.FullName -Algorithm SHA256).Hash
        $manifest.Add(('{0} {1,9}  {2}' -f $hash, $f.Length, $rel))
    }

    $lines = [System.Collections.Generic.List[string]]::new()
    $lines.Add('ToDesk Privacy Guard')
    $lines.Add(('Version      : {0}' -f $plain.TrimStart('v')))
    $lines.Add(('Build time   : {0}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss zzz')))
    $lines.Add(('Package root : {0}\' -f $packageName))
    $lines.Add('')
    $lines.Add('SHA256 manifest (verify with:  Get-FileHash -Algorithm SHA256 <file>)')
    $lines.Add(('-' * 75))
    foreach ($m in $manifest) { $lines.Add($m) }
    $lines.Add(('-' * 75))
    $lines.Add(('Files: {0}  (VERSION.txt itself is not listed)' -f $manifest.Count))
    $lines.Add('')
    $lines.Add('Development-time artifacts are deliberately NOT shipped: probe/analyze/')
    $lines.Add('inspect/acceptance scripts, *.log, *.pid, session-baseline.json,')
    $lines.Add('todesk-privacy.expected.json and device-state.json. The last two are')
    $lines.Add('per-machine learning results; shipping them would pin a wrong device set')
    $lines.Add('on the target computer.')

    $versionTxt = Join-Path $packageRoot 'VERSION.txt'
    $utf8Bom = New-Object System.Text.UTF8Encoding($true)
    [System.IO.File]::WriteAllText($versionTxt, ($lines -join "`r`n"), $utf8Bom)

    # 5) compress
    if (-not (Test-Path -LiteralPath $OutputDir)) { New-Item -ItemType Directory -Path $OutputDir -Force | Out-Null }
    $zipPath = Join-Path $OutputDir "$packageName.zip"
    if (Test-Path -LiteralPath $zipPath) { Remove-Item -LiteralPath $zipPath -Force }
    Compress-Archive -Path $packageRoot -DestinationPath $zipPath -CompressionLevel Optimal
    $zipSize = (Get-Item -LiteralPath $zipPath).Length
    Write-Host "[build] zip written : $zipPath  ($zipSize bytes)"

    # 6) verify: re-extract and check every manifest hash
    $verifyDir = Join-Path $env:TEMP ("tdpg-verify-" + [guid]::NewGuid().ToString('N').Substring(0, 8))
    Expand-Archive -LiteralPath $zipPath -DestinationPath $verifyDir -Force
    $extracted = @(Get-ChildItem -LiteralPath $verifyDir -Recurse -File)
    Write-Host "[build] verify: extracted $($extracted.Count) files"

    $checked = 0
    $bad = 0
    foreach ($l in [System.IO.File]::ReadAllLines((Join-Path $verifyDir "$packageName\VERSION.txt"))) {
        if ($l -match '^([0-9A-F]{64})\s+\d+\s+(.+)$') {
            $expect = $Matches[1]
            $rel    = $Matches[2].Trim()
            # defensive: drop a leading "<packageName>\" if the manifest ever carries it
            if ($rel -like "$packageName\*") { $rel = $rel.Substring($packageName.Length + 1) }
            $p      = Join-Path (Join-Path $verifyDir $packageName) ($rel -replace '/', '\')
            if (Test-Path -LiteralPath $p) {
                $checked++
                $actual = (Get-FileHash -LiteralPath $p -Algorithm SHA256).Hash
                if ($actual -ne $expect) {
                    $bad++
                    Write-Host "[build] HASH MISMATCH: $rel" -ForegroundColor Red
                    Write-Host "        expect=$expect" -ForegroundColor Red
                    Write-Host "        actual=$actual" -ForegroundColor Red
                }
            }
            else {
                $bad++
                if ($bad -le 3) {
                    Write-Host "[build] first failing manifest line : $l" -ForegroundColor Yellow
                    Write-Host "[build] resolved path               : $p" -ForegroundColor Yellow
                    Write-Host "[build] verify root                 : $verifyDir\$packageName" -ForegroundColor Yellow
                }
                Write-Host "[build] MISSING: $rel" -ForegroundColor Red
            }
        }
    }
    Remove-Item -LiteralPath $verifyDir -Recurse -Force -ErrorAction SilentlyContinue

    Write-Host "[build] hashes checked=$checked  mismatches=$bad"
    if ($bad -ne 0) { throw "package verification FAILED ($bad problems)" }
    if ($checked -lt ($scriptNames.Count + $cmdNames.Count)) {
        throw "package verification found only $checked hashes - package is incomplete"
    }

    Write-Host "[build] PACKAGE VERIFY: OK"
    Write-Host "[build] RESULT: OK $zipPath ($zipSize bytes)"
}
finally {
    if ($KeepStaging) {
        Write-Host "[build] staging kept: $staging"
    }
    else {
        Remove-Item -LiteralPath $staging -Recurse -Force -ErrorAction SilentlyContinue
    }
}

exit 0
