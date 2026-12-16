param(
    [string]$OutputPath = "source/current/tft_static_snapshot.json",
    [string]$Locale = "ja_jp",
    [int]$MinimumCompSamples = 5000,
    [int]$MinimumItemSamples = 50,
    [int]$CompositionLimit = 18,
    [int]$MinimumPreferredCompositions = 18,
    [switch]$AllowPartial,
    [string]$RankId = 'DIAMOND_PLUS',
    [string]$RiotCatalogCandidateDirectory,
    [switch]$ForCatalogFirstRehearsal,
    [hashtable]$ResponseCache = @{}
)

$ErrorActionPreference = "Stop"
Set-StrictMode -Version Latest
. (Join-Path $PSScriptRoot 'id-compatibility-policy.ps1')
. (Join-Path $PSScriptRoot 'metatft-page-parity-policy.ps1')
. (Join-Path $PSScriptRoot 'metatft-item-ranking-policy.ps1')
. (Join-Path $PSScriptRoot 'metatft/canonical-champion-id-contract.ps1')
. (Join-Path $PSScriptRoot 'source-contract.ps1')
. (Join-Path $PSScriptRoot 'patch-detection-policy.ps1')
. (Join-Path $PSScriptRoot 'statistics-scope-contract.ps1')
. (Join-Path $PSScriptRoot 'board-star-policy.ps1')
. (Join-Path $PSScriptRoot 'metatft-board-contract.ps1')
. (Join-Path $PSScriptRoot 'composition-condition-contract.ps1')
. (Join-Path $PSScriptRoot 'team-planner-contract.ps1')

$UserAgent = "TFT-Mobile-Overlay-Data/1.0 public-statistics-refresh"
$MetaTftRobotsUrl = "https://www.metatft.com/robots.txt"
$ClusterInfoUrl = "https://api-hc.metatft.com/tft-comps-api/latest_cluster_info"
$CompsDataUrl = "https://api-hc.metatft.com/tft-comps-api/comps_data"
$CompsStatsBaseUrl = "https://api-hc.metatft.com/tft-comps-api/comps_stats"
$AugmentTiersUrl = "https://api-hc.metatft.com/tft-stat-api/augments_tiers"
$CompAugmentTiersBaseUrl = "https://api-hc.metatft.com/tft-comps-api/comp_augment_tiers"
$UnitStatsBaseUrl = "https://api-hc.metatft.com/tft-stat-api/units"
$ItemStatsBaseUrl = "https://api-hc.metatft.com/tft-stat-api/items_matches"
$TraitStatsBaseUrl = "https://api-hc.metatft.com/tft-stat-api/traits"
$UnitItemsBaseUrl = "https://api-hc.metatft.com/tft-comps-api/unit_items_processed"
$CommunityDragonUrl = "https://raw.communitydragon.org/latest/cdragon/tft/$Locale.json"
$RepositoryRoot = Split-Path -Parent $PSScriptRoot
$ObservationRoot = Join-Path $RepositoryRoot "build/source-observations"
$IdentityEvidenceRoot = Join-Path $RepositoryRoot "build/source-identity-evidence"
$riotCandidate = -not [string]::IsNullOrWhiteSpace($RiotCatalogCandidateDirectory)
if ($ForCatalogFirstRehearsal -and -not $riotCandidate) { throw 'Catalog-first rehearsal requires the verified Riot catalog.' }
$canonicalCatalogPath = Join-Path $RepositoryRoot 'source/current/tft/tft_catalog.json'
if ($riotCandidate) {
    $candidateDir = (Get-Item -LiteralPath $RiotCatalogCandidateDirectory).FullName.TrimEnd('\','/')
    $candidateRoot = (Join-Path $RepositoryRoot 'build/riot-catalog-candidates') + [IO.Path]::DirectorySeparatorChar
    $destination = [IO.Path]::GetFullPath($OutputPath, $RepositoryRoot)
    if (-not $candidateDir.StartsWith($candidateRoot, [StringComparison]::OrdinalIgnoreCase) -or
        -not $destination.StartsWith($candidateDir + [IO.Path]::DirectorySeparatorChar, [StringComparison]::OrdinalIgnoreCase)) {
        throw 'Official-base preview input and output must remain in its non-public candidate directory.'
    }
    $canonicalCatalogPath = Join-Path $candidateDir 'tft/tft_catalog.json'
    $candidateReport = Get-Content -Raw -LiteralPath (Join-Path $candidateDir 'candidate-report.json') | ConvertFrom-Json
    if ($candidateReport.publishable -ne $false -or $candidateReport.state -cne 'RIOT_BASE_CATALOG_CANDIDATE') { throw 'Unverified official-base candidate.' }
}

function Write-SourceObservation {
    param(
        [Parameter(Mandatory = $true)][string]$Url,
        [Parameter(Mandatory = $true)][string]$Text
    )
    New-Item -ItemType Directory -Force -Path $ObservationRoot | Out-Null
    $sha = [Security.Cryptography.SHA256]::Create()
    $urlKey = ($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($Url)) | ForEach-Object { $_.ToString('x2') }) -join ''
    $bytes = [Text.Encoding]::UTF8.GetBytes($Text)
    $responseHash = ($sha.ComputeHash($bytes) | ForEach-Object { $_.ToString('x2') }) -join ''
    $sha.Dispose()
    $record = [ordered]@{
        sourceUrl = $Url
        finalUrl = $Url
        fetchedAt = [DateTime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ')
        responseHash = $responseHash
        bytes = [int64]$bytes.Length
    }
    [IO.File]::WriteAllText(
        (Join-Path $ObservationRoot "$urlKey-$responseHash.json"),
        ($record | ConvertTo-Json) + [Environment]::NewLine,
        [Text.UTF8Encoding]::new($false)
    )
}

function Get-Text {
    param([Parameter(Mandatory = $true)][string]$Url, [int]$MaxTime = 120)

    if ($ResponseCache.ContainsKey($Url)) { return [string]$ResponseCache[$Url] }
    for ($attempt = 1; $attempt -le 3; $attempt++) {
        $lines = & curl.exe -L --fail --silent --show-error --max-time $MaxTime `
            -A $UserAgent $Url
        if ($LASTEXITCODE -eq 0) {
            $text = ($lines -join "`n")
            Write-SourceObservation -Url $Url -Text $text
            $ResponseCache[$Url] = $text
            return $text
        }
        if ($attempt -lt 3) { Start-Sleep -Seconds ([Math]::Pow(2, $attempt - 1)) }
    }
    throw "Request failed after 3 attempts ($LASTEXITCODE): $Url"
}

function Get-Json {
    param([Parameter(Mandatory = $true)][string]$Url, [int]$MaxTime = 120)

    $text = Get-Text -Url $Url -MaxTime $MaxTime
    try {
        $document = $text | ConvertFrom-Json
        $nativeClaims = [ordered]@{}
        if ($document.PSObject.Properties['cluster_info'] -and $document.cluster_info) {
            if ($document.cluster_info.tft_set) { $nativeClaims.setId = [string]$document.cluster_info.tft_set }
            if ($document.cluster_info.cluster_id) { $nativeClaims.revisionId = [string]$document.cluster_info.cluster_id }
        } elseif ($document.PSObject.Properties['tft_set']) {
            if ($document.tft_set) { $nativeClaims.setId = [string]$document.tft_set }
            if ($document.PSObject.Properties['cluster_id'] -and $document.cluster_id) { $nativeClaims.revisionId = [string]$document.cluster_id }
        } elseif ($document.PSObject.Properties['results'] -and $document.results -and $document.results.PSObject.Properties['data']) {
            if ($document.results.data.tft_set) { $nativeClaims.setId = [string]$document.results.data.tft_set }
            if ($document.results.data.cluster_id) { $nativeClaims.revisionId = [string]$document.results.data.cluster_id }
        }
        $queryClaims = [ordered]@{}
        if ($Url -match '(?:[?&])cluster_id=([^&]+)') { $queryClaims.revisionId = [uri]::UnescapeDataString($Matches[1]) }
        if ($Url -match '(?:[?&])patch=([^&]+)') { $queryClaims.patchMode = [uri]::UnescapeDataString($Matches[1]) }
        if ($Url -match '(?:[?&])rank=([^&]+)') { $queryClaims.rank = [uri]::UnescapeDataString($Matches[1]) }
        if ($Url -match '(?:[?&])permit_filter_adjustment=([^&]+)') { $queryClaims.permitFilterAdjustment = [uri]::UnescapeDataString($Matches[1]) }
        if ($nativeClaims.Count -gt 0 -or $queryClaims.Count -gt 0) {
            New-Item -ItemType Directory -Force -Path $IdentityEvidenceRoot | Out-Null
            $sha = [Security.Cryptography.SHA256]::Create()
            try {
                $urlKey = ($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($Url)) | ForEach-Object { $_.ToString('x2') }) -join ''
                $responseHash = ($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($text)) | ForEach-Object { $_.ToString('x2') }) -join ''
            } finally { $sha.Dispose() }
            $evidence = [ordered]@{
                sourceUrl = $Url
                responseHash = $responseHash
                evidenceKind = $(if ($nativeClaims.Count -gt 0) { 'RESPONSE_NATIVE_IDENTITY' } else { 'QUERY_BOUND_RESPONSE' })
                nativeClaims = $nativeClaims
                queryClaims = $queryClaims
                observedAtUtc = [DateTime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ')
            }
            [IO.File]::WriteAllText((Join-Path $IdentityEvidenceRoot "$urlKey-$responseHash.json"), (($evidence | ConvertTo-Json -Depth 8) + "`n"), [Text.UTF8Encoding]::new($false))
        }
        return $document
    } catch {
        throw "Invalid JSON from $Url`: $($_.Exception.Message)"
    }
}

