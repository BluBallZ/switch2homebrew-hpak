# Builds an hpak (libget "get"-format) repo.json from the Switch2Homebrew catalog.
#
# Source strategy:
#   1. Try the live API  https://switch2homebrew.com/api/store/v1/catalog?sources=1
#      (it sits behind Cloudflare, which sometimes blocks CI runners).
#   2. If that fails, rebuild from the Switch2Homebrew-Store repo data files on
#      raw.githubusercontent.com (same data, no Cloudflare):
#        source/catalog-reviewed.json  (entries + packages)
#        source/catalog-en.json        (English summaries/requirements by id)
#
# Usage:  pwsh build-repo.ps1        (PowerShell 7+ or Windows PowerShell 5.1)
#         $env:S2HB_FORCE_FALLBACK='1' to force the repo-files path (for testing)
# Output: repo.json next to this script. Host it statically; add its base URL in hpak.

$ErrorActionPreference = 'Stop'

$browserUA = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36'
$catalogUrl = 'https://switch2homebrew.com/api/store/v1/catalog?sources=1'
$storeRepo = 'https://raw.githubusercontent.com/coldbreathAI/Switch2Homebrew-Store/main/source'

$catalog = $null
$sourceName = ''

# --- 1) live API attempt -----------------------------------------------------
if (-not $env:S2HB_FORCE_FALLBACK) {
    try {
        $resp = Invoke-WebRequest -Uri $catalogUrl -UseBasicParsing -UserAgent $browserUA -TimeoutSec 45
        $candidate = $resp.Content | ConvertFrom-Json
        if ($candidate.PSObject.Properties.Name -contains 'entries' -and @($candidate.entries).Count -gt 0) {
            $catalog = $candidate
            $sourceName = 'live API (revision ' + $candidate.revision + ')'
        }
        else {
            Write-Host 'live API returned unexpected shape; falling back'
        }
    }
    catch {
        Write-Host ('live API attempt failed: ' + $_.Exception.Message + '; falling back')
    }
}

# --- 2) fallback: store repo data files --------------------------------------
if (-not $catalog) {
    $rev = (Invoke-WebRequest -Uri ($storeRepo + '/catalog-reviewed.json') -UseBasicParsing -UserAgent $browserUA).Content | ConvertFrom-Json
    $en  = (Invoke-WebRequest -Uri ($storeRepo + '/catalog-en.json')       -UseBasicParsing -UserAgent $browserUA).Content | ConvertFrom-Json

    $enMap = @{}
    foreach ($prop in $en.PSObject.Properties) { $enMap[$prop.Name] = $prop.Value }

    $entries = @()
    foreach ($e in $rev.entries) {
        if (-not $e.package) { continue }

        $sum = [string]$e.summary
        $req = [string]$e.requirement
        $src = ''
        if ($e.package.PSObject.Properties.Name -contains 'source' -and $e.package.source) { $src = [string]$e.package.source }

        if ($enMap.ContainsKey($e.id)) {
            $pair = @($enMap[$e.id])
            if ($pair.Count -ge 1 -and $pair[0]) { $sum = [string]$pair[0] }
            if ($pair.Count -ge 2 -and $pair[1]) { $req = [string]$pair[1] }
        }

        $entries += [pscustomobject]@{
            id         = $e.id
            name       = $e.name
            category   = $e.category
            summary    = $sum
            requirement = $req
            source_url = $src
            package    = $e.package
        }
    }
    $catalog = [pscustomobject]@{ revision = $rev.source_revision; entries = $entries }
    $sourceName = 'store repo data (source_revision ' + $rev.source_revision + ')'
}

# --- conversion to hpak libget format ----------------------------------------
$packages = @()
$skipped  = 0
$warnings = @()

foreach ($e in $catalog.entries) {
    $p = $e.package
    if (-not $p) { $skipped++; continue }

    $u = [string]$p.url
    if (-not $u.Trim()) { $skipped++; $warnings += ("no url: " + $e.id); continue }

    $slash = $u.LastIndexOf('/')
    if ($slash -lt 0) { $skipped++; $warnings += ("no filename: " + $e.id); continue }
    $file   = $u.Substring($slash + 1)
    $direct = $u.Substring(0, $slash)
    if (-not $file) { $skipped++; $warnings += ("empty filename: " + $e.id); continue }

    $ver = [string]$p.version
    if ($ver.StartsWith('v') -or $ver.StartsWith('V')) { $ver = $ver.Substring(1) }
    if (-not $ver.Trim()) { $ver = '1.0.0'; $warnings += ("default version: " + $e.id) }

    # Derive author from the GitHub owner, when available.
    $author = ''
    $su = [string]$e.source_url
    if ($su -match 'github\.com/([^/]+)/') { $author = $Matches[1] }

    $desc = [string]$e.summary
    $details = $desc
    $req = [string]$e.requirement
    if ($req -and $req.Trim()) { $details = $details + "`n`nRequirements: " + $req }

    # Install path: for single-file packages use the target's folder; archives are
    # extracted to sdmc:/ by hpak, so no path is needed for them.
    $path = ''
    $lowerFile = $file.ToLower()
    $isArchive = ($lowerFile.EndsWith('.zip') -or $lowerFile.EndsWith('.7z'))
    if (-not $isArchive) {
        $target = [string]$p.target
        if ($target) {
            $ts = $target.LastIndexOf('/')
            if ($ts -ge 0) { $path = $target.Substring(0, $ts + 1) } else { $path = $target }
        }
    }

    $pkg = [ordered]@{
        name           = [string]$e.id
        title          = [string]$e.name
        author         = $author
        description    = $desc
        details        = $details
        category       = [string]$e.category
        url            = $su
        version        = $ver
        file           = $file
        direct_url     = $direct
        source         = $u
        UpdateDateTime = (Get-Date).ToUniversalTime().ToString('dd/MM/yyyy HH:mm')
    }
    if ($p.PSObject.Properties.Name -contains 'sha256' -and $p.sha256) { $pkg['sha256'] = [string]$p.sha256 }
    if ($p.PSObject.Properties.Name -contains 'size'   -and $p.size)   { $pkg['size']   = [int]$p.size }
    if ($path) {
        $pkg['path']         = $path
        $pkg['userDeletion'] = @($path)
    }

    $packages += $pkg
}

$repo = [ordered]@{
    name     = 'Switch2Homebrew'
    packages = $packages
}

$json = $repo | ConvertTo-Json -Depth 10
$outPath = Join-Path $PSScriptRoot 'repo.json'
$utf8NoBom = New-Object System.Text.UTF8Encoding($false)
[System.IO.File]::WriteAllText($outPath, $json, $utf8NoBom)

Write-Host ("Catalog source: " + $sourceName)
Write-Host ("Packages written: " + $packages.Count + " (skipped " + $skipped + ")")
foreach ($w in $warnings) { Write-Host ("  warn: " + $w) }
Write-Host ("Output: " + $outPath)