param(
    [string]$SiteDirectory = 'site',
    [Parameter(Mandatory = $true)][ValidatePattern('^https://')][string]$DataIndexUrl,
    [switch]$FailWhenOutOfSync
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
Add-Type -AssemblyName System.Net.Http
. (Join-Path $PSScriptRoot 'publication-reconcile-policy.ps1')
. (Join-Path $PSScriptRoot 'published-data-contract.ps1')

$repositoryRoot = [IO.Path]::GetFullPath((Split-Path -Parent $PSScriptRoot))
$siteRoot = if ([IO.Path]::IsPathRooted($SiteDirectory)) {
    [IO.Path]::GetFullPath($SiteDirectory)
} else {
    [IO.Path]::GetFullPath((Join-Path $repositoryRoot $SiteDirectory))
}
$repositoryPrefix = $repositoryRoot.TrimEnd([IO.Path]::DirectorySeparatorChar) + [IO.Path]::DirectorySeparatorChar
if (-not $siteRoot.StartsWith($repositoryPrefix, [StringComparison]::OrdinalIgnoreCase)) {
    throw 'SiteDirectory must stay inside the repository.'
}

function Set-ActionOutput([string]$Name, [string]$Value) {
    if ($env:GITHUB_OUTPUT) {
        Add-Content -LiteralPath $env:GITHUB_OUTPUT -Value "$Name=$Value" -Encoding UTF8
    }
}

function Get-Sha256([byte[]]$Bytes) {
    $sha = [Security.Cryptography.SHA256]::Create()
    try {
        return ($sha.ComputeHash($Bytes) | ForEach-Object { $_.ToString('x2') }) -join ''
    } finally {
        $sha.Dispose()
    }
}

function Get-RemoteBytes([uri]$Uri, [int64]$MaximumBytes) {
    $client = [Net.Http.HttpClient]::new()
    try {
        $client.Timeout = [TimeSpan]::FromSeconds(45)
        $client.DefaultRequestHeaders.UserAgent.ParseAdd('TFT-Mobile-Overlay-Data/1.0 publication-reconciler')
        $lastFailure = ''
        for ($attempt = 1; $attempt -le 3; $attempt++) {
            try {
                $response = $client.GetAsync($Uri, [Net.Http.HttpCompletionOption]::ResponseHeadersRead).GetAwaiter().GetResult()
                try {
                    if (-not $response.IsSuccessStatusCode) {
                        $lastFailure = "HTTP $([int]$response.StatusCode)"
                        if ([int]$response.StatusCode -notin @(408, 429, 500, 502, 503, 504)) { break }
                    } else {
                        $finalUri = $response.RequestMessage.RequestUri
                        if ($finalUri.Scheme -ne 'https' -or $finalUri.Authority -ine $Uri.Authority) { throw 'Redirect left the configured HTTPS host.' }
                        $length = $response.Content.Headers.ContentLength
                        if ($length -and $length -gt $MaximumBytes) { throw 'Content-Length exceeds the safety limit.' }
                        $bytes = $response.Content.ReadAsByteArrayAsync().GetAwaiter().GetResult()
                        if ($bytes.LongLength -gt $MaximumBytes) { throw 'Downloaded content exceeds the safety limit.' }
                        return $bytes
                    }
                } finally {
                    $response.Dispose()
                }
            } catch {
                $lastFailure = $_.Exception.Message
            }
            if ($attempt -lt 3) { Start-Sleep -Seconds (2 * $attempt) }
        }
        throw "Remote request failed after 3 attempts: $lastFailure"
    } finally {
        $client.Dispose()
    }
}

$indexPath = Join-Path $siteRoot 'data-index.json'
if (-not (Test-Path -LiteralPath $indexPath -PathType Leaf)) { throw 'Tracked data-index.json is missing.' }
$localIndex = Get-Content -Raw -Encoding UTF8 -LiteralPath $indexPath | ConvertFrom-Json
$localPair = Get-TftPublicationVersionPair $localIndex
$localVersion = $localPair.available
$localManifestPath = Join-Path $siteRoot ([string]$localVersion.manifestUrl).Replace('/', [IO.Path]::DirectorySeparatorChar)
$localManifestPath = [IO.Path]::GetFullPath($localManifestPath)
if (-not $localManifestPath.StartsWith($siteRoot.TrimEnd([IO.Path]::DirectorySeparatorChar) + [IO.Path]::DirectorySeparatorChar, [StringComparison]::OrdinalIgnoreCase)) {
    throw 'Tracked manifest path escaped the site root.'
}
if (-not (Test-Path -LiteralPath $localManifestPath -PathType Leaf)) { throw 'Tracked latest manifest is missing.' }
$localManifestBytes = [IO.File]::ReadAllBytes($localManifestPath)
$localManifestSha = (Read-TftPublicationManifest $localVersion $localManifestBytes).sha256
$localStableSha = if ($localPair.stable.id -ceq $localVersion.id) { $localManifestSha } else {
    (Read-TftPublicationManifest $localPair.stable ([IO.File]::ReadAllBytes((Join-Path $siteRoot $localPair.stable.manifestUrl)))).sha256
}

# Fixed-root control files are not part of an immutable bundle manifest. They
# still affect the user experience, so reconciliation must verify them as well.
$localQualityPath = Join-Path $siteRoot 'data-quality.json'
if (-not (Test-Path -LiteralPath $localQualityPath -PathType Leaf)) { throw 'Tracked data-quality.json is missing.' }
$localQualityBytes = [IO.File]::ReadAllBytes($localQualityPath)
$localQualitySha = Get-Sha256 $localQualityBytes
$localQuality = [Text.Encoding]::UTF8.GetString($localQualityBytes) | ConvertFrom-Json
if ([int]$localQuality.schemaVersion -notin @(1,2)) { throw 'Tracked data-quality.json has an unsupported schema.' }
if ([string]$localQuality.versionId -ne [string]$localVersion.id) {
    throw 'Tracked data-quality.json does not describe the tracked latest version.'
}

$remoteReachable = $false
$remoteVersionId = ''
$remoteManifestSha = ''
$remoteStableId = ''
$remoteStableSha = ''
$remoteFailure = ''
$indexUri = [uri]$DataIndexUrl
try {
    $remoteIndexBytes = Get-RemoteBytes -Uri $indexUri -MaximumBytes 1MB
    $remoteIndex = [Text.Encoding]::UTF8.GetString($remoteIndexBytes) | ConvertFrom-Json
    $remotePair = Get-TftPublicationVersionPair $remoteIndex
    $remoteVersion = $remotePair.available
    $remoteVersionId = [string]$remoteVersion.id
    $remoteStableId = [string]$remotePair.stable.id
    $manifestUri = [uri]::new($indexUri, [string]$remoteVersion.manifestUrl)
    if ($manifestUri.Scheme -ne 'https' -or -not $manifestUri.Host.Equals($indexUri.Host, [StringComparison]::OrdinalIgnoreCase)) {
        throw 'Public manifest URL left the configured HTTPS host.'
    }
    $remoteManifestSha = (Read-TftPublicationManifest $remoteVersion (Get-RemoteBytes -Uri $manifestUri -MaximumBytes 1MB)).sha256
    if ($remoteStableId -ceq $remoteVersionId) { $remoteStableSha = $remoteManifestSha }
    elseif ($remoteStableId -ceq $localPair.stable.id -and $remoteVersionId -ceq $localVersion.id -and $remoteManifestSha -ceq $localManifestSha) {
        $stableUri = [uri]::new($indexUri,[string]$remotePair.stable.manifestUrl)
        $remoteStableSha = (Read-TftPublicationManifest $remotePair.stable (Get-RemoteBytes -Uri $stableUri -MaximumBytes 1MB)).sha256
    }
    $remoteReachable = $true
} catch {
    $remoteFailure = $_.Exception.Message -replace '[\r\n]+', ' '
}

$remoteQualityReachable = $false
$remoteQualitySha = ''
$remoteQualityFailure = ''
if ($remoteReachable) {
    try {
        $qualityUri = Get-TftPublicDataQualityUri $indexUri
        if ($qualityUri.Scheme -ne 'https' -or -not $qualityUri.Host.Equals($indexUri.Host, [StringComparison]::OrdinalIgnoreCase)) {
            throw 'Public data-quality URL left the configured HTTPS host.'
        }
        $remoteQualityBytes = Get-RemoteBytes -Uri $qualityUri -MaximumBytes 1MB
        $remoteQualitySha = Get-Sha256 $remoteQualityBytes
        $remoteQuality = [Text.Encoding]::UTF8.GetString($remoteQualityBytes) | ConvertFrom-Json
        if ([int]$remoteQuality.schemaVersion -notin @(1,2)) { throw 'Public data-quality.json has an unsupported schema.' }
        if ([string]$remoteQuality.versionId -ne $remoteVersionId) {
            throw 'Public data-quality.json does not describe the public latest version.'
        }
        $remoteQualityReachable = $true
    } catch {
        $remoteQualityFailure = $_.Exception.Message -replace '[\r\n]+', ' '
    }
}

$decision = Resolve-PublicationRequirement `
    -LocalVersionId ([string]$localVersion.id) `
    -LocalManifestSha256 $localManifestSha `
    -RemoteReachable $remoteReachable `
    -RemoteVersionId $remoteVersionId `
    -RemoteManifestSha256 $remoteManifestSha `
    -LocalStableVersionId $localPair.stable.id -LocalStableManifestSha256 $localStableSha `
    -RemoteStableVersionId $remoteStableId -RemoteStableManifestSha256 $remoteStableSha `
    -RemoteFailure $remoteFailure

if (-not [bool]$decision.publishRequired) {
    if (-not $remoteQualityReachable) {
        $decision = [pscustomobject][ordered]@{
            publishRequired = $true
            state = 'CONTROL_FILE_UNAVAILABLE'
            reason = "Public data-quality.json is unavailable or invalid: $remoteQualityFailure"
        }
    } elseif ($remoteQualitySha -ne $localQualitySha) {
        $decision = [pscustomobject][ordered]@{
            publishRequired = $true
            state = 'CONTROL_FILE_OUT_OF_SYNC'
            reason = 'Tracked data-quality.json differs from public Pages.'
        }
    }
}

Set-ActionOutput 'publish_required' $decision.publishRequired.ToString().ToLowerInvariant()
Set-ActionOutput 'public_state' ([string]$decision.state)
Set-ActionOutput 'local_version' ([string]$localVersion.id)
Set-ActionOutput 'public_version' $remoteVersionId
Set-ActionOutput 'local_manifest_sha256' $localManifestSha
Set-ActionOutput 'public_manifest_sha256' $remoteManifestSha
Set-ActionOutput 'local_quality_sha256' $localQualitySha
Set-ActionOutput 'public_quality_sha256' $remoteQualitySha

Write-Output "Publication reconciliation: Required=$($decision.publishRequired) State=$($decision.state) Local=$($localVersion.id) Public=$remoteVersionId"
Write-Output "Quality reconciliation: Local=$localQualitySha Public=$remoteQualitySha Reachable=$remoteQualityReachable"
Write-Output "Reason=$($decision.reason)"
if ($FailWhenOutOfSync -and $decision.publishRequired) {
    throw "Public publication remains out of sync: $($decision.state)"
}
