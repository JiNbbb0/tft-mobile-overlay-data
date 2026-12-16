param(
    [Parameter(Mandatory)][string]$CandidateDirectory,
    [Parameter(Mandatory)][string]$VerifiedBaselineSite,
    [string]$RankedRehearsalSnapshotPath,
    [string]$ExpectedRevision,
    [switch]$RequireNativeRankPatch,
    [switch]$RiotOnlyCatalog,
    [switch]$ReadWorkspaceSite
)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$root = Split-Path -Parent $PSScriptRoot
. (Join-Path $PSScriptRoot 'patch-detection-policy.ps1')
. (Join-Path $PSScriptRoot 'published-data-contract.ps1')
. (Join-Path $PSScriptRoot 'reference-table-contract.ps1')
. (Join-Path $PSScriptRoot 'riot-item-patch-reference.ps1')
. (Join-Path $PSScriptRoot 'riot-round-reference.ps1')
. (Join-Path $PSScriptRoot 'riot-shop-tier.ps1')
. (Join-Path $PSScriptRoot 'riot-prismatic-quest-reference.ps1')
. (Join-Path $PSScriptRoot 'release-contract-policy.ps1')

$candidate = (Get-Item -LiteralPath $CandidateDirectory).FullName
$baseline = (Get-Item -LiteralPath $VerifiedBaselineSite).FullName
$buildPrefix = (Join-Path $root 'build') + [IO.Path]::DirectorySeparatorChar
if (-not $candidate.StartsWith($buildPrefix, [StringComparison]::OrdinalIgnoreCase) -or
    (-not $baseline.StartsWith($buildPrefix, [StringComparison]::OrdinalIgnoreCase) -and
     -not ($ReadWorkspaceSite -and $baseline -ieq (Join-Path $root 'site')))) {
    throw 'Use an isolated candidate and a verified isolated baseline or the read-only workspace site.'
}
& (Join-Path $PSScriptRoot 'test-riot-catalog-candidate.ps1') -CandidateDirectory $candidate
$report = Get-Content -Raw -LiteralPath (Join-Path $candidate 'candidate-report.json') | ConvertFrom-Json -AsHashtable
$catalog = Get-Content -Raw -LiteralPath (Join-Path $candidate 'tft/tft_catalog.json') | ConvertFrom-Json
$old = Get-TftPublishedDataInputs $baseline -Pointer Stable
$oldAvailable = Get-TftPublishedDataInputs $baseline
Assert-TftSetPatchAlignment -SetId $old.version.setId -Patch $old.version.patch
Assert-TftSetPatchAlignment -SetId $oldAvailable.version.setId -Patch $oldAvailable.version.patch
$set = [string]$catalog.set.id; $patch = [string]$catalog.set.tftPatch
$independentRoster = -not (Test-TftRiotDataDragonPin $set $patch $report.dataDragonVersion)
if ($independentRoster -and ($RiotOnlyCatalog -or -not $RankedRehearsalSnapshotPath)) { throw 'RIOT_ROSTER_REQUIRES_PATCHED_RANKS' }
if ($old.version.id -cne $old.index.latestVersionId -or $old.version.releaseState -cne 'STABLE' -or
    $old.version.validationStatus -cne 'PASS' -or $old.version.sourceAlignment -cne 'VERIFIED' -or
    (Compare-TftReleaseChronology $old.version.setId $old.version.patch $set $patch) -ge 0) { throw 'The verified stable release must be older than the candidate.' }
if ((Compare-TftReleaseChronology $oldAvailable.version.setId $oldAvailable.version.patch $set $patch) -gt 0) {
    throw 'The candidate would replace a newer set or patch.'
}
if ($RiotOnlyCatalog -and ($RankedRehearsalSnapshotPath -or ($ExpectedRevision -and $ExpectedRevision -cne '0'))) {
    throw 'RIOT_CATALOG_FIRST_NO_CLUSTER_IDENTITY'
}