function Get-OptionalCompositionAugmentResults {
    param([string]$Url, [bool]$NeedRecommendations, [hashtable]$Cache)
    if (-not $NeedRecommendations) { return [pscustomobject]@{} }
    # All seven ranks share this optional response (including a failure) for
    # one run. Never reuse a previous run or treat unavailable as rank evidence.
    $key = "optional-composition-augments:$Url"
    if ($Cache.ContainsKey($key)) { return $Cache[$key] }
    try {
        $document = Get-Json -Url $Url
        $results = if ($null -ne $document) { $document.PSObject.Properties['results'] }
        if ($results -and $results.Value -is [pscustomobject]) {
            $checked = [ordered]@{}
            foreach ($entry in $results.Value.PSObject.Properties) {
                if ($entry.Value -isnot [pscustomobject]) { continue }
                $augments = $entry.Value.PSObject.Properties['augments']
                if (-not $augments -or $augments.Value -isnot [array]) { continue }
                $usable = @($augments.Value | Where-Object {
                    $_ -is [pscustomobject] -and $_.PSObject.Properties['id'] -and
                    $_.PSObject.Properties['tier'] -and $_.id -is [string] -and $_.id -and $_.tier -cin @('S','A','B')
                })
                if ($usable.Count) { $checked[$entry.Name] = [pscustomobject]@{ augments=$usable } }
            }
            $Cache[$key] = [pscustomobject]$checked
            return $Cache[$key]
        }
    } catch {
        if ($_.Exception.Message -cnotmatch '^(Request failed after [0-9]+ attempts \([0-9]+\): |Invalid JSON from )') { throw }
    }
    Write-Warning 'Optional comp-specific augment stats are unavailable; keeping current compositions without recommendations.'
    $Cache[$key] = [pscustomobject]@{}
    return $Cache[$key]
}

function Get-PlacementStatistics {
    param(
        [Parameter(Mandatory = $true)][object[]]$Places,
        [Parameter(Mandatory = $true)][double]$GameCount,
        [Parameter(Mandatory = $true)][ValidateSet('UNIT','ITEM','TRAIT')][string]$Kind,
        [string]$ItemType = 'NORMAL',
        [string]$RawItemId = ''
    )

    $placeCounts = @($Places | ForEach-Object { [double]$_ })
    if ($placeCounts.Count -ne 8) { throw "$Kind statistics must contain exactly eight placement buckets." }
    $sampleCount = [double](($placeCounts | Measure-Object -Sum).Sum)
    if ($sampleCount -le 0 -or $GameCount -le 0) { throw "$Kind statistics contain an invalid sample count." }
    $weightedPlacement = 0.0
    for ($index = 0; $index -lt 8; $index++) {
        $weightedPlacement += $placeCounts[$index] * ($index + 1)
    }
    $averagePlacement = $weightedPlacement / $sampleCount
    $frequency = $sampleCount / $GameCount
    $tierScore = switch ($Kind) {
        'UNIT' { 4.5 - $averagePlacement }
        'TRAIT' { 4.5 - $averagePlacement }
        'ITEM' {
            $bonus = 0.5
            $frequencyExponent = 1.0
            if ($ItemType -in @('ARTIFACT','RADIANT','SUPPORT','TRAIT')) {
                $bonus = 0.0
                $frequencyExponent = 0.0
            } elseif ($RawItemId -match '_GenAE') {
                $bonus = 0.125
                $frequencyExponent = 0.125
            } elseif ($ItemType -eq 'EMBLEM') {
                $bonus = 0.125
                $frequencyExponent = 0.25
            } elseif ($RawItemId -match 'ForceOfNature') {
                $bonus = 0.0
                $frequencyExponent = 0.0
            }
            (4.5 - $averagePlacement + $bonus) * [Math]::Pow($frequency, $frequencyExponent)
        }
    }
    $tier = switch ($Kind) {
        'UNIT' {
            if ($tierScore -gt 0.3) { 'S' } elseif ($tierScore -gt 0.1) { 'A' } elseif ($tierScore -gt -0.1) { 'B' } elseif ($tierScore -gt -0.3) { 'C' } else { 'D' }
        }
        'TRAIT' {
            if ($tierScore -gt 0.25) { 'S' } elseif ($tierScore -gt 0) { 'A' } elseif ($tierScore -gt -0.25) { 'B' } elseif ($tierScore -gt -0.5) { 'C' } else { 'D' }
        }
        'ITEM' {
            if ($tierScore -gt 0.3) { 'S' } elseif ($tierScore -gt 0.2) { 'A' } elseif ($tierScore -gt 0.1) { 'B' } elseif ($tierScore -gt 0) { 'C' } else { 'D' }
        }
    }
    return [pscustomobject][ordered]@{
        tier = $tier
        tierScore = [double]$tierScore
        averagePlacement = [double]$averagePlacement
        winRate = [double]($placeCounts[0] / $sampleCount)
        topFourRate = [double](($placeCounts[0] + $placeCounts[1] + $placeCounts[2] + $placeCounts[3]) / $sampleCount)
        frequency = [double]$frequency
        sampleCount = [int64]$sampleCount
    }
}

function Get-MetaTftItemType {
    param([Parameter(Mandatory = $true)][object]$Item)
    $apiName = [string]$Item.apiName
    $tags = @($Item.tags | ForEach-Object { [string]$_ })
    $composition = @($Item.composition | ForEach-Object { [string]$_ })
    if ($apiName -match 'Radiant') { return 'RADIANT' }
    if ($tags -contains 'Artifact') { return 'ARTIFACT' }
    if ($tags -contains 'Support') { return 'SUPPORT' }
    if ($tags -contains 'Emblem' -or $composition -contains 'DA_Component_Spatula' -or $composition -contains 'DA_Component_FryingPan') { return 'EMBLEM' }
    if ($composition.Count -eq 2) { return 'NORMAL' }
    return 'TRAIT'
}

function ConvertTo-ReadableName {
    param([Parameter(Mandatory = $true)][string]$ApiName)

    $name = $ApiName -replace '^TFT\d*_', '' -replace '^TFT_', ''
    $name = $name -replace '_', ' '
    return (($name -creplace '([a-z])([A-Z])', '$1 $2') -replace '\s+', ' ').Trim()
}

function ConvertTo-MetaTftTitlePart {
    param(
        [Parameter(Mandatory = $true)][string]$ApiName,
        [Parameter(Mandatory = $true)][hashtable]$MetaTftNameMap,
        [Parameter(Mandatory = $true)][hashtable]$UnitMap,
        [Parameter(Mandatory = $true)][hashtable]$TraitMap,
        [Parameter(Mandatory = $true)][hashtable]$ItemMap
    )

    if ($MetaTftNameMap.ContainsKey($ApiName)) {
        return [string]$MetaTftNameMap[$ApiName]
    }
    if ($UnitMap.ContainsKey($ApiName)) {
        return [string]$UnitMap[$ApiName].name
    }
    if ($TraitMap.ContainsKey($ApiName)) {
        $localizedName = [string]$TraitMap[$ApiName].name
        # CommunityDragon intentionally gives all Stargazer variants the same
        # base trait name. MetaTFT's composition list appends the variant name.
        $stargazerVariant = switch ($ApiName) {
            'TFT17_Stargazer_Wolf' { '狼' }
            'TFT17_Stargazer_Medallion' { 'メダリオン' }
            'TFT17_Stargazer_Huntress' { '女狩人' }
            'TFT17_Stargazer_Serpent' { '蛇' }
            'TFT17_Stargazer_Shield' { '盾' }
            'TFT17_Stargazer_Fountain' { '泉' }
            'TFT17_Stargazer_Mountain' { '山' }
            default { $null }
        }
        if ($stargazerVariant) {
            return "$localizedName - $stargazerVariant"
        }
        return $localizedName
    }
    if ($ItemMap.ContainsKey($ApiName)) {
        return [string]$ItemMap[$ApiName].name
    }
    return ConvertTo-ReadableName -ApiName $ApiName
}

function ConvertTo-BoardPosition {
    param([Parameter(Mandatory = $true)][string]$Cell)

    if ($Cell -notmatch '^cell_(\d+)$') { return -1 }
    $position = [int]$Matches[1] - 1
    if ($position -lt 0 -or $position -ge 28) { return -1 }
    $sourceRow = [Math]::Floor($position / 7)
    $column = $position % 7
    return [int]((3 - $sourceRow) * 7 + $column)
}

