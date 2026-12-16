param([Parameter(Mandatory)][string]$RehearsalSourceRoot)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
. (Join-Path $PSScriptRoot 'release-contract-policy.ps1')
function Read-Source([string]$Path) {
    Get-Content -Raw -LiteralPath (Join-Path $RehearsalSourceRoot $Path) | ConvertFrom-Json
}
function Assert-Rejected([scriptblock]$Operation, [string]$Reason) {
    try { & $Operation; throw 'Unexpected acceptance' }
    catch { if ($_.Exception.Message -notlike "$Reason*") { throw } }
}
$catalog = Read-Source 'tft/tft_catalog.json'
$snapshot = Read-Source 'tft_static_snapshot.json'
$manifest = Read-Source 'metadata/DATA_SOURCE_MANIFEST.json'
$resolved = Resolve-TftReleaseContract -Catalog $catalog -Snapshot $snapshot -SourceManifest $manifest
$withRanks = $snapshot.readiness -ceq 'META_COLLECTING'
if ($resolved.stableEligible -or $resolved.releaseState -cne 'PARTIAL' -or $resolved.validationStatus -cne 'PARTIAL_PASS' -or
    $resolved.featureReadiness.catalog -cne 'READY' -or
    (-not $withRanks -and $resolved.featureReadiness.compositions -cne 'COLLECTING')) {
    throw 'The base-only source was not bound to the PARTIAL contract.'
}
if ([string]$snapshot.clusterId -ceq '0') {
    $realm = @($manifest.sources | Where-Object sourceUrl -CEQ 'https://ddragon.leagueoflegends.com/realms/jp.json')[0]
    $selectedPin = $realm.nativeClaims.v
    $realm.nativeClaims.v = '1.2.3'
    Assert-Rejected { Resolve-TftReleaseContract -Catalog $catalog -Snapshot $snapshot -SourceManifest $manifest | Out-Null } 'RIOT_CATALOG_FIRST_REALM_UNVERIFIED'
    $realm.nativeClaims.v = $selectedPin
    $manifest | Add-Member -NotePropertyName rankProofs -NotePropertyValue @()
    Assert-Rejected { Resolve-TftReleaseContract -Catalog $catalog -Snapshot $snapshot -SourceManifest $manifest | Out-Null } 'RIOT_CATALOG_FIRST_NO_CLUSTER_IDENTITY'
    $manifest.PSObject.Properties.Remove('rankProofs')
}
if ($manifest.PSObject.Properties['catalogBinding'] -and $manifest.catalogBinding -ceq 'JP_REALM_STANDARD_ROSTER') {
    $versions = @($manifest.sources | Where-Object sourceUrl -CEQ 'https://ddragon.leagueoflegends.com/api/versions.json')[0]
    $saved = $versions.nativeClaims.listedVersion
    $versions.nativeClaims.listedVersion = '0.0.0'
    Assert-Rejected { Resolve-TftReleaseContract -Catalog $catalog -Snapshot $snapshot -SourceManifest $manifest | Out-Null } 'RIOT_CATALOG_FIRST_REALM_UNLISTED'
    $versions.nativeClaims.listedVersion = $saved
    $manifest.catalogBinding = 'UNVERIFIED'
    Assert-Rejected { Resolve-TftReleaseContract -Catalog $catalog -Snapshot $snapshot -SourceManifest $manifest | Out-Null } 'RIOT_CATALOG_FIRST_PATCH_PIN_MISMATCH'
    $manifest.catalogBinding = 'JP_REALM_STANDARD_ROSTER'
}
$originalReadiness = $snapshot.readiness
$originalTime = $snapshot.catalogSourceTimestampUtc
$snapshot.catalogSourceTimestampUtc = [DateTimeOffset]::UtcNow.ToString('o')
Assert-Rejected { Resolve-TftReleaseContract -Catalog $catalog -Snapshot $snapshot -SourceManifest $manifest | Out-Null } 'RIOT_CATALOG_FIRST_SOURCE_TIME_UNVERIFIED'
$snapshot.catalogSourceTimestampUtc = $originalTime
$originalComps = $snapshot.compositions
if ($withRanks) {
    $rankProof = $manifest.rankProofs[0]
    $previousSet = $rankProof.setId
    $rankProof.setId = 'TFTSet18'
    Assert-Rejected { Resolve-TftReleaseContract -Catalog $catalog -Snapshot $snapshot -SourceManifest $manifest | Out-Null } 'RIOT_RANK_EVIDENCE_MISMATCH'
    $rankProof.setId = $previousSet
    $first = $snapshot.compositions[0]
    $correctSample = $first.sampleCount
    $first.sampleCount = $correctSample + 1
    Assert-Rejected { Resolve-TftReleaseContract -Catalog $catalog -Snapshot $snapshot -SourceManifest $manifest | Out-Null } 'RIOT_RANK_SAMPLE_MISMATCH'
    $first.sampleCount = $correctSample
} else {
    $snapshot.compositions = @([pscustomobject]@{id='previous-set-comp'})
    Assert-Rejected { Resolve-TftReleaseContract -Catalog $catalog -Snapshot $snapshot -SourceManifest $manifest | Out-Null } 'RIOT_CATALOG_FIRST_INVALID_STATE'
}
$snapshot.compositions = $originalComps
$snapshot.readiness = 'META_STABLE'
Assert-Rejected { Resolve-TftReleaseContract -Catalog $catalog -Snapshot $snapshot -SourceManifest $manifest | Out-Null } 'RIOT_CATALOG_FIRST_INVALID_STATE'
$snapshot.readiness = $originalReadiness
$official = @($manifest.sources | Where-Object sourceUrl -Like '*/en_US/tft-champion.json')[0]
$official.responseHash = 'missing'
Assert-Rejected { Resolve-TftReleaseContract -Catalog $catalog -Snapshot $snapshot -SourceManifest $manifest | Out-Null } 'RIOT_CATALOG_FIRST_SOURCE_UNVERIFIED'
Write-Output 'Catalog-first release contract PASS: partial only, old comps rejected, no observation-time substitution, required evidence'
