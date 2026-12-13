param(
    [string]$SnapshotPath = "source/current/tft_static_snapshot.json",
    [string]$CatalogPath = "source/current/tft/tft_catalog.json",
    [string]$RankId = 'DIAMOND_PLUS',
    [switch]$AllowRiotCatalogCandidate,
    [AllowNull()]$SnapshotObject = $null,
    [hashtable]$AssetFileMap = @{}
)

$ErrorActionPreference = "Stop"
. (Join-Path $PSScriptRoot 'board-star-policy.ps1')
Set-StrictMode -Version Latest
. (Join-Path $PSScriptRoot 'statistics-scope-contract.ps1')
. (Join-Path $PSScriptRoot 'composition-rank-contract.ps1')
. (Join-Path $PSScriptRoot 'composition-condition-contract.ps1')
. (Join-Path $PSScriptRoot 'team-planner-contract.ps1')

$repositoryRoot = Split-Path -Parent $PSScriptRoot
$resolvedSnapshot = if ([IO.Path]::IsPathRooted($SnapshotPath)) {
    $SnapshotPath
} else {
    Join-Path $repositoryRoot $SnapshotPath
}
$resolvedCatalog = if ([IO.Path]::IsPathRooted($CatalogPath)) {
    $CatalogPath
} else {
    Join-Path $repositoryRoot $CatalogPath
}

if ($null -eq $SnapshotObject -and -not (Test-Path -LiteralPath $resolvedSnapshot)) {
    throw "Snapshot not found: $resolvedSnapshot"
}
if (-not (Test-Path -LiteralPath $resolvedCatalog)) {
    throw "Catalog not found: $resolvedCatalog"
}