function New-BoardUnits {
    param(
        [Parameter(Mandatory = $true)][string[]]$UnitIds,
        [Parameter(Mandatory = $true)]$Details,
        [Parameter(Mandatory = $true)][hashtable]$UnitMap,
        [Parameter(Mandatory = $true)][hashtable]$StarTargets,
        [Parameter(Mandatory = $true)][hashtable]$CanonicalChampionMap,
        [Parameter(Mandatory = $true)][hashtable]$CanonicalChampionAliases,
        [Parameter(Mandatory = $true)][hashtable]$ChampionNameMap
    )

    $positioningUnits = $Details.positioning.units
    $eligibleUnitIds = @(
        $UnitIds | Where-Object {
            $UnitMap.ContainsKey([string]$_) -and ($riotCandidate -or @($UnitMap[[string]$_].traits).Count -gt 0)
        }
    )
    $positionCandidatesByUnit = @{}
    foreach ($uniqueUnitIdValue in @($eligibleUnitIds | Select-Object -Unique)) {
        $uniqueUnitId = [string]$uniqueUnitIdValue
        $property = $positioningUnits.PSObject.Properties[$uniqueUnitId]
        $candidateList = [System.Collections.Generic.List[object]]::new()
        if ($property) {
            foreach ($positionRow in @($property.Value.positions)) {
                $boardPosition = ConvertTo-BoardPosition -Cell ([string]$positionRow.cell)
                if ($boardPosition -ge 0) {
                    $candidateList.Add([pscustomobject]@{
                        position = [int]$boardPosition
                        count = [int]$positionRow.count
                    })
                }
            }
        }
        $positionCandidatesByUnit[$uniqueUnitId] = @(
            $candidateList.ToArray() | Sort-Object @{ Expression = { -[int]$_.count } }, position
        )
    }

    # MetaTFT includes duplicate champion IDs when a completed board fields
    # multiple copies. Keep each occurrence as an independent board slot.
    $occurrences = @{}
    $instances = @(
        foreach ($unitIdValue in $eligibleUnitIds) {
            $unitId = [string]$unitIdValue
            $occurrence = if ($occurrences.ContainsKey($unitId)) { [int]$occurrences[$unitId] } else { 0 }
            $occurrences[$unitId] = $occurrence + 1
            [pscustomobject]@{
                key = "$unitId#$occurrence"
                unitId = $unitId
                occurrence = $occurrence
            }
        }
    )
    $priorityRows = [System.Collections.Generic.List[object]]::new()
    foreach ($instance in $instances) {
        $unitCandidateRows = @($positionCandidatesByUnit[[string]$instance.unitId])
        $firstCandidate = if ($unitCandidateRows.Count -gt 0) { $unitCandidateRows[0] } else { $null }
        $priorityCount = if ($null -ne $firstCandidate) { [int]$firstCandidate.count } else { 0 }
        $priorityRows.Add([pscustomobject]@{
            instance = $instance
            priorityCount = $priorityCount
        })
    }
    $priority = @(
        $priorityRows.ToArray() |
            Sort-Object @{ Expression = { -[int]$_.priorityCount } }, @{ Expression = { [int]$_.instance.occurrence } } |
            ForEach-Object { $_.instance }
    )
    $occupied = @{}
    $assigned = @{}
    foreach ($instance in $priority) {
        $unitId = [string]$instance.unitId
        $choice = $null
        foreach ($candidate in @($positionCandidatesByUnit[$unitId])) {
            $candidatePosition = [int]$candidate.position
            if (-not $occupied.ContainsKey([string]$candidatePosition)) {
                $choice = $candidate
                break
            }
        }
        if ($choice) {
            $assigned[[string]$instance.key] = [int]$choice.position
            $occupied[[string]$choice.position] = $true
        } else {
            $fallback = 0..27 | Where-Object { -not $occupied.ContainsKey([string]$_) } | Select-Object -First 1
            $assigned[[string]$instance.key] = [int]$fallback
            $occupied[[string]$fallback] = $true
        }
    }

    return @(
        foreach ($instance in $instances) {
            $unitId = [string]$instance.unitId
            $canonicalUnitId = Resolve-MetaTftCanonicalChampionId `
                -SourceId $unitId `
                -CanonicalChampionIds $CanonicalChampionMap `
                -Aliases $CanonicalChampionAliases
            $canonicalName = if ($ChampionNameMap.ContainsKey($canonicalUnitId)) {
                [string]$ChampionNameMap[$canonicalUnitId]
            } else {
                [string]$UnitMap[$unitId].name
            }
            [pscustomobject][ordered]@{
                id = [string]$canonicalUnitId
                name = $canonicalName
                position = [int]$assigned[[string]$instance.key]
                starLevel = if ($StarTargets.ContainsKey([string]$unitId)) { [int]$StarTargets[[string]$unitId].level } else { 0 }
                starRate = if ($StarTargets.ContainsKey([string]$unitId)) { [double]$StarTargets[[string]$unitId].rate } else { 0.0 }
            }
        }
    )
}

function New-BoardReference {
    param(
        [Parameter(Mandatory = $true)][int]$Level,
        [Parameter(Mandatory = $true)][string[]]$UnitIds,
        [Parameter(Mandatory = $true)][string]$Source,
        [Parameter(Mandatory = $true)][double]$AveragePlacement,
        [Parameter(Mandatory = $true)][int]$SampleCount,
        [Parameter(Mandatory = $true)]$Details,
        [Parameter(Mandatory = $true)][hashtable]$UnitMap,
        [Parameter(Mandatory = $true)][hashtable]$StarTargets,
        [Parameter(Mandatory = $true)][hashtable]$CanonicalChampionMap,
        [Parameter(Mandatory = $true)][hashtable]$CanonicalChampionAliases,
        [Parameter(Mandatory = $true)][hashtable]$ChampionNameMap
    )

    return [pscustomobject][ordered]@{
        level = $Level
        source = $Source
        averagePlacement = [double]$AveragePlacement
        sampleCount = $SampleCount
        units = @(New-BoardUnits `
            -UnitIds $UnitIds `
            -Details $Details `
            -UnitMap $UnitMap `
            -StarTargets $StarTargets `
            -CanonicalChampionMap $CanonicalChampionMap `
            -CanonicalChampionAliases $CanonicalChampionAliases `
            -ChampionNameMap $ChampionNameMap)
    }
}

function New-RollPlanResult {
    param(
        [Parameter(Mandatory = $true)][int]$TargetLevel,
        [Parameter(Mandatory = $true)][string]$Source
    )

    $recommendedRolls = switch ($TargetLevel) {
        5 { '目安 10〜15回 / 20〜30G' }
        6 { '目安 15〜20回 / 30〜40G' }
        7 { '目安 15〜25回 / 30〜50G' }
        8 { '目安 10〜20回 / 20〜40G' }
        9 { '目安 5〜10回 / 10〜20G' }
    }
    return [pscustomobject][ordered]@{
        label = "Lv$TargetLevel`リロール"
        targetLevel = $TargetLevel
        recommendedRolls = $recommendedRolls
        levelTimings = @(
            [pscustomobject][ordered]@{ level = 4; stage = '2-1' }
            [pscustomobject][ordered]@{ level = 5; stage = '2-5' }
            [pscustomobject][ordered]@{ level = 6; stage = '3-2' }
            [pscustomobject][ordered]@{ level = 7; stage = '4-1' }
            [pscustomobject][ordered]@{ level = 8; stage = '4-5' }
            [pscustomobject][ordered]@{ level = 9; stage = '5-5' }
        )
        source = "$Source; roll count and level timing are economy heuristics"
    }
}

function New-RollPlan {
    param(
        [Parameter(Mandatory = $true)]$Details,
        [Parameter(Mandatory = $true)]$Composition,
        [Parameter(Mandatory = $true)][hashtable]$UnitMap
    )

    $proCompsProperty = $Details.PSObject.Properties['proComps']
    $proComps = if ($proCompsProperty) { @($proCompsProperty.Value) } else { @() }
    $econTag = @(
        foreach ($proComp in $proComps) {
            $outerContent = $proComp.PSObject.Properties['content']
            if (-not $outerContent) { continue }
            $innerContent = $outerContent.Value.PSObject.Properties['content']
            if (-not $innerContent) { continue }
            $titleImages = $innerContent.Value.PSObject.Properties['titleImages']
            if (-not $titleImages) { continue }
            foreach ($titleImage in @($titleImages.Value)) {
                $apiName = $titleImage.PSObject.Properties['apiName']
                if ($apiName -and [string]$apiName.Value -match '^TFT_Custom_Econ_') {
                    [string]$apiName.Value
                }
            }
        }
    ) | Select-Object -First 1

    switch ([string]$econTag) {
        'TFT_Custom_Econ_Reroll5' { return New-RollPlanResult -TargetLevel 5 -Source 'MetaTFT public guide tag' }
        'TFT_Custom_Econ_Reroll6' { return New-RollPlanResult -TargetLevel 6 -Source 'MetaTFT public guide tag' }
        'TFT_Custom_Econ_Reroll78' {
            $carryId = @($Composition.primaryUnitIds | Where-Object { $UnitMap.ContainsKey([string]$_) }) | Select-Object -First 1
            $carryCost = if ($carryId) { [int]$UnitMap[[string]$carryId].cost } else { 0 }
            if ($carryCost -eq 3) { return New-RollPlanResult -TargetLevel 7 -Source 'MetaTFT guide tag + carry cost' }
            if ($carryCost -eq 4) { return New-RollPlanResult -TargetLevel 8 -Source 'MetaTFT guide tag + carry cost' }
            return New-RollPlanResult -TargetLevel 7 -Source 'MetaTFT public guide tag'
        }
        'TFT_Custom_Econ_Fast9' { return New-RollPlanResult -TargetLevel 9 -Source 'MetaTFT public guide tag' }
        'TFT_Custom_Econ_Fast8' { return New-RollPlanResult -TargetLevel 8 -Source 'MetaTFT public guide tag' }
    }

    $fallbackCarry = @($Composition.primaryUnitIds | Where-Object { $UnitMap.ContainsKey([string]$_) }) | Select-Object -First 1
    $fallbackCost = if ($fallbackCarry) { [int]$UnitMap[[string]$fallbackCarry].cost } else { 4 }
    $targetLevel = switch ($fallbackCost) { 1 { 5 } 2 { 6 } 3 { 7 } 5 { 9 } default { 8 } }
    return New-RollPlanResult -TargetLevel $targetLevel -Source 'Primary carry cost heuristic'
}

$robots = Get-Text -Url $MetaTftRobotsUrl
$siteWideBlock = Test-RobotsSiteWideBlock -RobotsText $robots -UserAgent '*'
if ($siteWideBlock) {
    throw 'MetaTFT robots.txt now contains a site-wide block. Review before refreshing.'
}

$clusterResponse = Get-Json -Url $ClusterInfoUrl
$clusterInfo = $clusterResponse.cluster_info
if (-not $clusterInfo -or -not $clusterInfo.cluster_id -or -not $clusterInfo.tft_set) {
    throw "MetaTFT cluster response is missing cluster_id or tft_set."
}

Start-Sleep -Milliseconds 350
$compsData = Get-Json -Url $CompsDataUrl
$compsDataSet = [string]$compsData.results.data.tft_set
$compsDataClusterId = [int]$compsData.results.data.cluster_id
if (-not $compsData.results.data.cluster_details -or
    $compsDataSet -ne [string]$clusterInfo.tft_set -or
    $compsDataClusterId -ne [int]$clusterInfo.cluster_id) {
    throw "MetaTFT comps_data does not match latest_cluster_info. Refusing a mixed-version snapshot."
}

Start-Sleep -Milliseconds 350
$statisticsScopeContract = Get-TftStatisticsScopeContract -RankId $RankId
$preferredRankFilter = [string]$statisticsScopeContract.preferredRankFilter
$preferredCompsStatsUrl = "$CompsStatsBaseUrl`?queue=1100&patch=current&days=3&rank=$preferredRankFilter&permit_filter_adjustment=false&cluster_id=$($clusterInfo.cluster_id)"
$compsStatsUrl = $preferredCompsStatsUrl
$compsStats = Get-Json -Url $preferredCompsStatsUrl
Assert-MetaTftStatsContract -Stats $compsStats `
    -ExpectedSetId ([string]$clusterInfo.tft_set) `
    -ExpectedClusterId ([int]$clusterInfo.cluster_id) `
    -ExpectedRankFilter $preferredRankFilter `
    -Context "MetaTFT $($statisticsScopeContract.displayName) comps_stats"
