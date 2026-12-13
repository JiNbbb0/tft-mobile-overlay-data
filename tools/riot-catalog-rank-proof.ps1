. (Join-Path $PSScriptRoot 'source-contract.ps1')
. (Join-Path $PSScriptRoot 'statistics-scope-contract.ps1')
. (Join-Path $PSScriptRoot 'composition-rank-contract.ps1')

function Get-TftRiotRankStatsUrl([string]$RankId, [string]$ClusterId) {
    $rank = Get-TftStatisticsScopeContract -RankId $RankId
    return "https://api-hc.metatft.com/tft-comps-api/comps_stats?queue=1100&patch=current&days=3&rank=$($rank.preferredRankFilter)&permit_filter_adjustment=false&cluster_id=$ClusterId"
}

function Get-TftNativeMetaRankPatch([object]$Document) {
    $resolved = $Document.PSObject.Properties['resolved_patch']
    if (-not $resolved -or $resolved.Value -isnot [pscustomobject]) { throw 'RIOT_RANK_PATCH_UNVERIFIED' }
    $patch = $resolved.Value.PSObject.Properties['patch']
    $bPatch = $resolved.Value.PSObject.Properties['b_patch_version']
    if (-not $patch -or $patch.Value -isnot [string] -or $patch.Value -cnotmatch '^[0-9]+\.[0-9]+$' -or
        -not $bPatch -or ($null -ne $bPatch.Value -and ($bPatch.Value -isnot [string] -or $bPatch.Value -cnotmatch '^[a-z]?$'))) {
        throw 'RIOT_RANK_PATCH_UNVERIFIED'
    }
    return ([string]$patch.Value + [string]$bPatch.Value)
}

function Assert-TftNativeMetaRankPatch([string]$Observed, [string]$Expected) {
    $match = [regex]::Match($Observed,'^(?<family>[0-9]+\.[0-9]+)[a-z]?$')
    if (-not $match.Success) { throw 'RIOT_RANK_PATCH_UNVERIFIED' }
    $actual = if ($Expected -cmatch '[a-z]$') { $Observed } else { $match.Groups['family'].Value }
    if ($actual -cne $Expected) { throw 'RIOT_RANK_PATCH_MISMATCH' }
}

function New-TftRiotRankProof([object]$Snapshot, [string]$RankId, [hashtable]$ResponseCache, [string]$Patch) {
    $url = Get-TftRiotRankStatsUrl -RankId $RankId -ClusterId ([string]$Snapshot.clusterId)
    if ($Snapshot.sources.compositionStats -cne $url -or -not $ResponseCache.ContainsKey($url)) { throw 'RIOT_RANK_SOURCE_MISSING' }
    $response = [string]$ResponseCache[$url]
    $document = $response | ConvertFrom-Json
    $rank = Get-TftStatisticsScopeContract -RankId $RankId
    Assert-MetaTftStatsContract -Stats $document -ExpectedSetId $Snapshot.setId -ExpectedClusterId $Snapshot.clusterId -ExpectedRankFilter $rank.preferredRankFilter -Context $RankId
    $nativePatch = Get-TftNativeMetaRankPatch $document
    Assert-TftNativeMetaRankPatch $nativePatch $Patch
    if ([int64]$document.updated -le 0 -or [int64]$document.updated -ne [int64]$Snapshot.statsUpdatedEpochMs) { throw 'RIOT_RANK_SOURCE_TIME_INVALID' }
    $games = Resolve-MetaTftCompositionGameCount -Stats $document -AllowPartial
    $confirmed = @(foreach ($row in $Snapshot.compositions) {
        $matches = @($document.results | Where-Object { [string]$_.cluster -ceq [string]$row.id })
        if ($matches.Count -ne 1 -or @($matches[0].places).Count -lt 9 -or [int]$matches[0].places[8] -ne [int]$row.sampleCount) {
            throw "RIOT_RANK_SOURCE_SAMPLE_MISMATCH: $RankId/$($row.id)"
        }
        [ordered]@{id=[string]$row.id; sampleCount=[int]$matches[0].places[8]}
    })
    return [pscustomobject][ordered]@{
        rankId=$RankId; setId=[string]$document.tft_set; revision=[string]$document.cluster_id; sourceUrl=$url
        responseSha256=[Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($response))).ToLowerInvariant()
        resolvedPatch=$nativePatch; updatedEpochMs=[int64]$document.updated; games=$games; compositions=$confirmed
    }
}