$snapshot = if ($null -ne $SnapshotObject) { $SnapshotObject } else { Get-Content -Raw -Encoding UTF8 -LiteralPath $resolvedSnapshot | ConvertFrom-Json }
$catalog = Get-Content -Raw -Encoding UTF8 -LiteralPath $resolvedCatalog | ConvertFrom-Json
$previewOnly = [bool]($snapshot.PSObject.Properties['localCandidateOnly'] -and $snapshot.localCandidateOnly -eq $true)
$catalogFirstRanked = [bool]($snapshot.PSObject.Properties['sourceProfile'] -and $snapshot.sourceProfile -ceq 'RIOT_DATA_DRAGON_CATALOG_FIRST_V1')
$riotCandidate = $previewOnly -or $catalogFirstRanked
if ($riotCandidate -and (($previewOnly -and -not $AllowRiotCatalogCandidate) -or
        -not $catalog.PSObject.Properties['sourceUniverse'] -or
        $catalog.sourceUniverse.evidenceKind -cne 'RIOT_DATA_DRAGON_CURRENT_SET' -or
        $snapshot.readiness -ne 'META_COLLECTING' -or
        $snapshot.sources.riotDataDragon -cne $catalog.sources.riotDataDragonJa)) {
    throw 'Official-base snapshot is for explicit local candidate validation only.'
}
if ([string]$snapshot.setId -cne [string]$catalog.set.id) { throw 'Snapshot/catalog set mismatch' }
Assert-TftTeamPlannerCodes -Snapshot $snapshot
Assert-CompositionRanks -Snapshot $snapshot -Patch ([string]$catalog.set.tftPatch)
if ($snapshot.PSObject.Properties['compositionRanks']) {
    foreach ($rankDataset in @($snapshot.compositionRanks.datasets)) {
        & $PSCommandPath -SnapshotObject $rankDataset.snapshot -CatalogPath $resolvedCatalog -RankId ([string]$rankDataset.rankId) -AssetFileMap $AssetFileMap -AllowRiotCatalogCandidate:$AllowRiotCatalogCandidate
    }
}
$assetRoot = Split-Path -Parent (Split-Path -Parent $resolvedCatalog)
function Test-CatalogImage([string]$RelativePath) {
    if (-not $RelativePath) { return $false }
    if ($AssetFileMap.Count -gt 0) {
        return $AssetFileMap.ContainsKey($RelativePath) -and (Test-Path -LiteralPath $AssetFileMap[$RelativePath] -PathType Leaf)
    }
    return Test-Path -LiteralPath (Join-Path $assetRoot $RelativePath) -PathType Leaf
}
$catalogEntries = @{}
foreach ($entry in @($catalog.champions) + @($catalog.traits) + @($catalog.items) + @($catalog.augments)) {
    $catalogEntries[$entry.id] = $entry
}
if ([int]$snapshot.schemaVersion -notin @(4,5)) { throw "Unsupported static meta schema" }
if (-not $snapshot.setId) { throw "Missing setId" }
if (-not $snapshot.sources.compositionItemBuilds) { throw "Missing composition item source" }
if (-not $snapshot.sources.compositionDetails) { throw "Missing composition details source" }
if (-not $snapshot.sources.compositionAugmentTiers) { throw "Missing composition augment source" }
if ([int]$snapshot.schemaVersion -ge 5 -and -not $riotCandidate -and -not $snapshot.sources.metaTftJapaneseLookup) { throw "Missing MetaTFT Japanese lookup source" }
if ([int]$snapshot.itemStatBasis.buildSize -ne 3) { throw "Unexpected static meta build size" }
if ([string]$snapshot.itemStatBasis.compositionRankingSource -ne 'MetaTFT comp_details itemNames' -or
    [string]$snapshot.itemStatBasis.compositionRankingMetric -ne 'adoptionRate' -or
    [string]$snapshot.itemStatBasis.compositionRankingDirection -ne 'descending') {
    throw "Composition item ranking must use MetaTFT comp_details item play rate"
}
if ([int]$snapshot.itemStatBasis.excludedUnresolvableRecommendationRows -lt 0) {
    throw "Invalid excluded item recommendation count"
}
if ($snapshot.PSObject.Properties['statisticsScope']) {
    $scope = $snapshot.statisticsScope
    $rankContract = Get-TftStatisticsScopeContract -RankId $RankId
    if ([string]$scope.preferred -ne [string]$rankContract.preferredScope) { throw "Unexpected preferred rank scope" }
    if ([string]$scope.effective -eq 'ALL_RANKS_FALLBACK') { throw "MetaTFT comps page parity forbids the legacy all-rank fallback" }
    if (-not (Test-TftStatisticsScopeName ([string]$scope.effective) -RankId $RankId)) {
        throw "Unexpected effective rank scope"
    }
    if ([int]$scope.minimumCompositionSamples -lt 1 -or [int]$scope.minimumPreferredCompositions -lt 1) {
        throw "Invalid rank fallback thresholds"
    }
    if ([bool]$scope.fallbackAttempted -and -not $scope.fallbackReason) { throw "Rank fallback reason missing" }
    if (-not $scope.PSObject.Properties['pageParity']) { throw "MetaTFT comps page parity contract missing" }
    if ([string]$scope.pageParity.queue -ne '1100' -or [int]$scope.pageParity.days -ne 3 -or [string]$scope.pageParity.sort -ne 'Avg Placement') {
        throw "MetaTFT comps page parity filters do not match the public page"
    }
    if ([double]$scope.pageParity.minimumPickRate -ne 0.01 -or [double]$scope.pageParity.centroidVisibilityMinimum -ne 1.0) {
        throw "MetaTFT comps page visibility thresholds do not match the public page"
    }
    $statsUrl = [string]$snapshot.sources.compositionStats
    if ($statsUrl -notmatch ([Regex]::Escape("rank=$($rankContract.preferredRankFilter)")) -or
        $statsUrl -notmatch 'permit_filter_adjustment=false' -or
        $statsUrl -notmatch 'cluster_id=') {
        throw "MetaTFT composition statistics URL does not match the public comps page"
    }
}