$catalogScopeContract = Get-TftStatisticsScopeContract
$catalogStatsQuery = "queue=1100&patch=current&days=3&rank=$($catalogScopeContract.preferredRankFilter)"
$unitStatsUrl = "$UnitStatsBaseUrl`?$catalogStatsQuery"
$itemStatsUrl = "$ItemStatsBaseUrl`?$catalogStatsQuery"
$traitStatsUrl = "$TraitStatsBaseUrl`?$catalogStatsQuery"
$unitItemsUrl = "$UnitItemsBaseUrl`?$catalogStatsQuery"
Start-Sleep -Milliseconds 350
$unitStatsResponse = Get-Json -Url $unitStatsUrl
Start-Sleep -Milliseconds 350
$itemStatsResponse = Get-Json -Url $itemStatsUrl
Start-Sleep -Milliseconds 350
$traitStatsResponse = Get-Json -Url $traitStatsUrl
Start-Sleep -Milliseconds 350
$unitItemsResponse = Get-Json -Url $unitItemsUrl
foreach ($response in @($unitStatsResponse, $itemStatsResponse, $traitStatsResponse, $unitItemsResponse)) {
    if ([string]$response.tft_set -ne [string]$clusterInfo.tft_set) {
        throw "MetaTFT catalog statistics do not match current set $($clusterInfo.tft_set)."
    }
}
$requiredPreferredCompositions = [Math]::Min($CompositionLimit, [Math]::Max(1, $MinimumPreferredCompositions))
$gameCount = Resolve-MetaTftCompositionGameCount -Stats $compsStats -AllowPartial:$AllowPartial
$minimumPagePickRate = 0.01
$playerSlotsPerGame = 8
$effectiveMinimumCompSamples = if ($gameCount -eq 0) { 1 } else { Get-MetaTftPageMinimumSamples `
    -GameCount $gameCount `
    -MinimumPickRate $minimumPagePickRate `
    -PlayerSlotsPerGame $playerSlotsPerGame }
$candidatePoolTarget = $CompositionLimit
$fallbackAttempted = $false
$rankScopeDecision = [pscustomobject][ordered]@{
    effectiveScope = [string]$statisticsScopeContract.preferredScope
    useFallback = $false
    minimumSamples = $effectiveMinimumCompSamples
    qualified = 0
    reason = 'Mirrors the public MetaTFT comps page rank scope and visibility rules; rank fallback is disabled.'
}

Start-Sleep -Milliseconds 350
$compOptionsUrl = "https://api-hc.metatft.com/tft-comps-api/comp_options?cluster_id=$($clusterInfo.cluster_id)"
$compOptions = Get-Json -Url $compOptionsUrl

Start-Sleep -Milliseconds 350
$compBuildsUrl = "https://api-hc.metatft.com/tft-comps-api/comp_builds?cluster_id=$($clusterInfo.cluster_id)"
$compBuilds = Get-Json -Url $compBuildsUrl

$compAugmentTiersUrl = "$CompAugmentTiersBaseUrl`?cluster_id=$($clusterInfo.cluster_id)"
if (-not $riotCandidate) { Start-Sleep -Milliseconds 350 }
$compAugmentResults = Get-OptionalCompositionAugmentResults -Url $compAugmentTiersUrl -NeedRecommendations (-not $riotCandidate) -Cache $ResponseCache

Start-Sleep -Milliseconds 350
$augmentResponse = Get-Json -Url $AugmentTiersUrl

$canonicalCatalog = Get-Content -Raw -Encoding UTF8 -LiteralPath $canonicalCatalogPath | ConvertFrom-Json
if ([string]$canonicalCatalog.set.id -cne [string]$clusterInfo.tft_set) { throw 'Current MetaTFT set does not match the canonical catalog.' }
if ($riotCandidate) {
    if ([string]$canonicalCatalog.sourceUniverse.evidenceKind -cne 'RIOT_DATA_DRAGON_CURRENT_SET' -or
        [string]$candidateReport.setId -cne [string]$canonicalCatalog.set.id -or
        [string]$candidateReport.patch -cne [string]$canonicalCatalog.set.tftPatch) { throw 'Official catalog evidence mismatch.' }
    $metaTftLookupUrl = ''
    $units = @($canonicalCatalog.champions | ForEach-Object {
        [pscustomobject]@{ apiName=$_.id; name=$_.nameJa; cost=$_.cost; traits=@(); assetNames=@() }
    })
    $traits = @($canonicalCatalog.traits | ForEach-Object { [pscustomobject]@{ apiName=$_.id; name=$_.nameJa } })
    $items = @($canonicalCatalog.items | ForEach-Object { [pscustomobject]@{ apiName=$_.id; name=$_.nameJa; tags=@(); composition=@() } })
    $localizedAugments = @($canonicalCatalog.augments | ForEach-Object {
        [pscustomobject]@{ apiName=$_.id; name=$_.nameJa; rarity=''; manual_tags=@(); rounds=@() }
    })
    $setData = [pscustomobject]@{ champions=$units; traits=$traits; augments=@($localizedAugments.apiName) }
    $communityDragon = [pscustomobject]@{ items=@($items) + @($localizedAugments) }
    # These are exact Riot catalog identities, not the unverified PBE lookup.
    $metaTftLookup = [pscustomobject]@{ units=$units; traits=$traits; items=$items; augments=$localizedAugments }
} else {
    Start-Sleep -Milliseconds 350
    $communityDragon = Get-Json -Url $CommunityDragonUrl
    Start-Sleep -Milliseconds 350
    $metaTftLookupUrl = "https://data.metatft.com/lookups/$($clusterInfo.tft_set)_latest_$Locale.json"
    $metaTftLookup = Get-Json -Url $metaTftLookupUrl
    Assert-TftLookupMatchesRelease -Lookup $metaTftLookup -SetId ([string]$clusterInfo.tft_set) -Patch ([string]$canonicalCatalog.set.tftPatch)
    $setData = $communityDragon.setData | Where-Object { $_.mutator -eq $clusterInfo.tft_set } | Select-Object -First 1
    if (-not $setData) { throw "CommunityDragon does not contain mutator $($clusterInfo.tft_set)." }
}

$unitMap = @{}
foreach ($unit in $setData.champions) {
    if ($unit.apiName -and $unit.name) {
        $unitMap[[string]$unit.apiName] = $unit
    }
}
if ($unitMap.Count -lt 40) {
    $rawCatalogPath = Join-Path $RepositoryRoot 'source/current/tft/tft_catalog.json'
    if (-not (Test-Path -LiteralPath $rawCatalogPath -PathType Leaf)) {
        throw "Current-set catalog is unavailable for unit-map recovery: $rawCatalogPath"
    }
    $rawCatalog = Get-Content -Raw -Encoding UTF8 -LiteralPath $rawCatalogPath | ConvertFrom-Json
    foreach ($unit in @($rawCatalog.champions)) {
        if (-not $unit.id -or -not $unit.nameJa) { continue }
        $unitMap[[string]$unit.id] = [pscustomobject]@{
            apiName = [string]$unit.id
            name = [string]$unit.nameJa
            cost = [int]$unit.cost
            traits = @($unit.traits)
        }
    }
    if ($unitMap.Count -lt 40) {
        throw "Current-set unit map is still incomplete after catalog recovery: $($unitMap.Count)"
    }
    Write-Output "Static-meta unit map recovered from the validated current-set catalog: $($unitMap.Count) units"
}

$traitMap = @{}
foreach ($trait in $setData.traits) {
    if ($trait.apiName -and $trait.name) {
        $traitMap[[string]$trait.apiName] = $trait
    }
}

$itemMap = @{}
foreach ($item in $communityDragon.items) {
    if ($item.apiName -and $item.name) {
        $itemMap[[string]$item.apiName] = $item
    }
}

$metaTftTitleNameMap = @{}
$metaTftOverviewCostMap = @{}
foreach ($entry in @($metaTftLookup.traits) + @($metaTftLookup.items)) {
    if ($entry.apiName -and $entry.name) {
        $metaTftTitleNameMap[[string]$entry.apiName] = [string]$entry.name
    }
}
foreach ($unit in @($metaTftLookup.units)) {
    if (-not $unit.name) { continue }
    if ($unit.apiName) {
        $metaTftTitleNameMap[[string]$unit.apiName] = [string]$unit.name
        $metaTftOverviewCostMap[[string]$unit.apiName] = [int]$unit.cost
    }
    foreach ($assetName in @($unit.assetNames)) {
        if ($assetName) {
            $metaTftTitleNameMap[[string]$assetName] = [string]$unit.name
            $metaTftOverviewCostMap[[string]$assetName] = [int]$unit.cost
        }
    }
}
if ($metaTftTitleNameMap.Count -eq 0) {
    throw 'MetaTFT Japanese lookup produced no title mappings.'
}

$canonicalItemIndex = New-TftCanonicalIdIndex -Entries @($canonicalCatalog.items)
$canonicalItemMap = @{}
foreach ($canonicalItem in @($canonicalCatalog.items)) {
    if ($canonicalItem.id) { $canonicalItemMap[[string]$canonicalItem.id] = $canonicalItem }
}
if ($canonicalItemMap.Count -eq 0) { throw 'Canonical item catalog is empty.' }
$canonicalChampionMap = @{}
foreach ($canonicalChampion in @($canonicalCatalog.champions)) {
    if ($canonicalChampion.id) { $canonicalChampionMap[[string]$canonicalChampion.id] = $canonicalChampion }
}
$canonicalChampionAliasResult = New-MetaTftCanonicalChampionAliasIndex `
    -CanonicalChampionIds $canonicalChampionMap `
    -MetaTftUnits @($metaTftLookup.units)
$canonicalChampionAliasMap = $canonicalChampionAliasResult.aliases
$plannerSetId = [string]$clusterInfo.tft_set
$plannerCacheKey = "TEAM_PLANNER_INDEX|$plannerSetId|$Locale"
if (-not $ResponseCache.ContainsKey($plannerCacheKey)) {
    $resolvedIndex = [Collections.Generic.Dictionary[string,int]]::new([StringComparer]::Ordinal)
    $resolvedUrl = ''
    if ($canonicalChampionMap.Count -gt 0) {
        $webPlannerUrl = "https://data.metatft.com/lookups/${plannerSetId}_latest_$Locale.json"
        try {
            $webPlannerLookup = if ($metaTftLookupUrl -ceq $webPlannerUrl) { $metaTftLookup }
                else { Get-Json -Url $webPlannerUrl -MaxTime 20 }
            $resolvedIndex = New-MetaTftTeamPlannerIndex -Lookup $webPlannerLookup `
                -SetId $plannerSetId -ChampionIds @($canonicalChampionMap.Keys)
            if ($resolvedIndex.Count -gt 0) { $resolvedUrl = $webPlannerUrl }
        } catch {
            Write-Warning 'MetaTFT planner lookup could not be verified for this set.'
        }
        if (-not $resolvedUrl) {
            $fallbackPlannerUrl = 'https://raw.communitydragon.org/latest/plugins/rcp-be-lol-game-data/global/default/v1/tftchampions-teamplanner.json'
            try {
                $resolvedIndex = New-TftTeamPlannerIndex -Document (Get-Json -Url $fallbackPlannerUrl -MaxTime 20) `
                    -SetId $plannerSetId -ChampionIds @($canonicalChampionMap.Keys)
                if ($resolvedIndex.Count -gt 0) { $resolvedUrl = $fallbackPlannerUrl }
            } catch {
                Write-Warning 'Team planner codes unavailable: current-set source could not be verified.'
            }
        }
    }
    # One validated lookup (including failure) per rank batch. Never combine ID spaces.
    $ResponseCache[$plannerCacheKey] = @{ index=$resolvedIndex; url=$resolvedUrl }
}
$plannerIndex = $ResponseCache[$plannerCacheKey].index
$plannerUrl = $ResponseCache[$plannerCacheKey].url
Write-Output "MetaTFT champion identity aliases: $($canonicalChampionAliasMap.Count) exact asset aliases; $(@($canonicalChampionAliasResult.ambiguousIds).Count) ambiguous aliases rejected"
$canonicalTraitMap = @{}
foreach ($canonicalTrait in @($canonicalCatalog.traits)) {
    if ($canonicalTrait.id) { $canonicalTraitMap[[string]$canonicalTrait.id] = $canonicalTrait }
}
$metaTftItemMap = @{}
foreach ($metaTftItem in @($metaTftLookup.items)) {
    if ($metaTftItem.apiName -and $metaTftItem.name) { $metaTftItemMap[[string]$metaTftItem.apiName] = $metaTftItem }
}
$metaTftAugmentMap = @{}
foreach ($metaTftAugment in @($metaTftLookup.augments)) {
    if ($metaTftAugment.apiName -and $metaTftAugment.name) { $metaTftAugmentMap[[string]$metaTftAugment.apiName] = $metaTftAugment }
}

