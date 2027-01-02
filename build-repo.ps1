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

# --- extras phase setup (GitHub-resolved packages) ----------------------------
# The store catalog only carries ~72 entries with prebuilt packages. The full
# site catalog (https://switch2homebrew.com/api/catalog?view=site) lists ~400;
# the rest are resolved here against GitHub releases: a package is added when
# the newest usable release carries a .nro asset, or a .zip asset that contains
# a .nro (checked via an HTTP range request on the zip tail, no full download).
$siteCatalogUrl = 'https://switch2homebrew.com/api/catalog?view=site'
$snapshotDir  = Join-Path $PSScriptRoot 'source'
$snapshotPath = Join-Path $snapshotDir 'site-catalog.json'
$ghCachePath  = Join-Path $snapshotDir 'gh-releases-cache.json'

$ghToken = $env:GH_TOKEN
if (-not $ghToken) { $ghToken = $env:GITHUB_TOKEN }

function Invoke-GHJson($url) {
    # One retry after a short pause: the GitHub Actions runner frequently hits
    # transient rate limits (403) on back-to-back API calls. GitHub error bodies
    # carry a "message" property; success payloads here (release arrays) never
    # do, so "message" is treated as a retryable failure.
    for ($attempt = 0; $attempt -lt 2; $attempt++) {
        if ($attempt -gt 0) { Start-Sleep -Seconds 4 }
        if ($ghToken) { $json = curl.exe -s -m 30 -H ('Authorization: Bearer ' + $ghToken) $url }
        else          { $json = curl.exe -s -m 30 $url }
        if (-not $json) { continue }
        try { $obj = $json | ConvertFrom-Json } catch { continue }
        if ($null -eq $obj) { continue }
        if ($obj -is [System.Array]) { return $obj }
        if ($obj.PSObject.Properties.Name -notcontains 'message') { return $obj }
    }
    return $null
}

function Parse-ZipCd([byte[]]$b, [int]$cdStart, [int]$cdSize) {
    # Walk the zip central directory and return entry names.
    $names = New-Object System.Collections.ArrayList
    $p = $cdStart
    $end = $cdStart + $cdSize
    while (($p + 46) -le $end) {
        if (-not ($b[$p] -eq 0x50 -and $b[$p+1] -eq 0x4B -and $b[$p+2] -eq 0x01 -and $b[$p+3] -eq 0x02)) { break }
        $nLen = [int]$b[$p+28] + ([int]$b[$p+29] * 256)
        $eLen = [int]$b[$p+30] + ([int]$b[$p+31] * 256)
        $cLen = [int]$b[$p+32] + ([int]$b[$p+33] * 256)
        if (($p + 46 + $nLen) -gt $end) { break }
        [void]$names.Add([System.Text.Encoding]::UTF8.GetString($b, ($p + 46), $nLen))
        $p += 46 + $nLen + $eLen + $cLen
    }
    return @($names)
}

