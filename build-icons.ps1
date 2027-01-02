# build-icons.ps1 — generate icons.zip for hpak from the packages in repo.json.
#
# For every package hpak resolves an icon image, downscales it to <=256px PNG and
# stores it as "<package-name>/icon.png" inside icons.zip at the repo root. hpak
# downloads "<repo-base>/icons.zip" on refresh and extracts each "<name>/icon.*"
# entry into its per-package cache, so icons appear automatically in the store UI.
#
# Icon source priority (first hit wins):
#   1. Latest GitHub release asset named icon.png / icon.jpg / icon.jpeg
#   2. Repo file: icon.*, metadata/icon.*, switch/icon.*, pkg/libnx/icon.*,
#      src/icon.*, data/icon.*, assets/icon.*, nx/icon.*, app/icon.*
#   3. Any shallow "*icon.*" image, then "cover.*", then a root-level image
#   4. Fallback: an icon.* inside a small (<20MB) release ZIP asset
#
# Requires curl.exe. A GitHub token reduces API rate limits; read from
# $env:GH_TOKEN or $env:GITHUB_TOKEN (the Actions GITHUB_TOKEN works).

param(
    [string]$RepoDir = $PSScriptRoot,
    [int]$MaxSize = 256
)

$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Drawing
Add-Type -AssemblyName System.IO.Compression.FileSystem
Add-Type -AssemblyName System.IO.Compression

$token = $env:GH_TOKEN
if (-not $token) { $token = $env:GITHUB_TOKEN }

function Invoke-GH($url) {
    # One retry after a short pause: the GitHub Actions runner frequently hits
    # transient rate limits (403) on back-to-back API calls, and a silent null
    # here would drop an icon that a retry would recover. GitHub error bodies
    # carry a "message" property; success payloads here (release arrays / tree
    # objects) never do, so "message" is treated as a retryable failure.
    for ($attempt = 0; $attempt -lt 2; $attempt++) {
        if ($attempt -gt 0) { Start-Sleep -Seconds 4 }
        if ($token) { $json = curl.exe -s -m 30 -H ('Authorization: Bearer ' + $token) $url }
        else        { $json = curl.exe -s -m 30 $url }
        if (-not $json) { continue }
        try { $obj = $json | ConvertFrom-Json } catch { continue }
        if ($null -eq $obj) { continue }
        if ($obj -is [System.Array]) { return $obj }
        if ($obj.PSObject.Properties.Name -notcontains 'message') { return $obj }
    }
    return $null
}

function Download-To($url, $dest) {
    curl.exe -s -L -m 90 -o $dest $url | Out-Null
    return ((Test-Path $dest) -and ((Get-Item $dest).Length -gt 0))
}

function Resize-ToPng($srcPath, $destPath, $max) {
    $img = $null
    try {
        $img = [System.Drawing.Image]::FromFile($srcPath)
        $w = $img.Width; $h = $img.Height
        if ($w -le 0 -or $h -le 0) { return $false }
        $ratio = [Math]::Min($max / $w, $max / $h)
        if ($ratio -gt 1) { $ratio = 1 }
        $nw = [int][Math]::Max(1, [Math]::Round($w * $ratio))
        $nh = [int][Math]::Max(1, [Math]::Round($h * $ratio))
        $bmp = New-Object System.Drawing.Bitmap $nw, $nh
        $gfx = [System.Drawing.Graphics]::FromImage($bmp)
        $gfx.InterpolationMode = [System.Drawing.Drawing2D.InterpolationMode]::HighQualityBicubic
        $gfx.SmoothingMode    = [System.Drawing.Drawing2D.SmoothingMode]::HighQuality
        $gfx.PixelOffsetMode  = [System.Drawing.Drawing2D.PixelOffsetMode]::HighQuality
        $gfx.DrawImage($img, 0, 0, $nw, $nh)
        $gfx.Dispose()
        $bmp.Save($destPath, [System.Drawing.Imaging.ImageFormat]::Png)
        $bmp.Dispose()
        return $true
    } catch { return $false }
    finally { if ($img) { $img.Dispose() } }
}