function Resolve-CanonicalPublicationItemId([string]$RawId) {
    if (-not $RawId) { throw 'Empty MetaTFT item ID cannot be published.' }
    $sourceName = if ($metaTftItemMap.ContainsKey($RawId)) {
        [string]$metaTftItemMap[$RawId].name
    } elseif ($itemMap.ContainsKey($RawId)) {
        [string]$itemMap[$RawId].name
    } else { '' }
    $resolution = Resolve-TftCanonicalId -Index $canonicalItemIndex -SourceId $RawId -SourceName $sourceName
    if ($resolution.status -in @('EXACT','ALIAS','NAME')) { return [string]$resolution.canonicalId }
    if ($resolution.status -eq 'AMBIGUOUS') {
        throw "AMBIGUOUS_CANONICAL_ITEM_ID raw=$RawId candidates=$($resolution.candidates -join ',')"
    }
    throw "UNRESOLVED_CANONICAL_ITEM_ID raw=$RawId"
}

$activeAugments = @{}
foreach ($augmentId in $setData.augments) {
    $activeAugments[[string]$augmentId] = $true
}

$tierOrder = @{ S = 0; A = 1; B = 2; C = 3; D = 4 }
$augments = foreach ($tierGroup in $augmentResponse.content.content.tierList) {
    $tier = [string]$tierGroup.label
    foreach ($entry in $tierGroup.content) {
        $id = [string]$entry.id
        if (-not $activeAugments.ContainsKey($id) -or -not $itemMap.ContainsKey($id)) {
            continue
        }
        $lookup = if ($metaTftAugmentMap.ContainsKey($id)) { $metaTftAugmentMap[$id] } else { $null }
        $sourceTags = @()
        $tagProperty = $augmentResponse.content.content.tags.PSObject.Properties[$id]
        if ($tagProperty -and $tagProperty.Value) { $sourceTags += @(([string]$tagProperty.Value).Split(',')) }
        if ($lookup) { $sourceTags += @($lookup.manual_tags | ForEach-Object { [string]$_ }) }
        [object[]]$stageValues = if ($lookup) { @($lookup.rounds | ForEach-Object { [string]$_ } | Where-Object { $_ }) } else { @() }
        [pscustomobject][ordered]@{
            id = $id
            name = [string]$itemMap[$id].name
            tier = $tier
            rarity = if ($lookup -and $lookup.rarity) { [string]$lookup.rarity } else { '' }
            stages = $stageValues
            tags = @($sourceTags | Where-Object { $_ } | Sort-Object -Unique)
        }
    }
}
$augments = @($augments | Sort-Object @{ Expression = { $tierOrder[$_.tier] } }, name)
if ($augments.Count -eq 0) {
    throw "No active augments were mapped from MetaTFT to CommunityDragon."
}

$unitGameCount = [double]@($unitStatsResponse.games)[0].count
$itemGameCount = [double]@($itemStatsResponse.games)[0].count
$traitGameCount = [double]@($traitStatsResponse.games)[0].count
if ($unitGameCount -le 0 -or $itemGameCount -le 0 -or $traitGameCount -le 0) {
    throw 'MetaTFT catalog statistics are missing aggregate game counts.'
}

$excludedCatalogItemIds = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
$unitStatistics = foreach ($row in @($unitStatsResponse.results)) {
    $id = [string]$row.unit
    if (-not $canonicalChampionMap.ContainsKey($id)) { continue }
    $metrics = Get-PlacementStatistics -Places @($row.places) -GameCount $unitGameCount -Kind UNIT
    $popularItemIds = @()
    $unitItemsProperty = $unitItemsResponse.units.PSObject.Properties[$id]
    if ($unitItemsProperty) {
        foreach ($popularItem in @($unitItemsProperty.Value.items) | Select-Object -First 5) {
            $rawItemId = [string]$popularItem.itemName
            if (-not $rawItemId -or -not $metaTftItemMap.ContainsKey($rawItemId)) { continue }
            try {
                $popularItemIds += Resolve-CanonicalPublicationItemId -RawId $rawItemId
            } catch {
                [void]$excludedCatalogItemIds.Add($rawItemId)
            }
        }
    }
    [pscustomobject][ordered]@{
        id = $id
        tier = [string]$metrics.tier
        tierScore = [double]$metrics.tierScore
        averagePlacement = [double]$metrics.averagePlacement
        winRate = [double]$metrics.winRate
        topFourRate = [double]$metrics.topFourRate
        frequency = [double]$metrics.frequency
        sampleCount = [int64]$metrics.sampleCount
        popularItemIds = @($popularItemIds | Select-Object -Unique)
    }
}
$unitStatistics = @($unitStatistics | Sort-Object @{ Expression = { [double]$_.tierScore }; Descending = $true }, id)

$itemStatGroups = @{}
foreach ($row in @($itemStatsResponse.results)) {
    $rawId = [string]$row.itemName
    if (-not $metaTftItemMap.ContainsKey($rawId)) { continue }
    try {
        $canonicalId = Resolve-CanonicalPublicationItemId -RawId $rawId
    } catch {
        [void]$excludedCatalogItemIds.Add($rawId)
        continue
    }
    if (-not $canonicalItemMap.ContainsKey($canonicalId)) { continue }
    # Official export has no recipe/category parity. Do not assign a fake category or item tier.
    if ($riotCandidate) { continue }
    $itemType = Get-MetaTftItemType -Item $metaTftItemMap[$rawId]
    if (-not $itemStatGroups.ContainsKey($canonicalId)) {
        $itemStatGroups[$canonicalId] = [pscustomobject]@{
            places = [double[]]::new(8)
            sourceIds = [Collections.Generic.List[string]]::new()
            types = [Collections.Generic.List[string]]::new()
            popularUnitIds = [Collections.Generic.List[string]]::new()
        }
    }
    $group = $itemStatGroups[$canonicalId]
    $rawPlaces = @($row.places | ForEach-Object { [double]$_ })
    if ($rawPlaces.Count -ne 8) { throw "Item statistics must contain eight placement buckets: $rawId" }
    for ($index = 0; $index -lt 8; $index++) { $group.places[$index] += $rawPlaces[$index] }
    $group.sourceIds.Add($rawId)
    $group.types.Add($itemType)
    $itemUnitsProperty = $unitItemsResponse.itemNames.PSObject.Properties[$rawId]
    if ($itemUnitsProperty) {
        foreach ($popularUnit in @($itemUnitsProperty.Value.units) | Select-Object -First 5) {
            $unitId = [string]$popularUnit.unit
            if ($canonicalChampionMap.ContainsKey($unitId)) { $group.popularUnitIds.Add($unitId) }
        }
    }
}
$itemStatistics = foreach ($canonicalId in $itemStatGroups.Keys) {
    $group = $itemStatGroups[$canonicalId]
    $itemType = @($group.types | Group-Object | Sort-Object @{ Expression = { $_.Count }; Descending = $true }, Name | Select-Object -First 1)[0].Name
    $rawItemId = @($group.sourceIds | Sort-Object | Select-Object -First 1)[0]
    $metrics = Get-PlacementStatistics -Places @($group.places) -GameCount $itemGameCount -Kind ITEM -ItemType $itemType -RawItemId $rawItemId
    [pscustomobject][ordered]@{
        id = $canonicalId
        sourceIds = @($group.sourceIds | Sort-Object -Unique)
        type = $itemType
        tier = [string]$metrics.tier
        tierScore = [double]$metrics.tierScore
        averagePlacement = [double]$metrics.averagePlacement
        placementDelta = [double](-1.0 * $metrics.tierScore)
        winRate = [double]$metrics.winRate
        topFourRate = [double]$metrics.topFourRate
        frequency = [double]$metrics.frequency
        sampleCount = [int64]$metrics.sampleCount
        popularUnitIds = @($group.popularUnitIds | Select-Object -Unique | Select-Object -First 5)
    }
}
$itemStatistics = @($itemStatistics | Sort-Object @{ Expression = { [double]$_.tierScore }; Descending = $true }, id)