$patchIndexUrl = 'https://teamfighttactics.leagueoflegends.com/ja-jp/news/tags/patch-notes/'
$patchIndexText = (Invoke-WebRequest -Uri $patchIndexUrl -TimeoutSec 20).Content
$activePatch = Resolve-LatestTftPatch -Documents @($patchIndexText)
if ($activePatch -cne $patch) { throw "Candidate patch $patch is not the current Riot patch $activePatch." }
$patchIndexHash = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($patchIndexText))).ToLowerInvariant()
$sameAvailablePatch = $oldAvailable.version.setId -ceq $set -and $oldAvailable.version.patch -ceq $patch
if ($RiotOnlyCatalog) {
    if ($sameAvailablePatch -and [string]$oldAvailable.version.revision -cne '0') {
        Write-Output 'CATALOG_FIRST_REHEARSAL_RESULT=KEEP_VERIFIED'
        Write-Output "CATALOG_FIRST_REHEARSAL_SITE=$baseline"
        return
    }
    $evidenceUrl = 'https://ddragon.leagueoflegends.com/realms/jp.json'
    $response = Invoke-WebRequest -Uri $evidenceUrl -TimeoutSec 20 -MaximumRedirection 0
    $realm = $response.Content | ConvertFrom-Json
    if ((Get-TftOfficialJpRealmPin $realm) -cne [string]$report.dataDragonVersion) { throw 'RIOT_CATALOG_FIRST_REALM_UNVERIFIED' }
    $nativeClaims = [ordered]@{ v=[string]$realm.v; dd=[string]$realm.dd; l=[string]$realm.l; cdn=[string]$realm.cdn }
    $revision = '0' # No MetaTFT cluster claimed. Only CATALOG_READY is legal.
} else {
    $evidenceUrl = 'https://api-hc.metatft.com/tft-comps-api/latest_cluster_info'
    $response = Invoke-WebRequest -Uri $evidenceUrl -TimeoutSec 20
    $cluster = ($response.Content | ConvertFrom-Json).cluster_info
    if ([string]$cluster.tft_set -cne $set -or [string]$cluster.cluster_id -notmatch '^[1-9][0-9]*$' -or
        [string]$cluster.state -cne 'published' -or [bool]$cluster.is_failed -or [bool]$cluster.is_deleted) { throw 'The live cluster does not verify the candidate set.' }
    $revision = [string]$cluster.cluster_id
    if ($ExpectedRevision -and $ExpectedRevision -cne $revision) { throw 'The active MetaTFT cluster changed while preparing the release.' }
    if ($sameAvailablePatch -and [int64]$oldAvailable.version.revision -gt [int64]$revision) { throw 'The candidate would replace a newer revision.' }
    $nativeClaims = [ordered]@{ setId=$set; revisionId=$revision; state=[string]$cluster.state }
}
$evidenceHash = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($response.Content))).ToLowerInvariant()
$patchUrl = [string]$catalog.sources.riotPatch
$modeUrl = $catalog.sources.riotDataDragonJa + 'tft-stage-round-data.json'
$catalogTime = $report.sources[$modeUrl].sourceUpdatedAt
if (-not $catalogTime) { throw 'The official catalog source timestamp is missing.' }
$profile = 'RIOT_DATA_DRAGON_CATALOG_FIRST_V1'
$sources = @(foreach ($pair in $report.sources.GetEnumerator()) {
    $claims = if ($pair.Key -ceq $modeUrl) {
        [ordered]@{ mode=$report.verifiedMode; version=$report.dataDragonVersion; sourceUpdatedAtUtc=$catalogTime }
    } elseif ($pair.Key -ceq $patchUrl) { [ordered]@{ patch=$report.patch } }
    elseif ($pair.Value.Contains('nativeClaims')) { $pair.Value.nativeClaims } else { [ordered]@{} }
    [ordered]@{ sourceUrl=$pair.Key; responseHash=$pair.Value.sha256OfUtf8Text; fetchedAt=$pair.Value.fetchedAtUtc;
        hashBasis='source-response'; verdict='VERIFIED'; nativeClaims=$claims }
})
$now = [DateTime]::UtcNow.ToString('o')
$sources += [ordered]@{ sourceUrl=$patchIndexUrl; responseHash=$patchIndexHash; fetchedAt=$now; hashBasis='source-response'; verdict='VERIFIED'
    nativeClaims=[ordered]@{ patch=$activePatch } }
$sources += [ordered]@{ sourceUrl=$evidenceUrl; responseHash=$evidenceHash; fetchedAt=$now; hashBasis='source-response'; verdict='VERIFIED'; nativeClaims=$nativeClaims }
$manifest = [ordered]@{ schemaVersion=2; sourceProfile=$profile; generatedAt=$now; setId=$set; patch=$patch; revisionId=$revision; coherenceStatus='VERIFIED'
    sourceEvidence=[ordered]@{
        set=[ordered]@{value=$set;status=$(if ($RiotOnlyCatalog) { 'OFFICIAL_EXPORT_VERIFIED' } else { 'CROSS_SOURCE_VERIFIED' })}
        patch=[ordered]@{value=$patch;status='AUTHORITY_VERIFIED'}
        revision=[ordered]@{value=$(if ($RiotOnlyCatalog) { '' } else { $revision });status=$(if ($RiotOnlyCatalog) { 'NOT_COLLECTED' } else { 'AUTHORITY_VERIFIED' })}
    }; sources=$sources }