function Resolve-Icon($pkg, $cache) {
    $m = [regex]::Match([string]$pkg.url, 'github\.com/([^/]+)/([^/]+)')
    if (-not $m.Success) { return $null }
    $owner = $m.Groups[1].Value
    $repo  = $m.Groups[2].Value

    # 1) latest release asset named icon.* — prefer the release metadata cached
    # by build-repo.ps1 (source/gh-releases-cache.json) to save API calls, and
    # only query the releases API for repos it did not resolve.
    $rel = $null
    $cacheKey = $owner + '/' + $repo
    if ($cache -and $cache.PSObject.Properties.Name -contains $cacheKey) {
        $cv = $cache.PSObject.Properties[$cacheKey].Value
        if ($cv -and @($cv.assets).Count -gt 0) {
            $norm = @($cv.assets | ForEach-Object {
                [pscustomobject]@{ name = [string]$_.n; size = [long]$_.s; browser_download_url = [string]$_.url }
            })
            $rel = @([pscustomobject]@{ assets = $norm })
        }
    }
    if (-not $rel) {
        $rel = Invoke-GH ('https://api.github.com/repos/' + $owner + '/' + $repo + '/releases?per_page=1')
    }
    $smallZip = $null
    if ($rel -and @($rel).Count -gt 0) {
        $assets = @($rel[0].assets)
        foreach ($an in @('icon.png','icon.jpg','icon.jpeg')) {
            $hit = @($assets | Where-Object { $_.name -eq $an })
            if ($hit.Count -gt 0) {
                return @{ url = $hit[0].browser_download_url; from = 'release-asset' }
            }
        }
        $zips = @($assets | Where-Object { $_.name -match '(?i)\.zip$' -and $_.size -lt 20MB })
        if ($zips.Count -gt 0) { $smallZip = ($zips | Sort-Object { $_.size } | Select-Object -First 1) }
    }

    # 2) repo tree icon paths
    $tree = Invoke-GH ('https://api.github.com/repos/' + $owner + '/' + $repo + '/git/trees/HEAD?recursive=1')
    if ($tree -and $tree.tree) {
        $imgs = @($tree.tree | Where-Object { $_.type -eq 'blob' -and $_.path -match '(?i)\.(png|jpe?g)$' } | ForEach-Object { $_.path })
        foreach ($pref in @('icon','metadata/icon','switch/icon','pkg/libnx/icon','src/icon','data/icon','assets/icon','nx/icon','app/icon')) {
            foreach ($ext in @('png','jpg','jpeg')) {
                $cand = $pref + '.' + $ext
                if ($imgs -contains $cand) {
                    return @{ url = ('https://raw.githubusercontent.com/' + $owner + '/' + $repo + '/HEAD/' + $cand); from = 'repo' }
                }
            }
        }
        $ai = @($imgs | Where-Object { $_ -match '(?i)(^|/)icon\.(png|jpe?g)$' })
        if ($ai.Count -gt 0) { $p = ($ai | Sort-Object { $_.Split('/').Count } | Select-Object -First 1); return @{ url = ('https://raw.githubusercontent.com/' + $owner + '/' + $repo + '/HEAD/' + $p); from = 'repo' } }
        $il = @($imgs | Where-Object { $_ -match '(?i)icon\.(png|jpe?g)$' })
        if ($il.Count -gt 0) { $p = ($il | Sort-Object { $_.Split('/').Count } | Select-Object -First 1); return @{ url = ('https://raw.githubusercontent.com/' + $owner + '/' + $repo + '/HEAD/' + $p); from = 'repo' } }
        $cv = @($imgs | Where-Object { $_ -match '(?i)(^|/)cover\.(png|jpe?g)$' })
        if ($cv.Count -gt 0) { $p = ($cv | Sort-Object { $_.Split('/').Count } | Select-Object -First 1); return @{ url = ('https://raw.githubusercontent.com/' + $owner + '/' + $repo + '/HEAD/' + $p); from = 'repo' } }
        $ri = @($imgs | Where-Object { $_.Split('/').Count -eq 1 })
        if ($ri.Count -gt 0) { $p = ($ri | Select-Object -First 1); return @{ url = ('https://raw.githubusercontent.com/' + $owner + '/' + $repo + '/HEAD/' + $p); from = 'repo' } }
    }

    # 3) fallback: icon inside a small release ZIP
    if ($smallZip) { return @{ zip = $smallZip; from = 'release-zip' } }

    return $null
}

# ---- main ----
$repoJsonPath = Join-Path $RepoDir 'repo.json'
if (-not (Test-Path $repoJsonPath)) { throw "repo.json not found at $repoJsonPath" }
$rj = Get-Content $repoJsonPath -Raw | ConvertFrom-Json

# Release metadata cached by build-repo.ps1; reused below to avoid duplicate
# GitHub API calls for repos that were already resolved during repo building.
$cachePath = Join-Path $RepoDir 'source\gh-releases-cache.json'
$ghCache = $null
if (Test-Path $cachePath) {
    try { $ghCache = Get-Content $cachePath -Raw | ConvertFrom-Json } catch { $ghCache = $null }
}