$traitGroups = @{}
$catalogTraitsByLength = @($canonicalCatalog.traits | Sort-Object { ([string]$_.id).Length } -Descending)
foreach ($row in @($traitStatsResponse.results)) {
    $rawId = [string]$row.trait
    $catalogTrait = $catalogTraitsByLength | Where-Object {
        $id = [string]$_.id
        $rawId -eq $id -or $rawId.StartsWith("${id}_", [StringComparison]::Ordinal)
    } | Select-Object -First 1
    if (-not $catalogTrait) { continue }
    $id = [string]$catalogTrait.id
    if (-not $traitGroups.ContainsKey($id)) {
        $traitGroups[$id] = [pscustomobject]@{ places = [double[]]::new(8); variations = [Collections.Generic.List[object]]::new() }
    }
    $group = $traitGroups[$id]
    $rawPlaces = @($row.places | ForEach-Object { [double]$_ })
    if ($rawPlaces.Count -ne 8) { throw "Trait statistics must contain eight placement buckets: $rawId" }
    for ($index = 0; $index -lt 8; $index++) { $group.places[$index] += $rawPlaces[$index] }
    $suffix = $rawId.Substring($id.Length).TrimStart('_')
    $level = 0
    [void][int]::TryParse(($suffix -split '_')[0], [ref]$level)
    $variationMetrics = Get-PlacementStatistics -Places $rawPlaces -GameCount $traitGameCount -Kind TRAIT
    $group.variations.Add([pscustomobject][ordered]@{
        sourceId = $rawId
        level = $level
        averagePlacement = [double]$variationMetrics.averagePlacement
        winRate = [double]$variationMetrics.winRate
        frequency = [double]$variationMetrics.frequency
        sampleCount = [int64]$variationMetrics.sampleCount
    })
}
$traitStatistics = foreach ($id in $traitGroups.Keys) {
    $group = $traitGroups[$id]
    $metrics = Get-PlacementStatistics -Places @($group.places) -GameCount $traitGameCount -Kind TRAIT
    [pscustomobject][ordered]@{
        id = [string]$id
        tier = [string]$metrics.tier
        tierScore = [double]$metrics.tierScore
        averagePlacement = [double]$metrics.averagePlacement
        winRate = [double]$metrics.winRate
        topFourRate = [double]$metrics.topFourRate
        frequency = [double]$metrics.frequency
        sampleCount = [int64]$metrics.sampleCount
        variations = @($group.variations | Sort-Object level, sourceId)
    }
}
$traitStatistics = @($traitStatistics | Sort-Object @{ Expression = { [double]$_.tierScore }; Descending = $true }, id)
if ($unitStatistics.Count -eq 0 -or (-not $riotCandidate -and $itemStatistics.Count -eq 0) -or $traitStatistics.Count -eq 0) {
    throw "MetaTFT catalog statistics mapping is empty: units=$($unitStatistics.Count) items=$($itemStatistics.Count) traits=$($traitStatistics.Count)"
}

$clusters = @{}
foreach ($property in $compsData.results.data.cluster_details.PSObject.Properties) {
    $cluster = $property.Value
    $clusters[[string]$property.Name] = $cluster
}