if (-not $snapshot.PSObject.Properties['catalogStatistics']) { throw 'MetaTFT catalog statistics are missing.' }
$catalogStats = $snapshot.catalogStatistics
if ([string]$catalogStats.scope.queue -ne '1100' -or [string]$catalogStats.scope.patch -ne 'current' -or [int]$catalogStats.scope.days -ne 3) {
    throw 'Catalog statistics scope does not match the MetaTFT page contract.'
}
if (-not (Test-TftStatisticsRankFilter ([string]$catalogStats.scope.rank)) -or [string]$catalogStats.scope.displayRank -ne 'Diamond+') {
    throw 'Catalog statistics rank scope is not Diamond+.'
}
foreach ($sourceName in @('unitStatistics','itemStatistics','traitStatistics','unitItemPopularity')) {
    $sourceUrl = [string]$snapshot.sources.$sourceName
    if (-not $sourceUrl -or $sourceUrl -notmatch 'patch=current' -or $sourceUrl -notmatch 'days=3' -or $sourceUrl -notmatch ([Regex]::Escape("rank=$($catalogStats.scope.rank)"))) {
        throw "Catalog statistics source does not preserve the selected scope: $sourceName"
    }
}
$catalogStatIds = @{}
foreach ($kind in @('units','items','traits')) {
    $rows = @($catalogStats.$kind)
    if ($rows.Count -eq 0 -and (-not $riotCandidate -or $kind -ne 'items')) { throw "Catalog statistics category is empty: $kind" }
    $seen = @{}
    foreach ($row in $rows) {
        $id = [string]$row.id
        if (-not $id -or -not $catalogEntries.ContainsKey($id)) { throw "Catalog statistics reference is unresolved: $kind/$id" }
        if ($seen.ContainsKey($id)) { throw "Duplicate catalog statistics ID: $kind/$id" }
        $seen[$id] = $true
        if ([string]$row.tier -notin @('S','A','B','C','D')) { throw "Invalid catalog statistics tier: $kind/$id" }
        if ([double]$row.averagePlacement -lt 1 -or [double]$row.averagePlacement -gt 8) { throw "Catalog statistics placement outside 1-8: $kind/$id" }
        if ([double]$row.winRate -lt 0 -or [double]$row.winRate -gt 1 -or [double]$row.frequency -lt 0) { throw "Catalog statistics rate is invalid: $kind/$id" }
        if ([int64]$row.sampleCount -le 0) { throw "Catalog statistics sample count is invalid: $kind/$id" }
        $catalogStatIds["$kind/$id"] = $true
    }
}
foreach ($augment in @($snapshot.augments)) {
    if ([string]$augment.rarity -notin @('Silver','Gold','Prismatic','')) { throw "Invalid augment rarity: $($augment.id)" }
    foreach ($stage in @($augment.stages) | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) }) {
        if ([string]$stage -notin @('2-1','3-2','4-2')) { throw "Invalid augment stage: $($augment.id)/$stage" }
    }
}

# ConvertFrom-Json can surface a JSON null composition value as a pipeline
# placeholder. Only real composition objects belong in the validation list.
$compositions = @($snapshot.compositions | Where-Object { $_ -is [pscustomobject] })
$readiness = if ($snapshot.PSObject.Properties['readiness']) { [string]$snapshot.readiness } else { 'META_STABLE' }
$isPartial = $readiness -in @('CATALOG_READY', 'META_COLLECTING')
if (-not $isPartial -and $compositions.Count -lt 18) { throw "Expected at least 18 compositions, found $($compositions.Count)" }
if ($isPartial -and $compositions.Count -eq 0) {
    Write-Output "Static meta catalog-only snapshot valid"
    Write-Output "Set=$($snapshot.setId) Readiness=$readiness"
    return
}