function Get-ZipEntryNames([string]$url, [long]$declaredSize) {
    # List zip entry names using range requests on the archive tail. Returns $null
    # on failure (zip64, unreadable, etc.). Never downloads the whole archive for
    # normal-sized files.
    $tail = 262144
    $start = [Math]::Max(0, $declaredSize - $tail)
    $tmp = [System.IO.Path]::GetTempFileName()
    try {
        curl.exe -s -L -m 60 -r ($start.ToString() + '-') -o $tmp $url | Out-Null
        if (-not (Test-Path $tmp)) { return $null }
        $bytes = [System.IO.File]::ReadAllBytes($tmp)
        if ($bytes.Length -eq 0) { return $null }
        $windowLen = $declaredSize - $start
        $fileStart = -1
        if ($bytes.Length -eq $windowLen) { $fileStart = $start }
        elseif ($bytes.Length -eq $declaredSize) { $fileStart = 0 }
        else { return $null }
        # Scan backwards for the end-of-central-directory record (0x06054b50).
        $eocd = -1
        $hi = $bytes.Length - 22
        for ($p = $hi; $p -ge 0; $p--) {
            if ($bytes[$p] -eq 0x50 -and $bytes[$p+1] -eq 0x4B -and $bytes[$p+2] -eq 0x05 -and $bytes[$p+3] -eq 0x06) {
                $cmtLen = [int]$bytes[$p+20] + ([int]$bytes[$p+21] * 256)
                if (($p + 22 + $cmtLen) -eq $bytes.Length) { $eocd = $p; break }
            }
        }
        if ($eocd -lt 0) { return $null }
        $cdSize = [int]$bytes[$eocd+12] + ([int]$bytes[$eocd+13]*256) + ([int]$bytes[$eocd+14]*65536) + ([int]$bytes[$eocd+15]*16777216)
        $cdOff  = [int]$bytes[$eocd+16] + ([int]$bytes[$eocd+17]*256) + ([int]$bytes[$eocd+18]*65536) + ([int]$bytes[$eocd+19]*16777216)
        if ($cdOff -eq 4294967295 -or $cdSize -eq 4294967295) { return $null }
        $cdStart = $cdOff - $fileStart
        if ($cdStart -lt 0 -or ($cdStart + $cdSize) -gt $bytes.Length) {
            # Central directory lies outside the fetched window: fetch it directly.
            $tmp2 = [System.IO.Path]::GetTempFileName()
            curl.exe -s -L -m 60 -r ($cdOff.ToString() + '-' + ($cdOff + $cdSize - 1).ToString()) -o $tmp2 $url | Out-Null
            $bytes2 = [System.IO.File]::ReadAllBytes($tmp2)
            Remove-Item $tmp2 -ErrorAction SilentlyContinue
            if ($bytes2.Length -lt $cdSize) { return $null }
            return (Parse-ZipCd $bytes2 0 $cdSize)
        }
        return (Parse-ZipCd $bytes $cdStart $cdSize)
    }
    catch { return $null }
    finally { Remove-Item $tmp -ErrorAction SilentlyContinue }
}

function Resolve-GitHubPackage([string]$ownerRepo) {
    # Returns @{ kind='nro'|'zip'; asset=<release asset>; rel=<release>; license=<spdx id or $null> } or $null.
    $rel = Invoke-GHJson ('https://api.github.com/repos/' + $ownerRepo + '/releases?per_page=10')
    if (-not $rel) { return $null }
    # Repo-level SPDX license, best-effort (single call, no retry: a 404 just
    # means "no license file"). hpak/libget re-fetches "<direct_url>/package.json"
    # per package on every source refresh unless the repo.json entry already
    # carries all of title/author/version/description/details/license/changelog;
    # filling license+changelog here keeps refreshes to one repo.json download.
    $licSpdx = $null
    try {
        if ($ghToken) { $lj = curl.exe -s -m 20 -H ('Authorization: Bearer ' + $ghToken) ('https://api.github.com/repos/' + $ownerRepo + '/license') }
        else          { $lj = curl.exe -s -m 20 ('https://api.github.com/repos/' + $ownerRepo + '/license') }
        if ($lj) {
            $lres = $lj | ConvertFrom-Json
            if ($lres -and $lres.license -and $lres.license.spdx_id -and ([string]$lres.license.spdx_id) -ne 'NOASSERTION') {
                $licSpdx = [string]$lres.license.spdx_id
            }
        }
    } catch { }
    $rel = @($rel)
    if ($rel.Count -eq 0) { return $null }
    $ordered = @($rel | Where-Object { -not $_.prerelease })
    $ordered += @($rel | Where-Object { $_.prerelease })
    $ordered = @($ordered | Select-Object -First 5)
    foreach ($r in $ordered) {
        $assets = @($r.assets)
        # 1) direct .nro asset (prefer non-debug, largest)
        $nros = @($assets | Where-Object { ([string]$_.name).ToLower().EndsWith('.nro') })
        if ($nros.Count -gt 0) {
            $nonDebug = @($nros | Where-Object { $_.name -notmatch '(?i)debug' })
            if ($nonDebug.Count -gt 0) { $nros = $nonDebug }
            $best = ($nros | Sort-Object { [long]$_.size } | Select-Object -Last 1)
            return @{ kind = 'nro'; asset = $best; rel = $r; license = $licSpdx }
        }
        # 2) .zip asset that contains a .nro (validate via tail range request).
        # Archives whose names suggest a Switch/NX/Sw2 build are checked first;
        # then up to 5 smallest candidates overall.
        $zips = @($assets | Where-Object { ([string]$_.name).ToLower().EndsWith('.zip') -and [long]$_.size -lt 209715200 })
        $zips = @($zips | Sort-Object @{ Expression = { if ([string]$_.name -match '(?i)(switch|nx|s2)') { 0 } else { 1 } } }, @{ Expression = { [long]$_.size } })
        foreach ($z in @($zips | Select-Object -First 5)) {
            $names = Get-ZipEntryNames ([string]$z.browser_download_url) ([long]$z.size)
            if ($names) {
                $hasNro = @($names | Where-Object { $_.ToLower().EndsWith('.nro') })
                if ($hasNro.Count -gt 0) { return @{ kind = 'zip'; asset = $z; rel = $r; license = $licSpdx } }
            }
        }
    }
    return $null
}