function Assert-TftRiotRankProofs([object]$Snapshot, [string]$Patch, [object[]]$Proofs, [switch]$RequireNativePatch) {
    Assert-CompositionRanks -Snapshot $Snapshot -Patch $Patch
    $registry = Get-Content -Raw -LiteralPath (Join-Path $PSScriptRoot '../config/composition-ranks.json') | ConvertFrom-Json
    $scopes = @($registry.ranks.id)
    if ($Snapshot.compositionRanks.defaultRankId -cne $registry.defaultRankId -or
        @(Compare-Object $scopes @($Snapshot.compositionRanks.options.id) -CaseSensitive).Count -or
        $Proofs.Count -ne $scopes.Count) { throw 'RIOT_RANK_COVERAGE_MISMATCH' }
    $native = @($Proofs | Where-Object { $_.PSObject.Properties['resolvedPatch'] })
    $claimedPatch = $Snapshot.compositionRanks.PSObject.Properties['statisticsPatch']
    if ($RequireNativePatch -or $native.Count -or $claimedPatch) {
        if ($native.Count -ne $scopes.Count) { throw 'RIOT_RANK_PATCH_UNVERIFIED' }
        foreach ($proof in $native) { Assert-TftNativeMetaRankPatch ([string]$proof.resolvedPatch) $Patch }
        if (@($native.resolvedPatch | Sort-Object -CaseSensitive -Unique).Count -ne 1) { throw 'RIOT_RANK_MIXED_HOTFIX' }
        if (-not $claimedPatch -or $claimedPatch.Value -cne $native[0].resolvedPatch) { throw 'RIOT_RANK_PATCH_ENVELOPE_MISMATCH' }
    }
    foreach ($id in $scopes) {
        $node = if ($id -ceq $registry.defaultRankId) { $Snapshot } else { ($Snapshot.compositionRanks.datasets | Where-Object rankId -CEQ $id).snapshot }
        $match = @($Proofs | Where-Object rankId -CEQ $id)
        $expectedUrl = Get-TftRiotRankStatsUrl -RankId $id -ClusterId ([string]$Snapshot.clusterId)
        if ($match.Count -ne 1 -or $match[0].setId -cne $Snapshot.setId -or [string]$match[0].revision -cne [string]$Snapshot.clusterId -or
            $match[0].sourceUrl -cne $expectedUrl -or $node.sources.compositionStats -cne $expectedUrl -or
            $match[0].responseSha256 -cnotmatch '^[a-f0-9]{64}$' -or [int64]$match[0].updatedEpochMs -ne [int64]$node.statsUpdatedEpochMs -or
            [int64]$match[0].updatedEpochMs -le 0 -or [DateTimeOffset]::FromUnixTimeMilliseconds([int64]$match[0].updatedEpochMs) -gt [DateTimeOffset]::UtcNow.AddMinutes(1) -or
            ($match[0].games -eq 0 -and $node.compositions.Count -ne 0)) { throw "RIOT_RANK_EVIDENCE_MISMATCH: $id" }
        $actual = @($node.compositions | ForEach-Object { "$($_.id):$($_.sampleCount)" })
        $expected = @($match[0].compositions | ForEach-Object { "$($_.id):$($_.sampleCount)" })
        if (($actual -join '|') -cne ($expected -join '|')) { throw "RIOT_RANK_SAMPLE_MISMATCH: $id" }
    }
}