$compositionCandidates = foreach ($stats in @($compsStats.results)) {
    $clusterId = [string]$stats.cluster
    if (-not $clusterId -or $clusterId -eq '-1') {
        continue
    }
    if (-not $clusters.ContainsKey($clusterId)) {
        continue
    }
    $places = @($stats.places)
    if ($places.Count -lt 9) {
        continue
    }
    $sampleCount = [int]$places[8]
    if ($sampleCount -lt $effectiveMinimumCompSamples) {
        continue
    }
    $placementSum = 0.0
    for ($placeIndex = 0; $placeIndex -lt 8; $placeIndex++) {
        $placementSum += ($placeIndex + 1) * [double]$places[$placeIndex]
    }
    $averagePlacement = $placementSum / $sampleCount

    $cluster = $clusters[$clusterId]
    $centroidMaximum = @($cluster.centroid | Measure-Object -Maximum).Maximum
    if ($null -eq $centroidMaximum -or -not (Test-MetaTftPageCompositionVisible `
        -SampleCount $sampleCount `
        -CentroidMaximum ([double]$centroidMaximum) `
        -MinimumSamples $effectiveMinimumCompSamples `
        -CentroidVisibilityMinimum 1.0)) {
        continue
    }
    $nameParts = foreach ($part in @($cluster.name)) {
        $id = [string]$part.name
        ConvertTo-MetaTftTitlePart -ApiName $id -MetaTftNameMap $metaTftTitleNameMap -UnitMap $unitMap -TraitMap $traitMap -ItemMap $itemMap
    }
    # comps_data is the source used by MetaTFT's live composition list. Preserve
    # its current title-part order; latest_cluster_info can lag behind these
    # user-facing names even when the cluster id has not changed.
    $name = (@($nameParts | Where-Object { $_ } | Select-Object -Unique) -join ' ')
    if (-not $name) { continue }

    $boardUnitIds = @(
        ([string]$cluster.units_string -split ',\s*') |
            Where-Object { $unitMap.ContainsKey($_) -and ($riotCandidate -or @($unitMap[$_].traits).Count -gt 0) } |
            Select-Object -First 9
    )
    $overviewCostRows = @(
        for ($unitIndex = 0; $unitIndex -lt $boardUnitIds.Count; $unitIndex++) {
            $unitId = [string]$boardUnitIds[$unitIndex]
            if (-not $metaTftOverviewCostMap.ContainsKey($unitId)) {
                throw "MetaTFT overview order has no cost for unit: $unitId"
            }
            [pscustomobject]@{
                id = $unitId
                cost = [int]$metaTftOverviewCostMap[$unitId]
                sourceIndex = $unitIndex
            }
        }
    )
    # MetaTFT desktop first orders the row by unit cost (high to low), then
    # performs a stable carry sort using the exact comp_data.builds order.
    $costOrderedUnitIds = @(
        $overviewCostRows |
            Sort-Object @{ Expression = { -[int]$_.cost } }, sourceIndex |
            ForEach-Object { [string]$_.id }
    )
    $buildUnitIds = @(
        @($cluster.builds) |
            ForEach-Object { [string]$_.unit } |
            Where-Object { $_ -and $_ -in $costOrderedUnitIds } |
            Select-Object -Unique
    )
    $overviewUnitIds = @(
        @($buildUnitIds)
        @($costOrderedUnitIds | Where-Object { $_ -notin $buildUnitIds })
    )

    [pscustomobject][ordered]@{
        id = $clusterId
        displayNameJa = $name
        titleSource = if ($riotCandidate) { 'MetaTFT comps_data title localized with Riot Data Dragon' } else { 'MetaTFT comps_data title localized with MetaTFT Japanese lookup' }
        titleKey = (@($cluster.name) | ForEach-Object { [string]$_.name } | Where-Object { $_ }) -join '|'
        averagePlacement = [double]$averagePlacement
        sampleCount = $sampleCount
        boardUnitIds = @($boardUnitIds)
        overviewUnitIds = @($overviewUnitIds)
        unitIds = @($boardUnitIds | Select-Object -Unique)
        primaryUnitIds = @(
            @($cluster.name) |
                ForEach-Object { [string]$_.name } |
                Where-Object { $unitMap.ContainsKey([string]$_) } |
                Select-Object -Unique
        )
        # Exact per-unit builds rendered by MetaTFT's composition overview.
        # These are intentionally separate from the full item-stat rows used
        # by the optimizer and ranking screens.
        overviewBuilds = @($cluster.builds)
        situationalRequirements = @(Get-CompositionSituationalRequirements -Cluster $cluster -ItemLookup $metaTftItemMap -AugmentLookup $metaTftAugmentMap)
    }
}
$effectiveQualifiedCompositions = @($compositionCandidates).Count
$preferredQualifiedCompositions = $effectiveQualifiedCompositions
$rankScopeDecision.qualified = $effectiveQualifiedCompositions
$rankScopeDecision.effectiveScope = if ($effectiveQualifiedCompositions -lt $requiredPreferredCompositions) { [string]$statisticsScopeContract.limitedScope } else { [string]$statisticsScopeContract.preferredScope }
Write-Output "Composition page parity: Scope=$($rankScopeDecision.effectiveScope) Games=$([int]$gameCount) MinimumSamples=$effectiveMinimumCompSamples Visible=$effectiveQualifiedCompositions Display=$requiredPreferredCompositions"
$compositionCandidates = @(
    $compositionCandidates |
        Sort-Object averagePlacement, @{ Expression = { -$_.sampleCount } } |
        Select-Object -First $CompositionLimit
)
if ($compositionCandidates.Count -eq 0 -and -not $AllowPartial) {
    throw "No compositions met the adaptive minimum sample threshold of $effectiveMinimumCompSamples."
}
for ($compositionIndex = 0; $compositionIndex -lt $compositionCandidates.Count; $compositionIndex++) {
    # Mirrors MetaTFT's unadjusted Avg Placement tier bands. Conditional item,
    # augment, portal, or supporter filters can change the website tier for an
    # individual browser session; the public default list uses these bands.
    $averagePlacement = [double]$compositionCandidates[$compositionIndex].averagePlacement
    $tier = if ($averagePlacement -lt 4.25) {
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
    $compositionCandidates[$compositionIndex] | Add-Member -NotePropertyName tier -NotePropertyValue $tier
}

$totalItemStats = 0
$totalItemRecommendations = 0
$excludedUnresolvableItemRecommendations = 0
$compositions = @(foreach ($composition in $compositionCandidates) {
    Start-Sleep -Milliseconds 350
    $compDetailsUrl = "https://api-hc.metatft.com/tft-comps-api/comp_details?comp=$($composition.id)&cluster_id=$($clusterInfo.cluster_id)"
    $detailsResponse = Get-Json -Url $compDetailsUrl
    $details = $detailsResponse.results
    if (-not $details -or -not $details.positioning -or -not $details.early_options -or -not $details.options) {
        if ($AllowPartial) { continue }
        throw "MetaTFT comp_details response is incomplete for composition $($composition.id)."
    }
    $starTargets = New-StarTargets -Details $details -UnitMap $unitMap
    $rollPlan = New-RollPlan -Details $details -Composition $composition -UnitMap $unitMap
    if ([int]$rollPlan.targetLevel -le 7) {
        foreach ($primaryUnitId in @($composition.primaryUnitIds)) {
            if (-not $unitMap.ContainsKey([string]$primaryUnitId)) { continue }
            $existingTarget = $starTargets[[string]$primaryUnitId]
            $starTargets[[string]$primaryUnitId] = [pscustomobject]@{
                level = 3
                rate = if ($existingTarget) { [double]$existingTarget.rate } else { 0.0 }
            }
        }
    }

    $compAugmentProperty = $compAugmentResults.PSObject.Properties[[string]$composition.id]
    $recommendedAugments = @(
        if ($compAugmentProperty) {
            $compAugmentProperty.Value.augments |
                Where-Object {
                    $_.tier -in @('S', 'A', 'B') -and -not $riotCandidate -and
                    $activeAugments.ContainsKey([string]$_.id) -and
                    $itemMap.ContainsKey([string]$_.id)
                } |
                ForEach-Object {
                    [pscustomobject][ordered]@{
                        id = [string]$_.id
                        name = [string]$itemMap[[string]$_.id].name
                        tier = [string]$_.tier
                        rarity = if ($metaTftAugmentMap.ContainsKey([string]$_.id)) { [string]$metaTftAugmentMap[[string]$_.id].rarity } else { '' }
                    }
                }
        }
    )
    if ($compAugmentProperty -and $recommendedAugments.Count -lt 3) {
        Write-Warning "MetaTFT currently exposes only $($recommendedAugments.Count) comp-specific augment(s) for composition $($composition.id); preserving the source result without generic padding."
    }

    # MetaTFT's composition detail renders the item list in descending `pcnt`
    # order (the UI labels this as item play rate). Keep this composition-wide
    # ranking separate from per-unit three-item-build correlations: the former
    # answers "which items are most commonly adopted in this comp", while the
    # latter answers "which holder performs best with the selected item".
    $itemRecommendations = @(
        foreach ($itemRow in @($details.itemNames)) {
            $rawItemId = [string]$itemRow.itemNames
            $sampleCount = [int]$itemRow.count
            $averagePlacement = [double]$itemRow.avg
            $adoptionRate = [double]$itemRow.pcnt
            if (-not $rawItemId -or $sampleCount -le 0) { continue }
            if ($rawItemId -match '(?i)Augment$') {
                # comp_details can expose augment-granted item aliases beside
                # the equipable item. The app ranks equipable items only.
                continue
            }
            if ($averagePlacement -lt 1.0 -or $averagePlacement -gt 8.0) {
                throw "MetaTFT item recommendation placement is outside 1-8 for $($composition.id)/$rawItemId."
            }
            if ($adoptionRate -lt 0.0 -or $adoptionRate -gt 27.0) {
                throw "MetaTFT item recommendation adoption rate is outside the equipable 0-27 range for $($composition.id)/$rawItemId."
            }
            $canonicalItemId = try {
                Resolve-CanonicalPublicationItemId -RawId $rawItemId
            } catch {
                if ($_.Exception.Message -match '^(AMBIGUOUS|UNRESOLVED)_CANONICAL_ITEM_ID') {
                    $excludedUnresolvableItemRecommendations++
                    Write-Warning "MetaTFT item play-rate row excluded because its canonical ID is not uniquely resolvable: comp=$($composition.id) raw=$rawItemId"
                    continue
                }
                throw
            }
            [pscustomobject][ordered]@{
                itemId = $canonicalItemId
                itemName = [string]$canonicalItemMap[$canonicalItemId].nameJa
                adoptionRate = [double]$adoptionRate
                averagePlacement = [double]$averagePlacement
                sampleCount = $sampleCount
            }
        }
    )
    $itemRecommendations = @(
        Sort-MetaTftCompositionItemRanking `
            -Rows $itemRecommendations `
            -CompositionId ([string]$composition.id) `
            -AllowEmpty:$AllowPartial
    )
    $totalItemRecommendations += $itemRecommendations.Count

    $buildProperty = $compBuilds.results.PSObject.Properties[[string]$composition.id]
    $buildRows = if ($buildProperty) { @($buildProperty.Value.builds) } else { @() }

    $units = foreach ($unitId in $composition.unitIds) {
        $aggregates = @{}
        $unitBuilds = @(
            $buildRows | Where-Object {
                [string]$_.unit -eq $unitId -and
                [int]$_.num_items -eq 3 -and
                [int]$_.count -gt 0 -and
                [double]$_.avg -gt 0
            }
        )

        foreach ($build in $unitBuilds) {
            $count = [int]$build.count
            $averagePlacement = [double]$build.avg
            try {
                $fullBuildItemIds = @(
                    @($build.buildName) | Where-Object { $_ } |
                        ForEach-Object { Resolve-CanonicalPublicationItemId -RawId ([string]$_) }
                )
            } catch {
                if ($riotCandidate -and $_.Exception.Message -match '^(AMBIGUOUS|UNRESOLVED)_CANONICAL_ITEM_ID') { continue }
                throw
            }
            $buildItemIds = @($fullBuildItemIds | Select-Object -Unique)
            foreach ($itemId in $buildItemIds) {
                if (-not $aggregates.ContainsKey($itemId)) {
                    $aggregates[$itemId] = [ordered]@{
                        sampleCount = 0
                        weightedPlacement = 0.0
                        bestBuildSampleCount = 0
                        bestBuildItemIds = @()
                    }
                }
                $aggregate = $aggregates[$itemId]
                $aggregate.sampleCount += $count
                $aggregate.weightedPlacement += $averagePlacement * $count
                if ($count -gt $aggregate.bestBuildSampleCount) {
                    $aggregate.bestBuildSampleCount = $count
                    $aggregate.bestBuildItemIds = @($fullBuildItemIds)
                }
            }
        }

        $itemStats = foreach ($itemId in $aggregates.Keys) {
            $aggregate = $aggregates[$itemId]
            if ($aggregate.sampleCount -lt $MinimumItemSamples) {
                continue
            }
            $itemAverage = $aggregate.weightedPlacement / $aggregate.sampleCount
            [pscustomobject][ordered]@{
                itemId = [string]$itemId
                itemName = [string]$canonicalItemMap[$itemId].nameJa
                averagePlacement = [double]$itemAverage
                placementDelta = [double]($itemAverage - [double]$composition.averagePlacement)
                sampleCount = [int]$aggregate.sampleCount
                bestBuildSampleCount = [int]$aggregate.bestBuildSampleCount
                bestBuild = @(
                    foreach ($buildItemId in $aggregate.bestBuildItemIds) {
                        [pscustomobject][ordered]@{
                            itemId = [string]$buildItemId
                            itemName = [string]$canonicalItemMap[$buildItemId].nameJa
                        }
                    }
                )
            }
        }
        $itemStats = @(
            $itemStats |
                Sort-Object averagePlacement, @{ Expression = { -$_.sampleCount } }, itemName
        )
        $totalItemStats += $itemStats.Count

        $overviewBuildRow = @(
            @($composition.overviewBuilds) |
                Where-Object {
                    [string]$_.unit -eq $unitId -and
                    [int]$_.num_items -eq 3
                } |
                Select-Object -First 1
        )
        $recommendedBuild = @(
            if ($overviewBuildRow.Count -gt 0) {
                try {
                    $ids = @($overviewBuildRow[0].buildName | Where-Object { $_ } |
                        ForEach-Object { Resolve-CanonicalPublicationItemId -RawId ([string]$_) })
                    foreach ($canonicalItemId in $ids) {
                        [pscustomobject][ordered]@{ itemId=$canonicalItemId; itemName=[string]$canonicalItemMap[$canonicalItemId].nameJa }
                    }
                } catch {
                    if (-not $riotCandidate -or $_.Exception.Message -notmatch '^(AMBIGUOUS|UNRESOLVED)_CANONICAL_ITEM_ID') { throw }
                }
            }
        )
        $canonicalUnitId = Resolve-MetaTftCanonicalChampionId `
            -SourceId ([string]$unitId) `
            -CanonicalChampionIds $canonicalChampionMap `
            -Aliases $canonicalChampionAliasMap
        $canonicalUnitName = if ($metaTftTitleNameMap.ContainsKey($canonicalUnitId)) {
            [string]$metaTftTitleNameMap[$canonicalUnitId]
        } else {
            [string]$unitMap[$unitId].name
        }

        [pscustomobject][ordered]@{
            id = [string]$canonicalUnitId
            name = [string]$canonicalUnitName
            recommendedBuild = @($recommendedBuild)
            itemStats = $itemStats
        }
    }

    $finalBoard = New-BoardReference `
        -Level $composition.boardUnitIds.Count `
        -UnitIds @($composition.boardUnitIds) `
        -Source 'MetaTFT aggregate positioning' `
        -AveragePlacement ([double]$composition.averagePlacement) `
        -SampleCount ([int]$composition.sampleCount) `
        -Details $details `
        -UnitMap $unitMap `
        -StarTargets $starTargets `
        -CanonicalChampionMap $canonicalChampionMap `
        -CanonicalChampionAliases $canonicalChampionAliasMap `
        -ChampionNameMap $metaTftTitleNameMap

    $boardIdentityUniverse = New-TftMetaBoardIdentityUniverse -CanonicalChampionIds $canonicalChampionMap `
        -Aliases $canonicalChampionAliasMap -LookupUnits @($metaTftLookup.units)
    $playableBoardIds = $boardIdentityUniverse.playable
    $ignoredBoardIds = $boardIdentityUniverse.ignored
    $detailAverage = [double]$details.overall.avg
    if (-not [double]::IsFinite($detailAverage) -or $detailAverage -le 0) { throw 'Missing board placement normalization basis.' }
    $placementScale = [double]$composition.averagePlacement / $detailAverage
    $generatedBoards = @{ FINAL=@(); EARLY=@() }
    foreach ($kind in @('FINAL','EARLY')) {
        foreach ($level in 4..10) {
            $collection = if ($kind -eq 'EARLY') { $details.early_options } else { $details.options }
            $property = $collection.PSObject.Properties[[string]$level]
            if (-not $property) { continue }
            $scale = if ($kind -eq 'FINAL') { $placementScale } else { 1.0 }
            $rows = @(Get-TftMetaBoardCandidates -Rows @($property.Value) -Kind $kind -Level $level -PlacementScale $scale -PlayableIds $playableBoardIds -IgnoredIds $ignoredBoardIds -SkipUnverifiedVariants:$riotCandidate)
            foreach ($row in $rows) {
            $board = New-BoardReference `
                -Level $level `
                -UnitIds @($row.unitIds) `
                -Source $(if ($kind -eq 'EARLY') { 'MetaTFT early_options' } else { 'MetaTFT options' }) `
                -AveragePlacement ([double]$row.averagePlacement) `
                -SampleCount ([int]$row.sampleCount) `
                -Details $details `
                -UnitMap $unitMap `
                -StarTargets $starTargets `
                -CanonicalChampionMap $canonicalChampionMap `
                -CanonicalChampionAliases $canonicalChampionAliasMap `
                -ChampionNameMap $metaTftTitleNameMap
            $board | Add-Member -NotePropertyName sourceVariantId -NotePropertyValue ([string]$row.sourceVariantId)
            $board | Add-Member -NotePropertyName rawAveragePlacement -NotePropertyValue ([double]$row.rawAveragePlacement)
            $board | Add-Member -NotePropertyName sourceTraits -NotePropertyValue ([string]$row.sourceTraits)
            if ($kind -eq 'EARLY') { $board | Add-Member -NotePropertyName roundWinRate -NotePropertyValue ([double]$row.roundWinRate) }
            $generatedBoards[$kind] += $board
            }
        }
    }

    [pscustomobject][ordered]@{
        id = [string]$composition.id
        displayNameJa = [string]$composition.displayNameJa
        titleSource = [string]$composition.titleSource
        titleKey = [string]$composition.titleKey
        conditionContract = 'METATFT_SITUATIONAL_V1'
        situationalRequirements = @($composition.situationalRequirements)
        tier = [string]$composition.tier
        averagePlacement = [double]$composition.averagePlacement
        sampleCount = [int]$composition.sampleCount
        itemRecommendations = @($itemRecommendations)
        overviewUnitIds = @(
            foreach ($unitId in @($composition.overviewUnitIds)) {
                Resolve-MetaTftCanonicalChampionId `
                    -SourceId ([string]$unitId) `
                    -CanonicalChampionIds $canonicalChampionMap `
                    -Aliases $canonicalChampionAliasMap
            }
        )
        units = @($units)
        rollPlan = $rollPlan
        recommendedAugments = @($recommendedAugments)
        finalBoard = $finalBoard
        teamPlannerCode = Get-TftTeamPlannerCode -SetId ([string]$clusterInfo.tft_set) `
            -UnitIds @($finalBoard.units | ForEach-Object { [string]$_.id }) -Index $plannerIndex
        boardContract = 'METATFT_SHORTLIST_V1'
        levelBoards = @($generatedBoards.FINAL)
        earlyBoards = @($generatedBoards.EARLY)
    }
})

$hasIncompleteCompositionMetadata = @(
    @($compositions) | Where-Object { @($_.recommendedAugments).Count -eq 0 }
).Count -gt 0
$readiness = if ($riotCandidate -or @($compositions).Count -eq 0) {
    'META_COLLECTING'
} elseif (@($compositions).Count -lt $requiredPreferredCompositions) {
    'META_COLLECTING'
} elseif ($hasIncompleteCompositionMetadata) {
    'META_COLLECTING'
} else {
    'META_STABLE'
}

$snapshot = [pscustomobject][ordered]@{
    schemaVersion = 5
    levelBoardReadinessContract = 'INCLUDE_EARLY_V2'
    fetchedAtUtc = [DateTime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ')
    setId = [string]$clusterInfo.tft_set
    clusterId = [int]$clusterInfo.cluster_id
    statsUpdatedEpochMs = [int64]$compsStats.updated
    readiness = $readiness
    locale = $Locale
    sourceSummary = if ($riotCandidate) { 'MetaTFT live composition statistics + Riot Data Dragon catalog (local candidate)' } else { 'MetaTFT public comps page statistics and Japanese names + CommunityDragon canonical catalog' }
    statisticsScope = [ordered]@{
        preferred = [string]$statisticsScopeContract.preferredScope
        effective = [string]$rankScopeDecision.effectiveScope
        minimumCompositionSamples = $effectiveMinimumCompSamples
        minimumPreferredCompositions = $requiredPreferredCompositions
        candidatePoolTarget = $candidatePoolTarget
        qualifiedPreferredCompositions = $preferredQualifiedCompositions
        qualifiedEffectiveCompositions = $effectiveQualifiedCompositions
        fallbackAttempted = $fallbackAttempted
        fallbackReason = [string]$rankScopeDecision.reason
        implicitFilterAdjustmentAllowed = $false
        preferredRankFilter = $preferredRankFilter
        fallbackRankFilter = ''
        pageParity = [ordered]@{
            queue = '1100'
            patch = 'current'
            days = 3
            sort = 'Avg Placement'
            minimumPickRate = $minimumPagePickRate
            playerSlotsPerGame = $playerSlotsPerGame
            centroidVisibilityMinimum = 1.0
            situationalCompositions = $true
        }
    }
    disclaimer = 'Static pre-game reference only. Composition item order follows MetaTFT item play rate; holder ranks remain correlations from complete three-item builds.'
    itemStatBasis = [ordered]@{
        source = 'MetaTFT comp_builds public endpoint'
        buildSize = 3
        aggregation = 'For each comp and unit, weighted average of complete three-item build rows containing the item.'
        minimumSamples = $MinimumItemSamples
        lowerAveragePlacementIsBetter = $true
        compositionRankingSource = 'MetaTFT comp_details itemNames'
        compositionRankingMetric = 'adoptionRate'
        compositionRankingDirection = 'descending'
        excludedUnresolvableRecommendationRows = $excludedUnresolvableItemRecommendations
    }
    catalogStatistics = [ordered]@{
        sourceUpdatedEpochMs = [int64]([Math]::Min(
            [Math]::Min([int64]$unitStatsResponse.updated, [int64]$itemStatsResponse.updated),
            [int64]$traitStatsResponse.updated
        ))
        scope = [ordered]@{
            queue = '1100'
            patch = 'current'
            days = 3
            rank = [string]$catalogScopeContract.preferredRankFilter
            displayRank = [string]$catalogScopeContract.displayName
        }
        games = [ordered]@{
            units = [int64]$unitGameCount
            items = [int64]$itemGameCount
            traits = [int64]$traitGameCount
        }
        excludedUnresolvableItemIds = @($excludedCatalogItemIds | Sort-Object)
        units = @($unitStatistics)
        items = @($itemStatistics)
        traits = @($traitStatistics)
    }
    sources = [ordered]@{
        metaTftRobots = $MetaTftRobotsUrl
        augmentTiers = $AugmentTiersUrl
        clusterInfo = $ClusterInfoUrl
        compositionCatalog = $CompsDataUrl
        compositionStats = $compsStatsUrl
        compositionOptions = $compOptionsUrl
        compositionItemBuilds = $compBuildsUrl
        compositionAugmentTiers = $compAugmentTiersUrl
        compositionDetails = 'https://api-hc.metatft.com/tft-comps-api/comp_details'
        unitStatistics = $unitStatsUrl
        itemStatistics = $itemStatsUrl
        traitStatistics = $traitStatsUrl
        unitItemPopularity = $unitItemsUrl
        metaTftJapaneseLookup = $metaTftLookupUrl
        communityDragon = if ($riotCandidate) { '' } else { $CommunityDragonUrl }
        teamPlanner = $plannerUrl
    }
    augments = @($augments)
    compositions = @($compositions)
}
if ($riotCandidate) {
    $snapshot.sources['riotDataDragon'] = [string]$canonicalCatalog.sources.riotDataDragonJa
    if ($ForCatalogFirstRehearsal) {
        $snapshot | Add-Member -NotePropertyName sourceProfile -NotePropertyValue 'RIOT_DATA_DRAGON_CATALOG_FIRST_V1'
    } else {
        $snapshot | Add-Member -NotePropertyName localCandidateOnly -NotePropertyValue $true
    }
}

$repositoryRoot = $RepositoryRoot
$resolvedOutput = if ([IO.Path]::IsPathRooted($OutputPath)) {
    $OutputPath
} else {
    Join-Path $repositoryRoot $OutputPath
}
$outputDirectory = Split-Path -Parent $resolvedOutput
New-Item -ItemType Directory -Force -Path $outputDirectory | Out-Null

$json = $snapshot | ConvertTo-Json -Depth 20 -Compress
[IO.File]::WriteAllText($resolvedOutput, ($json.Replace("`r`n", "`n") + "`n"), [Text.UTF8Encoding]::new($false))

Write-Output "Wrote $resolvedOutput"
Write-Output "Set=$($snapshot.setId) Cluster=$($snapshot.clusterId) Augments=$($augments.Count) Compositions=$($compositions.Count) ItemRecommendations=$totalItemRecommendations ExcludedUnresolvableRecommendations=$excludedUnresolvableItemRecommendations ItemStats=$totalItemStats"