function Compare-Ver([string]$a, [string]$b) {
    # Compare two version strings by their numeric portion.
    # Returns 1 if a > b, -1 if a < b, 0 if equal or not comparable.
    $ma = [regex]::Match([string]$a, '\d+(?:\.\d+){0,3}')
    $mb = [regex]::Match([string]$b, '\d+(?:\.\d+){0,3}')
    if (-not $ma.Success -or -not $mb.Success) { return 0 }
    try { return ([version]$ma.Value).CompareTo([version]$mb.Value) } catch { return 0 }
}

function Get-AssetSha256([string]$url) {
    # Download an asset to a temp file and return its lowercase SHA256, or $null.
    try {
        $tmp = [System.IO.Path]::GetTempFileName()
        Invoke-WebRequest -Uri $url -OutFile $tmp -UseBasicParsing -TimeoutSec 180
        $hash = (Get-FileHash $tmp -Algorithm SHA256).Hash.ToLower()
        Remove-Item $tmp -Force
        return $hash
    }
    catch { return $null }
}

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
$ghCache  = @{}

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

    # GitHub priority: when this package is hosted on GitHub, prefer the latest
    # release's version and asset over the (possibly stale) store-catalog entry.
    $ghSha = $null; $ghSize = $null; $ghUpd = $null; $ghRes = $null
    $ghOwnerRepo = $null
    foreach ($c in @($su, $u)) {
        if ($c -match 'github\.com/([^/]+)/([^/#?]+)') {
            $o = $Matches[1]; $r = $Matches[2] -replace '\.git$', ''
            if ($o -and $r -and $o -ne 'releases' -and $o -ne 'orgs') { $ghOwnerRepo = ($o + '/' + $r); break }
        }
    }
    if ($ghOwnerRepo) {
        if (-not $ghCache.ContainsKey($ghOwnerRepo)) { $ghCache[$ghOwnerRepo] = (Resolve-GitHubPackage $ghOwnerRepo) }
        $ghRes = $ghCache[$ghOwnerRepo]
        if ($ghRes) {
            $ghVer = ''
            $m = [regex]::Match([string]$ghRes.rel.tag_name, '\d+(?:\.\d+){0,3}')
            if ($m.Success) { $ghVer = $m.Value }
            # Only upgrade: never downgrade below what the store catalog pins.
            if ($ghVer -and (Compare-Ver $ghVer $ver) -gt 0) {
                $ver = $ghVer
                $bu  = [string]$ghRes.asset.browser_download_url
                $sl  = $bu.LastIndexOf('/')
                if ($sl -ge 0) {
                    $file   = $bu.Substring($sl + 1)
                    $direct = $bu.Substring(0, $sl)
                    $u      = $bu
                    $ghSize = [long]$ghRes.asset.size
                    $ghSha  = Get-AssetSha256 $bu
                    if ($ghRes.rel.published_at) {
                        try {
                            $ghUpd = ([datetime]::Parse([string]$ghRes.rel.published_at, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AdjustToUniversal)).ToString('dd/MM/yyyy HH:mm')
                        } catch { }
                    }
                }
            }
        }
    }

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

    $updTime = (Get-Date).ToUniversalTime().ToString('dd/MM/yyyy HH:mm')
    if ($ghUpd) { $updTime = $ghUpd }

    # license+changelog complete the entry so hpak/libget skips its per-package
    # "<direct_url>/package.json" fetch (262 sequential HTTPS round-trips, ~1 min,
    # without them). License: real SPDX id when the repo has one, else Unknown.
    # Changelog: the release notes already fetched, capped to keep repo.json lean.
    $lic = ''
    if ($ghRes -and $ghRes.license) { $lic = [string]$ghRes.license }
    if (-not $lic) { $lic = 'Unknown' }
    $chg = ''
    if ($ghRes -and $ghRes.rel -and $ghRes.rel.body) { $chg = ([string]$ghRes.rel.body).Trim() }
    if (-not $chg) { $chg = 'See the project page for release notes.' }
    if ($chg.Length -gt 2000) { $chg = $chg.Substring(0, 2000) + '...' }

    $pkg = [ordered]@{
        name           = [string]$e.id
        title          = [string]$e.name
        author         = $author
        description    = $desc
        details        = $details
        license        = $lic
        changelog      = $chg
        category       = [string]$e.category
        url            = $su
        version        = $ver
        file           = $file
        direct_url     = $direct
        source         = $u
        UpdateDateTime = $updTime
    }
    $finalSha = $null
    if ($ghSha) { $finalSha = $ghSha }
    elseif ($p.PSObject.Properties.Name -contains 'sha256' -and $p.sha256) { $finalSha = [string]$p.sha256 }
    if ($finalSha) { $pkg['sha256'] = $finalSha }
    $finalSize = $null
    if ($ghSize) { $finalSize = [int]$ghSize }
    elseif ($p.PSObject.Properties.Name -contains 'size' -and $p.size) { $finalSize = [int]$p.size }
    if ($finalSize) { $pkg['size'] = $finalSize }
    if ($path) {
        $pkg['path']         = $path
        $pkg['userDeletion'] = @($path)
    }

    $packages += $pkg
}

