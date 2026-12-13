$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
. (Join-Path $PSScriptRoot 'statistics-scope-contract.ps1')
. (Join-Path $PSScriptRoot 'publication-reconcile-policy.ps1')

# Use only purpose-built, synthetic data. The production site may itself be
# broken mid-transition and must not be the fixture for this regression.
$root = Split-Path -Parent $PSScriptRoot
$workspace = Join-Path $root ('build/new-set-readiness-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $workspace | Out-Null
foreach ($name in @('tools','schema','config')) {
    Copy-Item -LiteralPath (Join-Path $root $name) -Destination (Join-Path $workspace $name) -Recurse
}
$site = Join-Path $workspace 'site'
$publish = Join-Path $workspace 'tools/publish-data-history.ps1'
$rollback = Join-Path $workspace 'tools/set-latest-version.ps1'
$indexPath = Join-Path $site 'data-index.json'
$qualityPath = Join-Path $site 'data-quality.json'
$scope = Get-TftStatisticsScopeContract

function Write-FixtureJson([string]$Path, [object]$Document) {
    [IO.File]::WriteAllText($Path, ($Document | ConvertTo-Json -Depth 24) + "`n", [Text.UTF8Encoding]::new($false))
}
function Read-FixtureJson([string]$Path) {
    Get-Content -LiteralPath $Path -Raw -Encoding UTF8 | ConvertFrom-Json
}
function New-ReadinessFixture([int]$SetNumber, [string]$Patch, [string]$Revision, [bool]$HaveCompositions) {
    $setId = "TFTSet$SetNumber"
    $source = Join-Path $workspace "source-$SetNumber-$Revision"
    New-Item -ItemType Directory -Force -Path (Join-Path $source 'tft/images'),(Join-Path $source 'metadata') | Out-Null
    $ch = "$setId-fixture-champion"; $tr = "$setId-fixture-trait"; $it = "$setId-fixture-item"; $au = "$setId-fixture-augment"
    $catalog = [ordered]@{
        schemaVersion=1
        set=[ordered]@{ id=$setId; number=$SetNumber; tftPatch=$Patch; nameJa="検証用セット $SetNumber" }
        sourceUniverse=[ordered]@{ setId=$setId; championIds=@($ch); traitIds=@($tr); itemIds=@($it); augmentIds=@($au) }
        champions=@(@{ id=$ch; nameJa='検証用ユニット'; descriptionJa='テスト専用' })
        traits=@(@{ id=$tr; nameJa='検証用特性'; descriptionJa='テスト専用' })
        items=@(@{ id=$it; nameJa='検証用アイテム'; descriptionJa='テスト専用' })
        augments=@(@{ id=$au; nameJa='検証用オーグメント'; descriptionJa='テスト専用' })
    }
    $comps = @(if ($HaveCompositions) {
        @{
            id="fixture-$SetNumber"; recommendedAugments=@(); itemRecommendations=@(@{ itemId=$it })
            finalBoard=@{ source='MetaTFT aggregate positioning'; units=@(@{ id=$ch }) }
            levelBoards=@(@{ level=7; source='MetaTFT options'; units=@(@{ id=$ch }) })
            units=@(@{ id=$ch; recommendedBuild=@(@{ itemId=$it }); itemStats=@(@{ itemId=$it }) })
        }
    })
    $snapshot = [ordered]@{
        schemaVersion=5; setId=$setId; clusterId=$Revision; sourceSummary='Synthetic offline test fixture'
        fetchedAtUtc=[DateTimeOffset]::UtcNow.AddMinutes($SetNumber - 99).ToString('o')
        itemStatBasis='fixture'
        statisticsScope=@{ effective=$scope.preferredScope; candidatePoolTarget=1; qualifiedEffectiveCompositions=$comps.Count }
        compositions=$comps
    }
    $sources = @(foreach ($name in @(
        'Riot TFT patch notes','CommunityDragon TFT Japanese data','CommunityDragon TFT English data',
        'MetaTFT cluster information','MetaTFT augment tiers','MetaTFT composition statistics',
        'MetaTFT Japanese lookup','MetaTFT composition item builds','MetaTFT composition details'
    )) {
        $native = [ordered]@{}; $query = [ordered]@{}
        $url = 'https://fixture.invalid/source'
        switch ($name) {
            'Riot TFT patch notes' { $native.patch=$Patch }
            { $_ -in @('CommunityDragon TFT Japanese data','CommunityDragon TFT English data') } { $native.setId=$setId }
            'MetaTFT cluster information' { $native.setId=$setId; $native.revisionId=$Revision }
            'MetaTFT composition statistics' {
                $native.setId=$setId; $native.revisionId=$Revision
                $query.patchMode='current'; $query.permitFilterAdjustment='false'; $query.rank=$scope.preferredRankFilter
            }
            'MetaTFT Japanese lookup' { $url="https://fixture.invalid/lookups/${setId}_latest_ja_jp.json" }
            { $_ -in @('MetaTFT composition item builds','MetaTFT composition details') } { $query.revisionId=$Revision }
        }
        @{
            sourceName=$name; sourceUrl=$url; setId=$setId; patch=$Patch; revisionId=$Revision
            responseHash=('a' * 64); hashBasis='source-response'; verdict='VERIFIED'; recordCount=1
            nativeClaims=$native; queryClaims=$query
        }
    })
    $evidence = [ordered]@{
        setId=$setId; patch=$Patch; revisionId=$Revision; coherenceStatus='VERIFIED'
        sourceEvidence=@{
            set=@{ value=$setId; status='CROSS_SOURCE_VERIFIED' }
            patch=@{ value=$Patch; status='AUTHORITY_VERIFIED' }
            revision=@{ value=$Revision; status='AUTHORITY_VERIFIED' }
        }
        sources=$sources
    }
    Write-FixtureJson (Join-Path $source 'tft/tft_catalog.json') $catalog
    Write-FixtureJson (Join-Path $source 'tft_static_snapshot.json') $snapshot
    Write-FixtureJson (Join-Path $source 'metadata/DATA_SOURCE_MANIFEST.json') $evidence
    Write-FixtureJson (Join-Path $source 'metadata/CHANGE_SUMMARY.json') @{ schemaVersion=1; testOnly=$true }
    [IO.File]::WriteAllText((Join-Path $source 'metadata/CHANGE_SUMMARY.md'), 'Isolated synthetic test data.')
    [IO.File]::WriteAllBytes((Join-Path $source 'tft/images/shared-fixture.png'), [Convert]::FromBase64String(
        'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+mP2QAAAAASUVORK5CYII='))
    return $source
}

$previewSource = New-ReadinessFixture 99 '99.1' '990' $false
try {
    & $publish -SiteDirectory $site -SourceRoot $previewSource -MetaFingerprint ('2' * 64) -Readiness CATALOG_READY
    throw 'Unexpected initial publication of a partial fixture.'
} catch {
    if ($_.Exception.Message -cne 'A partial candidate cannot be exposed before a validated stable baseline exists.') { throw }
}
if (Test-Path -LiteralPath $indexPath) { throw 'An unverified first run created a public index.' }

$stableSource = New-ReadinessFixture 98 '98.7' '980' $true
& $publish -SiteDirectory $site -SourceRoot $stableSource -MetaFingerprint ('1' * 64) -Readiness META_STABLE
$baseline = Get-TftPublicationVersionPair (Read-FixtureJson $indexPath)
if ($baseline.available.id -cne $baseline.stable.id) { throw 'First valid release did not initialize both pointers.' }

& $publish -SiteDirectory $site -SourceRoot $previewSource -MetaFingerprint ('2' * 64) -Readiness CATALOG_READY
$pair = Get-TftPublicationVersionPair (Read-FixtureJson $indexPath)
$quality = Read-FixtureJson $qualityPath
if ($pair.stable.id -cne $baseline.stable.id -or $pair.available.setId -cne 'TFTSet99' -or
    $pair.available.releaseState -cne 'PARTIAL' -or $pair.available.updateKind -cne 'NEW_SET' -or
    $quality.versionId -cne $pair.available.id -or $quality.qualityState -cne 'CATALOG_ONLY' -or
    $quality.features.catalog -cne 'READY' -or $quality.features.compositions -cne 'COLLECTING' -or $quality.counts.compositions -ne 0) {
    throw 'New catalog must be usable while empty statistics and the stable pointer remain independent.'
}

$beforeRejection = (Get-FileHash -LiteralPath $indexPath).Hash
try {
    & $rollback -SiteDirectory $site -VersionId $pair.available.id
    throw 'Unexpected acceptance of a partial rollback target.'
} catch {
    if ($_.Exception.Message -cnotlike 'Rollback latest may only select a validated STABLE*') { throw }
}
if ((Get-FileHash -LiteralPath $indexPath).Hash -cne $beforeRejection) { throw 'Partial rollback altered the site.' }

& $rollback -SiteDirectory $site -VersionId $pair.stable.id
$restored = Get-TftPublicationVersionPair (Read-FixtureJson $indexPath)
$quality = Read-FixtureJson $qualityPath
if ($restored.available.id -cne $baseline.stable.id -or $restored.stable.id -cne $baseline.stable.id -or
    $quality.versionId -cne $baseline.stable.id -or $quality.features.compositions -cne 'READY') {
    throw 'Rollback did not restore both pointers and quality.'
}

$completeSource = New-ReadinessFixture 99 '99.1' '991' $true
& $publish -SiteDirectory $site -SourceRoot $completeSource -MetaFingerprint ('3' * 64) -Readiness META_STABLE
$promoted = Get-TftPublicationVersionPair (Read-FixtureJson $indexPath)
$quality = Read-FixtureJson $qualityPath
if ($promoted.available.id -cne $promoted.stable.id -or $promoted.stable.setId -cne 'TFTSet99' -or
    $promoted.stable.releaseState -cne 'STABLE' -or $quality.versionId -cne $promoted.stable.id -or
    $quality.features.compositions -cne 'READY') {
    throw 'The fully verified new set did not advance both pointers and the composition quality together.'
}

$validator = Join-Path $workspace 'tools/validate-site.ps1'
& {
    $metrics = @{ blobReads=0 }
    function Get-FileHash {
        param([string]$LiteralPath,[string]$Algorithm='SHA256')
        if ($LiteralPath.Replace('\','/') -clike '*/blobs/*') { $metrics.blobReads++ }
        Microsoft.PowerShell.Utility\Get-FileHash -LiteralPath $LiteralPath -Algorithm $Algorithm
    }
    & $validator -SiteDirectory $site | Out-Null
    if ($metrics.blobReads -ne 1) { throw 'The same content-addressed image must be hashed only once per validation.' }
}
# The old fixture is last. Its incorrect claim must still fail after the
# same shared image has already been verified for the two newer records.
$index = Read-FixtureJson $indexPath
$old = $index.versions[-1]
$manifestPath = Join-Path $site $old.manifestUrl
$manifest = Read-FixtureJson $manifestPath
($manifest.files | Where-Object path -CEQ 'tft/images/shared-fixture.png').sha256 = '0' * 64
Write-FixtureJson $manifestPath $manifest
$old.manifestSha256 = (Get-FileHash -LiteralPath $manifestPath).Hash.ToLowerInvariant()
Write-FixtureJson $indexPath $index
try {
    & $validator -SiteDirectory $site | Out-Null
    throw 'A false hash in an older reference was accepted.'
} catch {
    if ($_.Exception.Message -cne 'Hash mismatch: tft/images/shared-fixture.png') { throw }
}
Write-Output 'New-set readiness E2E passed: safe bootstrap, catalog-first, protected LKG, rollback, and complete release.'