$staging = Join-Path ([System.IO.Path]::GetTempPath()) ('s2hb-icons-' + [System.Guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Force -Path $staging | Out-Null

$ok = 0; $skip = 0; $fromCount = @{}; $missing = @()

foreach ($pkg in $rj.packages) {
    $name   = [string]$pkg.name
    $outDir = Join-Path $staging $name
    New-Item -ItemType Directory -Force -Path $outDir | Out-Null
    $outPng = Join-Path $outDir 'icon.png'

    $res  = Resolve-Icon $pkg $ghCache
    $done = $false

    if ($res -and $res.url) {
        $tmpIcon = Join-Path $staging ('dl_' + $name)
        if (Download-To $res.url $tmpIcon) {
            if (Resize-ToPng $tmpIcon $outPng $MaxSize) { $done = $true }
            Remove-Item $tmpIcon -ErrorAction SilentlyContinue
        }
    }
    elseif ($res -and $res.zip) {
        $zipPath = Join-Path $staging ('z_' + $name + '.zip')
        if (Download-To $res.zip.browser_download_url $zipPath) {
            try {
                $zip  = [System.IO.Compression.ZipFile]::OpenRead($zipPath)
                $cand = @($zip.Entries | Where-Object { $_.FullName -match '(?i)(^|/)icon\.(png|jpe?g)$' } | Sort-Object { $_.FullName.Split('/').Count })
                if ($cand.Count -eq 0) { $cand = @($zip.Entries | Where-Object { $_.FullName -match '(?i)icon\.(png|jpe?g)$' } | Sort-Object { $_.FullName.Split('/').Count }) }
                if ($cand.Count -gt 0) {
                    $tmpIcon = Join-Path $staging ('zi_' + $name)
                    $ext     = [System.IO.Path]::GetExtension($cand[0].FullName)
                    [System.IO.Compression.ZipFileExtensions]::ExtractToFile($cand[0], ($tmpIcon + $ext), $true)
                    if (Resize-ToPng ($tmpIcon + $ext) $outPng $MaxSize) { $done = $true }
                    Remove-Item ($tmpIcon + $ext) -ErrorAction SilentlyContinue
                }
                $zip.Dispose()
            } catch { }
            Remove-Item $zipPath -ErrorAction SilentlyContinue
        }
    }

    if ($done) {
        $ok++
        $k = if ($res.from) { $res.from } else { '?' }
        if ($fromCount.ContainsKey($k)) { $fromCount[$k]++ } else { $fromCount[$k] = 1 }
    } else {
        $skip++
        $missing += $name
        Remove-Item $outDir -Recurse -Force -ErrorAction SilentlyContinue
    }
}

# Build icons.zip with forward-slash entry names ("<name>/icon.png"). ZipArchive is
# used instead of ZipFile.CreateFromDirectory because .NET Framework (Windows
# PowerShell 5.1) writes backslash separators, which hpak's extractRepoIcons does
# not match against "/icon.png".
$zipOut = Join-Path $RepoDir 'icons.zip'
if (Test-Path $zipOut) { Remove-Item $zipOut -Force }
$fs  = [System.IO.File]::Open($zipOut, [System.IO.FileMode]::Create)
$zip = New-Object System.IO.Compression.ZipArchive($fs, [System.IO.Compression.ZipArchiveMode]::Create)
foreach ($dir in (Get-ChildItem $staging -Directory)) {
    $png = Join-Path $dir.FullName 'icon.png'
    if (-not (Test-Path $png)) { continue }
    $entry = $zip.CreateEntry($dir.Name + '/icon.png')
    # Fixed timestamp keeps icons.zip byte-identical when the icon set is
    # unchanged, so CI only commits it on real changes and hpak's conditional
    # GET gets a 304 instead of re-downloading ~12 MB on every refresh.
    $entry.LastWriteTime = [System.DateTimeOffset]::new(2020, 1, 1, 0, 0, 0, [System.TimeSpan]::Zero)
    $es    = $entry.Open()
    $bytes = [System.IO.File]::ReadAllBytes($png)
    $es.Write($bytes, 0, $bytes.Length)
    $es.Close()
}
$zip.Dispose()
$fs.Close()
Remove-Item $staging -Recurse -Force -ErrorAction SilentlyContinue

Write-Host ('icons: ' + $ok + ' ok, ' + $skip + ' skipped (of ' + @($rj.packages).Count + ')')
$fromCount.GetEnumerator() | Sort-Object Value -Descending | ForEach-Object { Write-Host ('  ' + $_.Key + ': ' + $_.Value) }
if ($missing.Count) { Write-Host ('missing: ' + ($missing -join ', ')) }
Write-Host ('icons.zip: ' + [math]::Round((Get-Item $zipOut).Length / 1KB) + ' KB')