# --- extras phase: resolve package-less site entries against GitHub ------------
$siteEntries = $null
$siteSource  = ''
$siteLive    = $false
if (-not $env:S2HB_FORCE_FALLBACK) {
    # Cloudflare bot-blocks GitHub's runners on the direct endpoint (403), so a
    # read-only reader proxy is tried as a fallback to keep CI fully automatic.
    $siteAttempts = @(
        @{ name = 'live site API'; url = $siteCatalogUrl; strip = $false }
        @{ name = 'reader proxy';  url = ('https://r.jina.ai/' + $siteCatalogUrl); strip = $true }
    )
    foreach ($att in $siteAttempts) {
        try {
            $resp2 = Invoke-WebRequest -Uri $att.url -UseBasicParsing -UserAgent $browserUA -TimeoutSec 60
            $body = [string]$resp2.Content
            if ($att.strip) {
                $brace = $body.IndexOf('{')
                if ($brace -lt 0) { Write-Host ($att.name + ': no JSON body'); continue }
                $body = $body.Substring($brace)
            }
            $cand2 = $body | ConvertFrom-Json
            if ($cand2.PSObject.Properties.Name -contains 'entries' -and @($cand2.entries).Count -gt 0) {
                $siteEntries = $cand2.entries
                $siteSource  = $att.name
                $siteLive    = $true
                break
            }
            Write-Host ($att.name + ' returned unexpected shape')
        }
        catch { Write-Host ($att.name + ' attempt failed: ' + $_.Exception.Message) }
    }
}