$snapshot = [ordered]@{ schemaVersion=5; sourceProfile=$profile; setId=$set; clusterId=$revision; fetchedAtUtc=$now
    readiness='CATALOG_READY'; catalogSourceTimestampUtc=$catalogTime; statsUpdatedEpochMs=0; sourceSummary='Riot Data Dragon 公式図鑑の先行版'
    statisticsScope=[ordered]@{ preferred='DIAMOND_PLUS'; effective='DIAMOND_PLUS_LIMITED'; candidatePoolTarget=18; qualifiedEffectiveCompositions=0; implicitFilterAdjustmentAllowed=$false }
    itemStatBasis=[ordered]@{ minimumSamples=50 }
    augments=@($catalog.augments | ForEach-Object { [ordered]@{ id=$_.id; name=$_.nameJa; tier=''; rarity=''; stages=@(); tags=@() } })
    compositions=@() }
if ($RankedRehearsalSnapshotPath) {
    $rankedPath = (Get-Item -LiteralPath $RankedRehearsalSnapshotPath).FullName
    if (-not $rankedPath.StartsWith($candidate + [IO.Path]::DirectorySeparatorChar, [StringComparison]::OrdinalIgnoreCase)) {
        throw 'Ranked rehearsal snapshot must remain in its verified candidate directory.'
    }
    $proof = Get-Content -Raw -LiteralPath "$rankedPath.rank-evidence.json" | ConvertFrom-Json
    if ((Get-FileHash -Algorithm SHA256 -LiteralPath $rankedPath).Hash -ne $proof.snapshotSha256) { throw 'Ranked rehearsal payload SHA mismatch.' }
    $snapshot = Get-Content -Raw -LiteralPath $rankedPath | ConvertFrom-Json -AsHashtable
    if ($snapshot.Contains('localCandidateOnly') -or $snapshot.sourceProfile -cne $profile -or $snapshot.setId -cne $set -or
        [string]$snapshot.clusterId -cne $revision -or $snapshot.compositionRanks.patch -cne $patch -or $snapshot.readiness -cne 'META_COLLECTING') {
        throw 'Ranked simulation has a different identity or is an unverified personal preview.'
    }
    if ($oldAvailable.version.setId -ceq $set -and $oldAvailable.version.patch -ceq $patch -and
        [string]$oldAvailable.version.revision -ceq $revision -and
        [int64]$oldAvailable.snapshot.statsUpdatedEpochMs -gt [int64]$snapshot.statsUpdatedEpochMs) {
        throw 'The candidate would replace newer ranked statistics for this set, patch and revision.'
    }
    $snapshot['catalogSourceTimestampUtc'] = $catalogTime
    $rankNativeRequired = $independentRoster -or $RequireNativeRankPatch -or $old.version.setId -ceq $set -or
        ($oldAvailable.version.setId -ceq $set -and $oldAvailable.version.patch -cne $patch)
    $rankObject = $snapshot | ConvertTo-Json -Depth 40 | ConvertFrom-Json
    Assert-TftRiotRankProofs -Snapshot $rankObject -Patch $patch -Proofs @($proof.ranks) -RequireNativePatch:$rankNativeRequired
    $manifest['rankProofs'] = $proof.ranks
}
if ($oldAvailable.version.setId -ceq $set -and $oldAvailable.version.patch -ceq $patch -and
    $oldAvailable.snapshot.readiness -ceq 'META_COLLECTING' -and -not $RankedRehearsalSnapshotPath) {
    Write-Output 'CATALOG_FIRST_REHEARSAL_RESULT=KEEP_RANKED'
    Write-Output "CATALOG_FIRST_REHEARSAL_SITE=$baseline"
    return
}
$rootStage = Join-Path $root ('build/catalog-first-rehearsals/' + [guid]::NewGuid().ToString('N'))
$source = Join-Path $rootStage 'source'; $site = Join-Path $rootStage 'site'; $metadata = Join-Path $source 'metadata'
New-Item -ItemType Directory -Path $metadata | Out-Null
New-Item -ItemType Directory -Path (Join-Path $source 'tft') | Out-Null
Add-TftVerifiedRiotShopTiers -Catalog $catalog -Report $report -CandidateDirectory $candidate
if ($independentRoster) {
    $manifest['catalogBinding'] = 'JP_REALM_STANDARD_ROSTER'
    $catalog.systemData.referenceTables = @()
    foreach ($unit in $catalog.champions) { $unit.PSObject.Properties.Remove('unlockCondition') }
    foreach ($augment in $catalog.augments) { $augment.descriptionJa = '' }
}
if ($RankedRehearsalSnapshotPath -and $proof.PSObject.Properties['tooltipSha256']) {
    . (Join-Path $PSScriptRoot 'metatft-tooltip-reference.ps1')
    $lookupFile = "$rankedPath.tooltip-source.json"
    if ((Get-FileHash -LiteralPath $lookupFile).Hash -ne $proof.tooltipSha256) { throw 'TOOLTIP_SOURCE_HASH_MISMATCH' }
    try {
        $lookup = Get-Content -Raw -LiteralPath $lookupFile | ConvertFrom-Json
        $counts = Add-MetaTftTooltipReferences -Catalog $catalog -Lookup $lookup
        if ($counts.champions -or $counts.items) {
            $catalog.sources.metaTftTooltipReference | Add-Member NoteProperty sha256 $proof.tooltipSha256
            Write-Output "Reference descriptions: units=$($counts.champions) items=$($counts.items)"
        }
    } catch { Write-Warning "Optional MetaTFT reference skipped: $($_.Exception.Message)" }
}
$catalog.systemData.referenceTables = @($catalog.systemData.referenceTables) + @(
    Get-RiotItemPatchReference -RepositoryRoot $root -SetId $set -Patch $patch -Items $catalog.items
    if (-not $independentRoster) {
        Get-TftVerifiedRiotRoundReference -Catalog $catalog -Report $report -CandidateDirectory $candidate
        Get-TftVerifiedRiotPrismaticQuestReference -RepositoryRoot $root -Catalog $catalog -Report $report -CandidateDirectory $candidate
    }
)
Assert-ReferenceTables @($catalog.systemData.referenceTables) $set $patch
[IO.File]::WriteAllText((Join-Path $source 'tft/tft_catalog.json'), ($catalog | ConvertTo-Json -Depth 30 -Compress))
[IO.File]::WriteAllText((Join-Path $source 'tft_static_snapshot.json'), ($snapshot | ConvertTo-Json -Depth 40 -Compress))
[IO.File]::WriteAllText((Join-Path $metadata 'DATA_SOURCE_MANIFEST.json'), ($manifest | ConvertTo-Json -Depth 14))
& (Join-Path $PSScriptRoot 'validate-data-compatibility.ps1') -SnapshotPath (Join-Path $source 'tft_static_snapshot.json') -CatalogPath (Join-Path $source 'tft/tft_catalog.json')
$fingerprint = & (Join-Path $PSScriptRoot 'get-content-fingerprint.ps1') -CatalogPath (Join-Path $source 'tft/tft_catalog.json') -SnapshotPath (Join-Path $source 'tft_static_snapshot.json') -AssetRoot $candidate
if ($oldAvailable.version.setId -ceq $set -and $oldAvailable.version.patch -ceq $patch -and
    [string]$oldAvailable.version.revision -ceq $revision) {
    $contract = Resolve-TftReleaseContract -Catalog $catalog `
        -Snapshot (Get-Content -Raw -LiteralPath (Join-Path $source 'tft_static_snapshot.json') | ConvertFrom-Json) `
        -SourceManifest (Get-Content -Raw -LiteralPath (Join-Path $metadata 'DATA_SOURCE_MANIFEST.json') | ConvertFrom-Json)
    if ($contract.releaseState -cne 'PARTIAL' -or $contract.validationStatus -cne 'PARTIAL_PASS') { throw 'Invalid staged catalog-first contract.' }
    if ($oldAvailable.version.metaFingerprint -ceq $fingerprint) {
        Write-Output 'CATALOG_FIRST_REHEARSAL_RESULT=NO_CHANGE'
        Write-Output "CATALOG_FIRST_REHEARSAL_SITE=$baseline"
        return
    }
}
Copy-Item -LiteralPath $baseline -Destination $site -Recurse
Copy-Item -LiteralPath (Join-Path $candidate 'tft/images') -Destination (Join-Path $source 'tft') -Recurse
& (Join-Path $PSScriptRoot 'new-change-summary.ps1') -SiteDirectory $site -SourceRoot $source -OutputDirectory $metadata
# Use the regular five-slot window. New candidate, previous candidate, and
# formal stable LKG can be three distinct protected versions.
# Clients below 65 do not protect already-present same-patch compositions
# from a catalog-only candidate. Preserve the normal ranked compatibility.
$minimumAppCode = if ($RiotOnlyCatalog) { Get-TftRiotNoClusterMinimumAppVersionCode } else { 58 }
& (Join-Path $PSScriptRoot 'publish-data-history.ps1') -SiteDirectory $site -SourceRoot $source -MinimumAppVersionCode $minimumAppCode -MetaFingerprint $fingerprint
$staged = Get-TftPublishedDataInputs $site
if ($staged.index.latestStableVersionId -cne $old.version.id -or $staged.index.latestVersionId -cne $old.version.id -or
    $staged.version.setId -cne $set -or $staged.version.releaseState -cne 'PARTIAL' -or $staged.version.readiness -cne $snapshot.readiness) {
    throw 'Dual-pointer catalog-first rehearsal did not preserve stable and stage the verified new catalog.'
}
Write-Output 'CATALOG_FIRST_REHEARSAL_RESULT=STAGED'
Write-Output "CATALOG_FIRST_REHEARSAL_SITE=$site"
