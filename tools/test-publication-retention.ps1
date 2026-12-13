param(
    [string]$SourceRoot = 'source/current',
    [string]$SiteDirectory = 'site'
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$root = Split-Path -Parent $PSScriptRoot
$workspace = Join-Path $root ('build/retention-test-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $workspace | Out-Null
foreach ($directory in @('tools','schema','config')) {
    Copy-Item -LiteralPath (Join-Path $root $directory) -Destination (Join-Path $workspace $directory) -Recurse
}
function Get-FixturePath([string]$Path) {
    $resolved = if ([IO.Path]::IsPathRooted($Path)) { [IO.Path]::GetFullPath($Path) }
        else { [IO.Path]::GetFullPath((Join-Path $root $Path)) }
    if (-not $resolved.StartsWith($root + [IO.Path]::DirectorySeparatorChar, [StringComparison]::OrdinalIgnoreCase)) {
        throw 'Retention fixture inputs must be under the data repository.'
    }
    return (Get-Item -LiteralPath $resolved).FullName
}
# Keep the current real feed as the default preflight. Also permit a previously
# validated site/source pair so an invalid production feed cannot masquerade
# as a regression in retention of a catalog-first candidate.
$fixture = Join-Path $workspace 'build/catalog-first-rehearsals/test'
$source = Join-Path $fixture 'source'
$site = Join-Path $fixture 'site'
New-Item -ItemType Directory -Path $fixture | Out-Null
Copy-Item -LiteralPath (Get-FixturePath $SourceRoot) -Destination $source -Recurse
Copy-Item -LiteralPath (Get-FixturePath $SiteDirectory) -Destination $site -Recurse
$indexPath = Join-Path $site 'data-index.json'
$original = Get-Content -Raw -LiteralPath $indexPath | ConvertFrom-Json
$originalHashes = @{}
foreach ($version in $original.versions) {
    $originalHashes[[string]$version.id] = (Get-FileHash -LiteralPath (Join-Path $site $version.manifestUrl) -Algorithm SHA256).Hash
}
& (Join-Path $workspace 'tools/publish-data-history.ps1') -SourceRoot $source -SiteDirectory $site -MetaFingerprint ('8' * 64)
$index = Get-Content -Raw -LiteralPath $indexPath | ConvertFrom-Json
if (@($index.versions).Count -gt 5) { throw 'Publisher exceeded five-version window' }
if ($original.latestAvailableVersionId -notin @($index.versions.id)) { throw 'Publisher lost immediate rollback version' }
if ($index.latestStableVersionId -notin @($index.versions.id)) { throw 'Publisher lost stable LKG' }
foreach ($version in $index.versions) {
    if ($originalHashes.ContainsKey([string]$version.id) -and
        (Get-FileHash -LiteralPath (Join-Path $site $version.manifestUrl) -Algorithm SHA256).Hash -ne $originalHashes[[string]$version.id]) {
        throw 'Retention modified a retained immutable manifest'
    }
}
$bundles = @(Get-ChildItem -LiteralPath (Join-Path $site 'bundles') -Directory)
if ($bundles.Count -ne @($index.versions).Count) { throw 'Retired bundle remains in live directory' }
$referenced = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
foreach ($version in $index.versions) {
    $manifest = Get-Content -Raw -LiteralPath (Join-Path $site $version.manifestUrl) | ConvertFrom-Json
    foreach ($file in $manifest.files) {
        if ([string]$file.url -match '^\.\./\.\./blobs/(.+)$') { [void]$referenced.Add($Matches[1]) }
    }
}
foreach ($blob in Get-ChildItem -LiteralPath (Join-Path $site 'blobs') -File) {
    if (-not $referenced.Contains($blob.Name)) { throw 'Unreferenced image survived retention' }
}
& (Join-Path $workspace 'tools/validate-site.ps1') -SiteDirectory $site
$beforeFailure = (Get-FileHash -LiteralPath $indexPath -Algorithm SHA256).Hash
# Force failure at the final candidate gate AFTER staged pruning. The public
# directory must remain unchanged, including every retained payload byte.
$beforeFiles = @{}
foreach ($file in Get-ChildItem -LiteralPath $site -File -Recurse) {
    $beforeFiles[$file.FullName] = (Get-FileHash -LiteralPath $file.FullName -Algorithm SHA256).Hash
}
[IO.File]::WriteAllText((Join-Path $workspace 'tools/validate-site.ps1'), "throw 'INJECTED_CANDIDATE_GATE_FAILURE'")
$rejected=$false
try { & (Join-Path $workspace 'tools/publish-data-history.ps1') -SourceRoot $source -SiteDirectory $site -MetaFingerprint ('9' * 64) } catch {
    if ($_.Exception.Message -notmatch 'INJECTED_CANDIDATE_GATE_FAILURE') { throw }
    $rejected=$true
}
if (-not $rejected -or (Get-FileHash -LiteralPath $indexPath -Algorithm SHA256).Hash -ne $beforeFailure) { throw 'Failed pruning candidate changed live index' }
foreach ($path in $beforeFiles.Keys) {
    if (-not (Test-Path -LiteralPath $path) -or (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash -ne $beforeFiles[$path]) {
        throw 'Failed candidate removed or modified live data'
    }
}
Write-Output "Publication retention PASS: five versions, protected LKG, immutable survivors, orphan cleanup, failed candidate preserves ALL live files."