# Refresh the bundled snapshot whenever the live API worked, so CI can fall back
# to fresh data when Cloudflare blocks the live endpoint on the runner.
if ($siteLive) {
    $trim = @()
    foreach ($e in @($siteEntries)) {
        $links = @()
        foreach ($l in @($e.links)) {
            if ($l -and $l.url) { $links += [ordered]@{ label = [string]$l.label; url = [string]$l.url } }
        }
        $rr = $null
        if ($e.releaseReview) {
            $rr = [ordered]@{
                source      = [string]$e.releaseReview.source
                statusGroup = [string]$e.releaseReview.statusGroup
                note        = [string]$e.releaseReview.note
            }
        }
        $trim += [ordered]@{
            id          = [string]$e.id
            name        = [string]$e.name
            category    = [string]$e.category
            description = [string]$e.description
            type        = [string]$e.type
            links       = $links
            releaseReview = $rr
        }
    }
    if (-not (Test-Path $snapshotDir)) { New-Item -ItemType Directory -Force -Path $snapshotDir | Out-Null }
    $snapJson = [ordered]@{ updated = (Get-Date).ToUniversalTime().ToString('yyyy-MM-dd'); entries = $trim } | ConvertTo-Json -Depth 8
    $utf8NoBomSnap = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($snapshotPath, $snapJson, $utf8NoBomSnap)
}

if (-not $siteEntries -and (Test-Path $snapshotPath)) {
    $snap = Get-Content $snapshotPath -Raw | ConvertFrom-Json
    if ($snap.PSObject.Properties.Name -contains 'entries') {
        $siteEntries = $snap.entries
        $siteSource  = 'bundled snapshot'
    }
}

$extraPkgs      = @()
$skipNoRepo     = 0
$skipNoAsset    = 0
$skipNoVersion  = 0
$inRepoNames    = @{}
foreach ($p in $packages) { $inRepoNames[[string]$p.name] = $true }

