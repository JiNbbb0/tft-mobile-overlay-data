param([Parameter(Mandatory)][string]$CandidateDirectory)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
. (Join-Path $PSScriptRoot 'patch-detection-policy.ps1')
$dir = (Get-Item -LiteralPath $CandidateDirectory).FullName
$report = Get-Content -LiteralPath (Join-Path $dir 'candidate-report.json') -Raw | ConvertFrom-Json -AsHashtable
$catalog = Get-Content -LiteralPath (Join-Path $dir 'tft/tft_catalog.json') -Raw | ConvertFrom-Json -AsHashtable
if ($report.publishable -ne $false -or $report.state -cne 'RIOT_BASE_CATALOG_CANDIDATE' -or
    $catalog.schemaVersion -ne 1 -or $catalog.sourceUniverse.evidenceKind -cne 'RIOT_DATA_DRAGON_CURRENT_SET') {
    throw 'Wrong candidate format or publication boundary.'
}
Assert-TftSetPatchAlignment -SetId $catalog.set.id -Patch $catalog.set.tftPatch
if ($catalog.set.id -cne $report.setId -or $catalog.set.tftPatch -cne $report.patch -or
    $catalog.set.dataDragonVersion -cne $report.dataDragonVersion -or $report.verifiedMode -cne "Standard$($catalog.set.number)") {
    throw 'Candidate identity mismatch.'
}

$imageEntries = @{}
foreach ($entry in @($report.imageDownloads)) {
    if ($entry.path -cnotmatch '^tft/images/[0-9a-f]{64}\.png$' -or
        -not $entry.source.StartsWith("https://ddragon.leagueoflegends.com/cdn/$($report.dataDragonVersion)/img/", [StringComparison]::Ordinal)) {
        throw 'Asset provenance or path is not the declared Riot export.'
    }
    $file = Get-Item -LiteralPath (Join-Path $dir $entry.path)
    if ($file.Length -ne $entry.size -or (Get-FileHash -LiteralPath $file.FullName -Algorithm SHA256).Hash.ToLowerInvariant() -cne $entry.sha256) {
        throw "Image content changed: $($entry.path)"
    }
    $imageEntries[$entry.path] = $true
}

$arrayFields = @{
    champions=@('traits'); traits=@('activationLevels','championIds'); items=@('recipe');
    augments=@('associatedTraits','associatedChampionIds','associatedItemIds')
}
$universe = @{ champions='championIds'; traits='traitIds'; items='itemIds'; augments='augmentIds' }
$ids = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
foreach ($group in $arrayFields.Keys) {
    $items = $catalog[$group]
    if ($items -isnot [array] -or -not $items.Count -or $items.Count -ne $report.counts[$group] -or
        @(Compare-Object $catalog.sourceUniverse[$universe[$group]] @($items.id) -CaseSensitive).Count) {
        throw "Invalid catalog membership: $group"
    }
    foreach ($item in $items) {
        if (-not $item.id -or -not $ids.Add($item.id) -or -not $item.nameJa -or -not $imageEntries.ContainsKey($item.image)) {
            throw "Missing, duplicate or image-less catalog item: $group/$($item.id)"
        }
        foreach ($field in $arrayFields[$group]) {
            if ($item[$field] -isnot [array]) { throw "Android JSON array missing: $group/$($item.id)/$field" }
        }
        if ($group -eq 'champions' -and (
                $item.ability -isnot [System.Collections.IDictionary] -or $item.mana -isnot [System.Collections.IDictionary] -or
                $item.stats -isnot [System.Collections.IDictionary] -or [int]$item.cost -lt 1)) {
            throw "Invalid Android champion schema: $($item.id)"
        }
        if ($group -eq 'items' -and ($item.restrictions.composition -isnot [array] -or $item.restrictions.incompatibleTraits -isnot [array])) {
            throw "Invalid Android item restrictions: $($item.id)"
        }
    }
}
. (Join-Path $PSScriptRoot 'reference-table-contract.ps1')
$tables = @($catalog.systemData.referenceTables)
$unlockTable = @($tables | Where-Object id -CEQ 'riot-unit-unlocks')
if ($unlockTable.Count -ne 1 -or @($unlockTable[0].rows).Count -ne $report.counts.unlockables) { throw 'Official unlock table is incomplete.' }
if (@($tables | Where-Object { $_.id -cnotin @('riot-unit-unlocks', 'riot-opening-encounters') }).Count) {
    throw 'Unrecognized table in the official candidate.'
}
$appCatalog = Get-Content -LiteralPath (Join-Path $dir 'tft/tft_catalog.json') -Raw | ConvertFrom-Json
Assert-ReferenceTables @($appCatalog.systemData.referenceTables) $catalog.set.id $catalog.set.tftPatch
foreach ($row in $unlockTable[0].rows) {
    if ($row.id -cnotin @($catalog.champions.id) -or $row.cells.Count -ne 3 -or @($row.cells | Where-Object { -not $_ }).Count) {
        throw 'Invalid Set 19 unlock table row.'
    }
}
if (Test-Path -LiteralPath (Join-Path $dir 'data-index.json')) { throw 'Candidate unexpectedly contains publication index.' }
Write-Output "Riot catalog candidate verification PASS: $($catalog.set.id) / $($catalog.set.tftPatch), $($ids.Count) rows / $($imageEntries.Count) hashed images"