$allItemStats = @()
$trustedStatCount = 0
$trustedOptionCount = 0
foreach ($composition in $compositions) {
    Assert-CompositionSituationalContract $composition
    $title = if ($composition.PSObject.Properties['displayNameJa']) { [string]$composition.displayNameJa } else { [string]$composition.name }
    if (-not $composition.id -or -not $title) { throw "Composition identity missing" }
    if ([int]$snapshot.schemaVersion -ge 5 -and (-not $composition.titleKey -or -not $composition.titleSource)) {
        throw "Composition title provenance missing: $($composition.id)"
    }
    if ($riotCandidate -and $composition.titleSource -cne 'MetaTFT comps_data title localized with Riot Data Dragon') {
        throw "Missing official candidate title provenance: $($composition.id)"
    }
    if ($composition.tier -notin @('OP', 'S', 'A', 'B', 'C', 'D')) { throw "Invalid composition tier: $($composition.id)/$($composition.tier)" }
    if ([double]$composition.averagePlacement -lt 1 -or [double]$composition.averagePlacement -gt 8) {
        throw "Composition placement outside 1-8: $($composition.id)"
    }
    if ([int]$snapshot.schemaVersion -ge 5 -and -not $isPartial) {
        if ([string]$composition.titleSource -ne 'MetaTFT comps_data title localized with MetaTFT Japanese lookup') {
            throw "Composition title is not sourced from MetaTFT comps_data: $($composition.id)"
        }
        if ($title -match '\s/\s') {
            throw "Composition title still uses the legacy separator: $($composition.id)/$title"
        }
        $averagePlacement = [double]$composition.averagePlacement
        $expectedTier = if ($averagePlacement -lt 4.25) {
            'S'
        } elseif ($averagePlacement -lt 4.5) {
            'A'
        } elseif ($averagePlacement -lt 4.75) {
            'B'
        } elseif ($averagePlacement -lt 5.0) {
            'C'
        } else {
            'D'
        }
        if ([string]$composition.tier -ne $expectedTier) {
            throw "Composition tier does not match MetaTFT Avg Placement band: $($composition.id)/$($composition.tier)/expected=$expectedTier"
        }
    }
    if ([int]$composition.sampleCount -le 0) { throw "Composition sample count missing: $($composition.id)" }
    $itemRecommendations = @($composition.itemRecommendations)
    if ($itemRecommendations.Count -eq 0 -and -not $isPartial) {
        throw "Composition has no MetaTFT item play-rate ranking: $($composition.id)"
    }
    $recommendationIds = @{}
    $previousAdoptionRate = [double]::PositiveInfinity
    foreach ($recommendation in $itemRecommendations) {
        $recommendationId = [string]$recommendation.itemId
        if (-not $recommendationId -or -not $catalogEntries.ContainsKey($recommendationId)) {
            throw "Composition item recommendation missing from catalog: $($composition.id)/$recommendationId"
        }
        if ($recommendationIds.ContainsKey($recommendationId)) {
            throw "Duplicate composition item recommendation: $($composition.id)/$recommendationId"
        }
        $recommendationIds[$recommendationId] = $true
        $adoptionRate = [double]$recommendation.adoptionRate
        if ($adoptionRate -lt 0 -or $adoptionRate -gt 27) {
            throw "Composition item adoption rate outside the equipable 0-27 range: $($composition.id)/$recommendationId/$adoptionRate"
        }
        if ($adoptionRate -gt $previousAdoptionRate) {
            throw "Composition item recommendations are not adoption-rate descending: $($composition.id)/$recommendationId"
        }
        if ([double]$recommendation.averagePlacement -lt 1 -or [double]$recommendation.averagePlacement -gt 8) {
            throw "Composition item recommendation placement outside 1-8: $($composition.id)/$recommendationId"
        }
        if ([int]$recommendation.sampleCount -le 0) {
            throw "Composition item recommendation sample count missing: $($composition.id)/$recommendationId"
        }
        $recommendationCatalogEntry = $catalogEntries[$recommendationId]
        if (-not (Test-CatalogImage ([string]$recommendationCatalogEntry.image))) {
            throw "Composition item recommendation image missing: $($composition.id)/$recommendationId"
        }
        $previousAdoptionRate = $adoptionRate
    }
    if (-not $composition.rollPlan.label -or [int]$composition.rollPlan.targetLevel -lt 5 -or [int]$composition.rollPlan.targetLevel -gt 9) {
        throw "Composition roll plan missing or invalid: $($composition.id)"
    }
    if ([string]$composition.rollPlan.label -notmatch '^Lv[5-9]リロール$') {
        throw "Composition roll plan label must be compact: $($composition.id)/$($composition.rollPlan.label)"
    }
    if (-not $composition.rollPlan.recommendedRolls -or @($composition.rollPlan.levelTimings).Count -lt 6) {
        throw "Composition reroll count or level timing missing: $($composition.id)"
    }
    $recommendedAugments = @($composition.recommendedAugments)
    if ($recommendedAugments.Count -eq 0 -and -not $isPartial) { throw "No recommended augments: $($composition.id)" }
    foreach ($augment in $recommendedAugments) {
        if ($augment.tier -notin @('S', 'A', 'B')) { throw "Unexpected recommended augment tier: $($composition.id)/$($augment.id)/$($augment.tier)" }
        if (-not $catalogEntries.ContainsKey($augment.id)) { throw "Recommended augment missing from catalog: $($composition.id)/$($augment.id)" }
        if ($composition.PSObject.Properties['boardContract'] -and [string]$augment.rarity -notin @('Silver','Gold','Prismatic')) { throw "Recommended augment rarity missing: $($composition.id)/$($augment.id)" }
    }

    $units = @($composition.units)
    if ($units.Count -eq 0) { throw "Composition has no units: $($composition.id)" }
    $trustedByItem = @{}

    $finalBoardUnits = @($composition.finalBoard.units)
    if ([int]$composition.finalBoard.level -lt 7 -or [int]$composition.finalBoard.level -gt 9) {
        throw "Completed board level must be 7-9: $($composition.id)/Lv$($composition.finalBoard.level)"
    }
    if ($finalBoardUnits.Count -ne [int]$composition.finalBoard.level) {
        throw "Completed board unit count must match its level: $($composition.id)/Lv$($composition.finalBoard.level) [$($finalBoardUnits.Count)]"
    }
    if ([int]$snapshot.schemaVersion -ge 5) {
        $overviewUnitIds = @($composition.overviewUnitIds | ForEach-Object { [string]$_ })
        if ($overviewUnitIds.Count -ne $finalBoardUnits.Count) {
            throw "MetaTFT overview order count mismatch: $($composition.id)"
        }
        $overviewCounts = @{}
        $boardCounts = @{}
        foreach ($id in $overviewUnitIds) { $overviewCounts[$id] = 1 + [int]($overviewCounts[$id]) }
        foreach ($unit in $finalBoardUnits) {
            $id = [string]$unit.id
            $boardCounts[$id] = 1 + [int]($boardCounts[$id])
        }
        foreach ($id in @($overviewCounts.Keys) + @($boardCounts.Keys) | Select-Object -Unique) {
            if ([int]$overviewCounts[$id] -ne [int]$boardCounts[$id]) {
                throw "MetaTFT overview order unit mismatch: $($composition.id)/$id"
            }
        }
    }

    $earlyBoards = if ($composition.PSObject.Properties['earlyBoards']) { @($composition.earlyBoards) } else { @() }
    $boards = @($composition.finalBoard) + @($composition.levelBoards) + $earlyBoards
    if ($composition.PSObject.Properties['boardContract']) {
        if ([string]$composition.boardContract -cne 'METATFT_SHORTLIST_V1') { throw 'Unknown board contract.' }
        if (@($composition.levelBoards | Where-Object source -CNE 'MetaTFT options').Count) { throw 'Final-level and early-board sources were mixed.' }
        foreach ($early in $earlyBoards) {
            if ([string]$early.source -cne 'MetaTFT early_options' -or [double]$early.roundWinRate -lt 0 -or [double]$early.roundWinRate -gt 1) { throw 'Early-board win-rate/source mismatch.' }
        }
    }
    $levels = @($composition.levelBoards | ForEach-Object { [int]$_.level } | Sort-Object -Unique)
    if (@($levels | Where-Object { $_ -lt 4 -or $_ -gt 10 }).Count -gt 0) {
        throw "Composition level board is outside Lv4-Lv10: $($composition.id) [$($levels -join ',')]"
    }
    foreach ($level in $levels) {
        $placements = @($composition.levelBoards | Where-Object { [int]$_.level -eq $level } | ForEach-Object { [double]$_.averagePlacement })
        $sortedPlacements = @($placements | Sort-Object)
        if (($placements -join ',') -ne ($sortedPlacements -join ',')) {
            throw "Board variants must be ordered by average placement: $($composition.id)/Lv$level"
        }
    }
    foreach ($board in $boards) {
        if ($board -ne $composition.finalBoard -and [string]$board.source -notin @('MetaTFT early_options', 'MetaTFT options')) {
            throw "Composition level board must come directly from MetaTFT: $($composition.id)/$($board.source)"
        }
        $boardUnits = @($board.units)
        if ($boardUnits.Count -eq 0) { throw "Composition board has no units: $($composition.id)/Lv$($board.level)" }
        if ([int]$board.sampleCount -le 0) { throw "Composition board sample count missing: $($composition.id)/Lv$($board.level)" }
        $positions = @{}
        foreach ($boardUnit in $boardUnits) {
            if (-not $catalogEntries.ContainsKey($boardUnit.id)) {
                throw "Board unit missing from catalog: $($composition.id)/Lv$($board.level)/$($boardUnit.id)"
            }
            $position = [int]$boardUnit.position
            if ($position -lt 0 -or $position -ge 28) {
                throw "Board position outside 0-27: $($composition.id)/Lv$($board.level)/$position"
            }
            if ($positions.ContainsKey([string]$position)) {
                throw "Duplicate board position: $($composition.id)/Lv$($board.level)/$position"
            }
            if (-not (Test-TftBoardStarLevel ([int]$boardUnit.starLevel) ([int]$catalogEntries[$boardUnit.id].cost))) {
                throw "Unsupported board star target: $($composition.id)/Lv$($board.level)/$($boardUnit.id)/$($boardUnit.starLevel)"
            }
            if ([double]$boardUnit.starRate -lt 0 -or [double]$boardUnit.starRate -gt 1) {
                throw "Board star rate outside 0-1: $($composition.id)/Lv$($board.level)/$($boardUnit.id)"
            }
            $positions[[string]$position] = $true
            $boardCatalogEntry = $catalogEntries[$boardUnit.id]
            if (-not (Test-CatalogImage ([string]$boardCatalogEntry.image))) {
                throw "Board unit image missing: $($composition.id)/Lv$($board.level)/$($boardUnit.id)"
            }
        }
    }
    foreach ($unit in $units) {
        if (-not $unit.id -or -not $unit.name) { throw "Unit identity missing in $($composition.id)" }
        if (-not $catalogEntries.ContainsKey($unit.id)) {
            throw "Composition unit missing from catalog: $($composition.id)/$($unit.id)"
        }
        $unitCatalogEntry = $catalogEntries[$unit.id]
        if (-not (Test-CatalogImage ([string]$unitCatalogEntry.image))) {
            throw "Composition unit image missing: $($composition.id)/$($unit.id)"
        }
        foreach ($recommendedItem in @($unit.recommendedBuild)) {
            if (-not $recommendedItem.itemId -or -not $catalogEntries.ContainsKey([string]$recommendedItem.itemId)) {
                throw "Recommended overview item missing from catalog: $($composition.id)/$($unit.id)/$($recommendedItem.itemId)"
            }
            $recommendedCatalogEntry = $catalogEntries[[string]$recommendedItem.itemId]
            if (-not (Test-CatalogImage ([string]$recommendedCatalogEntry.image))) {
                throw "Recommended overview item image missing: $($composition.id)/$($unit.id)/$($recommendedItem.itemId)"
            }
        }
        foreach ($stat in @($unit.itemStats)) {
            if (-not $stat.itemId -or -not $stat.itemName) { throw "Item identity missing for $($unit.id)" }
            if ([double]$stat.averagePlacement -lt 1 -or [double]$stat.averagePlacement -gt 8) {
                throw "Item placement outside 1-8: $($composition.id)/$($unit.id)/$($stat.itemId)"
            }
            if ([int]$stat.sampleCount -lt [int]$snapshot.itemStatBasis.minimumSamples) {
                throw "Item sample threshold violated: $($composition.id)/$($unit.id)/$($stat.itemId)"
            }
            if (@($stat.bestBuild).Count -eq 0) {
                throw "Best build missing: $($composition.id)/$($unit.id)/$($stat.itemId)"
            }
            foreach ($buildItem in @($stat.bestBuild)) {
                if (-not $catalogEntries.ContainsKey($buildItem.itemId)) {
                    throw "Best-build item missing from catalog: $($composition.id)/$($unit.id)/$($buildItem.itemId)"
                }
                $itemCatalogEntry = $catalogEntries[$buildItem.itemId]
                if (-not (Test-CatalogImage ([string]$itemCatalogEntry.image))) {
                    throw "Best-build item image missing: $($composition.id)/$($unit.id)/$($stat.itemId)"
                }
            }
            if ([int]$stat.sampleCount -ge 250) {
                $trustedStatCount++
                if (-not $trustedByItem.ContainsKey($stat.itemId)) {
                    $trustedByItem[$stat.itemId] = @{ Samples = 0; Holders = 0 }
                }
                $trustedByItem[$stat.itemId].Samples += [int]$stat.sampleCount
                $trustedByItem[$stat.itemId].Holders++
            }
            $allItemStats += $stat
        }
    }
    $compositionTrustedOptions = @(
        $trustedByItem.Values | Where-Object { $_.Holders -ge 2 -or $_.Samples -ge 1000 }
    ).Count
    if ($compositionTrustedOptions -eq 0 -and $trustedByItem.Count -eq 0) {
        throw "No statistics meet the trusted 250-sample threshold: $($composition.id)"
    }
    $trustedOptionCount += if ($compositionTrustedOptions -gt 0) {
        $compositionTrustedOptions
    } else {
        $trustedByItem.Count
    }
}

if ($allItemStats.Count -eq 0 -and -not $isPartial) { throw "No composition item statistics" }

Write-Output "Static meta snapshot valid"
Write-Output "Set=$($snapshot.setId) Compositions=$($compositions.Count) ItemStats=$($allItemStats.Count) MinimumSamples=$($snapshot.itemStatBasis.minimumSamples)"
Write-Output "TrustedStats=$trustedStatCount TrustedOptions=$trustedOptionCount Threshold=250"
Write-Output "Composition unit and recommended-item images are present"
$missingAugmentCompositions = @($compositions | Where-Object { @($_.recommendedAugments).Count -eq 0 }).Count
Write-Output "Roll plans and star targets are present; composition augments available=$($compositions.Count - $missingAugmentCompositions)/$($compositions.Count)"