if ($siteEntries) {
    foreach ($e in @($siteEntries)) {
        $eid = [string]$e.id
        if (-not $eid.Trim()) { continue }
        if ($inRepoNames.ContainsKey($eid)) { continue }

        # Locate the GitHub repository: reviewer-checked release source first,
        # then any listed link.
        $ownerRepo = $null
        $cands = @()
        if ($e.releaseReview -and $e.releaseReview.source) { $cands += [string]$e.releaseReview.source }
        foreach ($l in @($e.links)) { if ($l -and $l.url) { $cands += [string]$l.url } }
        foreach ($c in $cands) {
            if ($c -match 'github\.com/([^/]+)/([^/#?]+)') {
                $o = $Matches[1]
                $r = $Matches[2] -replace '\.git$', ''
                if ($o -and $r -and $o -ne 'releases' -and $o -ne 'orgs') { $ownerRepo = ($o + '/' + $r); break }
            }
        }
        if (-not $ownerRepo) { $skipNoRepo++; continue }

        if (-not $ghCache.ContainsKey($ownerRepo)) {
            $ghCache[$ownerRepo] = (Resolve-GitHubPackage $ownerRepo)
        }
        $res = $ghCache[$ownerRepo]
        if (-not $res) { $skipNoAsset++; continue }

        $asset = $res.asset
        $rel   = $res.rel

        # Version: numeric portion of the tag (hpak compares numeric versions).
        $ver = ''
        $m = [regex]::Match([string]$rel.tag_name, '\d+(?:\.\d+){0,3}')
        if ($m.Success) { $ver = $m.Value }
        if (-not $ver -and $rel.published_at) {
            try {
                $ver = ([datetime]::Parse([string]$rel.published_at, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AdjustToUniversal)).ToString('yyyy.MM.dd')
            } catch { }
        }
        if (-not $ver) { $skipNoVersion++; continue }

        $desc = [string]$e.description
        $cat  = [string]$e.category
        $details = $desc
        if ($cat -eq 'ports') {
            $details = $details + "`n`nNote: This port needs original game data (cartridge / ROM dumps) to run."
        }

        $bu    = [string]$asset.browser_download_url
        $slash = $bu.LastIndexOf('/')
        if ($slash -lt 0) { $skipNoAsset++; continue }
        $file   = $bu.Substring($slash + 1)
        $direct = $bu.Substring(0, $slash)

        $upd = (Get-Date).ToUniversalTime().ToString('dd/MM/yyyy HH:mm')
        if ($rel.published_at) {
            try {
                $upd = ([datetime]::Parse([string]$rel.published_at, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AdjustToUniversal)).ToString('dd/MM/yyyy HH:mm')
            } catch { }
        }

        # Same rationale as the store phase: license+changelog keep libget from
        # doing a per-package package.json fetch on every source refresh.
        $lic = ''
        if ($res.license) { $lic = [string]$res.license }
        if (-not $lic) { $lic = 'Unknown' }
        $chg = ''
        if ($rel.body) { $chg = ([string]$rel.body).Trim() }
        if (-not $chg) { $chg = 'See the project page for release notes.' }
        if ($chg.Length -gt 2000) { $chg = $chg.Substring(0, 2000) + '...' }

        $pkg = [ordered]@{
            name           = $eid
            title          = [string]$e.name
            author         = ($ownerRepo -split '/')[0]
            description    = $desc
            details        = $details
            license        = $lic
            changelog      = $chg
            category       = $cat
            url            = ('https://github.com/' + $ownerRepo)
            version        = $ver
            file           = $file
            direct_url     = $direct
            source         = $bu
            UpdateDateTime = $upd
            size           = [long]$asset.size
        }
        if ($res.kind -eq 'nro') {
            $pkg['path']         = 'sdmc:/switch/' + $eid + '/'
            $pkg['userDeletion'] = @($pkg['path'])
        }
        $extraPkgs += $pkg
    }
}

# Sort extras by name for stable output, then merge.
$extraPkgs = @($extraPkgs | Sort-Object { [string]$_.name })
$packages += $extraPkgs

# Cache the resolved releases so build-icons.ps1 can skip release API calls.
$cacheOut = [ordered]@{}
foreach ($k in @($ghCache.Keys | Sort-Object)) {
    $res = $ghCache[$k]
    if (-not $res) { continue }
    $assets = @()
    foreach ($a in @($res.rel.assets)) {
        $assets += [ordered]@{ n = [string]$a.name; s = [long]$a.size; url = [string]$a.browser_download_url }
    }
    $cacheOut[$k] = [ordered]@{
        kind      = [string]$res.kind
        tag       = [string]$res.rel.tag_name
        published = [string]$res.rel.published_at
        assets    = $assets
    }
}
if (-not (Test-Path $snapshotDir)) { New-Item -ItemType Directory -Force -Path $snapshotDir | Out-Null }
$cacheJson = $cacheOut | ConvertTo-Json -Depth 8
$utf8NoBomCache = New-Object System.Text.UTF8Encoding($false)
[System.IO.File]::WriteAllText($ghCachePath, $cacheJson, $utf8NoBomCache)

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
if ($siteEntries) {
    Write-Host ("Extras source: " + $siteSource)
    Write-Host ("Extras added: " + $extraPkgs.Count + " (no repo: " + $skipNoRepo + ", no usable asset: " + $skipNoAsset + ", no version: " + $skipNoVersion + ")")
}
foreach ($w in $warnings) { Write-Host ("  warn: " + $w) }
Write-Host ("Output: " + $outPath)
Write-Host ("Extras cache: " + $ghCachePath)