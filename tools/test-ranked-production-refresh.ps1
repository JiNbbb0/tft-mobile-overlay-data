param(
    [switch]$RequireReferenceFacts,
    [string]$SiteDirectory = 'site',
    [string]$SourceRoot = 'source/current'
)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$root = [IO.Path]::GetFullPath((Split-Path -Parent $PSScriptRoot))
function Get-RepositoryDirectory([string]$Path) {
    $directory = Get-Item -LiteralPath $(if ([IO.Path]::IsPathRooted($Path)) { $Path } else { Join-Path $root $Path })
    if (-not $directory.PSIsContainer -or $directory.Attributes.HasFlag([IO.FileAttributes]::ReparsePoint) -or
        -not $directory.FullName.StartsWith($root + [IO.Path]::DirectorySeparatorChar,[StringComparison]::OrdinalIgnoreCase)) {
        throw 'Dry-run inputs must be inside the data repository.'
    }
    return $directory.FullName
}
$workspace = [IO.Path]::GetFullPath((Join-Path $root ('build/rank-production-' + [guid]::NewGuid().ToString('N'))))
if (-not $workspace.StartsWith((Join-Path $root 'build') + [IO.Path]::DirectorySeparatorChar, [StringComparison]::OrdinalIgnoreCase)) {
    throw 'Dry-run workspace escaped the repository build directory'
}
New-Item -ItemType Directory -Path $workspace -Force | Out-Null
# Run the REAL production acquisition path in a new workspace. No .git,
# credentials, or earlier source-observation/evidence cache is copied.
foreach ($directory in @('tools', 'schema', 'config')) {
    Copy-Item -LiteralPath (Join-Path $root $directory) -Destination (Join-Path $workspace $directory) -Recurse
}
New-Item -ItemType Directory -Path (Join-Path $workspace 'source') | Out-Null
Copy-Item -LiteralPath (Get-RepositoryDirectory $SourceRoot) -Destination (Join-Path $workspace 'source/current') -Recurse
Copy-Item -LiteralPath (Get-RepositoryDirectory $SiteDirectory) -Destination (Join-Path $workspace 'site') -Recurse
foreach ($preflight in @('ensure-json-array-contract.ps1', 'verify-runtime-hardening.ps1')) {
    & pwsh -NoProfile -File (Join-Path $workspace ('tools/' + $preflight))
    if ($LASTEXITCODE -ne 0) { throw "Isolated production preflight failed: $preflight" }
}
$site = Join-Path $workspace 'site'
$source = Join-Path $workspace 'source/current'
$resultFile = Join-Path $workspace 'refresh-outputs.txt'
$originalOutput = $env:GITHUB_OUTPUT
try {
    $env:GITHUB_OUTPUT = $resultFile
    & pwsh -NoProfile -File (Join-Path $workspace 'tools/refresh-live-data-gated.ps1') -Force -StageCatalogFirstFallback
    if ($LASTEXITCODE -ne 0) { throw 'Isolated production refresh failed; public data is unchanged' }
} finally {
    $env:GITHUB_OUTPUT = $originalOutput
}
$outputs = @{}
foreach ($line in Get-Content -LiteralPath $resultFile) {
    if ($line -match '^([a-z_]+)=(.*)$') { $outputs[$Matches[1]] = $Matches[2] }
}
$lane = [string]$outputs['result']
if ($lane -ceq 'CATALOG_FIRST_STAGED') {
    $stage = Join-Path $workspace 'build/catalog-first-rehearsals'
    $site = Get-RepositoryDirectory ([string]$outputs['catalog_first_site'])
    $source = Get-RepositoryDirectory ([string]$outputs['catalog_first_source'])
    if (-not $site.StartsWith($stage + [IO.Path]::DirectorySeparatorChar,[StringComparison]::OrdinalIgnoreCase) -or
        $source -ine (Join-Path (Split-Path -Parent $site) 'source')) { throw 'Invalid catalog-first output paths.' }
} elseif ($lane -cnotin @('PUBLISHED','NO_CHANGE','CATALOG_FIRST_NO_CHANGE')) {
    throw "No validated current candidate: $lane"
}
. (Join-Path $PSScriptRoot 'published-data-contract.ps1')
$published = Get-TftPublishedDataInputs $site
if ($published.version.id -cne $outputs['detected_version']) { throw 'Dry-run result mismatches its validated site.' }
$snapshotPath = Join-Path $source 'tft_static_snapshot.json'
$catalogPath = Join-Path $source 'tft/tft_catalog.json'
foreach ($inputPair in @(@($snapshotPath,'tft_static_snapshot.json'),@($catalogPath,'tft/tft_catalog.json'))) {
    if ((Get-FileHash -LiteralPath $inputPair[0] -Algorithm SHA256).Hash.ToLowerInvariant() -cne $published.payloads[$inputPair[1]].sha256) {
        throw 'Dry-run input differs from its corresponding publication payload.'
    }
}
$snapshot = $published.snapshot
$catalog = $published.catalog
$hasRanks = $null -ne $snapshot.PSObject.Properties['compositionRanks']
if (-not $hasRanks -and ($lane -cnotlike 'CATALOG_FIRST_*' -or $snapshot.readiness -cne 'CATALOG_READY' -or $snapshot.compositions.Count)) {
    throw 'Ranked publication did not produce rank datasets or a verified catalog-only state.'
}
$definitionPath=Join-Path $workspace ("config/reference-tables/$($catalog.set.id)-$($catalog.set.tftPatch).json")
if ($RequireReferenceFacts -and (Test-Path -LiteralPath $definitionPath)) {
    $definition=Get-Content -Raw -LiteralPath $definitionPath | ConvertFrom-Json
    $facts=@($catalog.systemData.referenceTables | Where-Object id -CEQ 'wisp_reference')
    if ($facts.Count -ne 1 -or $facts[0].state -cne 'READY' -or @($facts[0].rows).Count -ne @($definition.rows).Count) {
        throw 'Live reference facts were not verified; generator success alone is not proof of restored table availability.'
    }
    Write-Output "Live reference facts PASS: Set=$($catalog.set.id); Patch=$($catalog.set.tftPatch); Rows=$(@($facts[0].rows).Count)"
}
# Keep the verified output reusable. Fault injection always uses a new
# site/source pair, even when the successful output was independently staged.
$verifiedSnapshotSha = (Get-FileHash -LiteralPath $snapshotPath -Algorithm SHA256).Hash
$verifiedIndexPath = Join-Path $site 'data-index.json'
$verifiedIndexSha = (Get-FileHash -LiteralPath $verifiedIndexPath -Algorithm SHA256).Hash
$negativeRoot = Join-Path $workspace ('build/catalog-first-rehearsals/' + [guid]::NewGuid().ToString('N'))
New-Item -Path $negativeRoot -ItemType Directory | Out-Null
$negativeSite = Join-Path $negativeRoot 'site'
$negativeSource = Join-Path $negativeRoot 'source'
Copy-Item -LiteralPath $site -Destination $negativeSite -Recurse
Copy-Item -LiteralPath $source -Destination $negativeSource -Recurse
$indexPath = Join-Path $negativeSite 'data-index.json'
$before = (Get-FileHash -LiteralPath $indexPath -Algorithm SHA256).Hash
if ($hasRanks) { $snapshot.compositionRanks.datasets[0].snapshot.setId = 'INVALID_TEST_SET' }
else { $snapshot.compositions = @([pscustomobject]@{id='invalid-foreign-board'}) }
[IO.File]::WriteAllText((Join-Path $negativeSource 'tft_static_snapshot.json'),
    ($snapshot | ConvertTo-Json -Depth 40 -Compress), [Text.UTF8Encoding]::new($false))
$rejected = $false
try { & (Join-Path $workspace 'tools/publish-data-history.ps1') -SiteDirectory $negativeSite -SourceRoot $negativeSource } catch {
    $expectedError = if ($hasRanks) { 'Mixed rank dataset identity' } else { 'RIOT_CATALOG_FIRST_INVALID_STATE' }
    if ($_.Exception.Message -cne $expectedError) { throw }
    $rejected = $true
}
if (-not $rejected -or (Get-FileHash -LiteralPath $indexPath -Algorithm SHA256).Hash -ne $before) {
    throw 'Invalid rank modified last-known-good index in the isolated workspace'
}
if ((Get-FileHash -LiteralPath $snapshotPath -Algorithm SHA256).Hash -cne $verifiedSnapshotSha -or
    (Get-FileHash -LiteralPath $verifiedIndexPath -Algorithm SHA256).Hash -cne $verifiedIndexSha) {
    throw 'Fault injection modified the verified generation output.'
}
Write-Output "Mixed-set rejection preserves index=$before"
$rankCount = if ($hasRanks) { @($snapshot.compositionRanks.options).Count } else { 0 }
Write-Output "Production dry-run PASS: Lane=$lane, Ranks=$rankCount; workspace=$workspace; no public publication"
