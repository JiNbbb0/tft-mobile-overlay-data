# This lane verifies the official roster plus independently observed MetaTFT
# stats, when present. Missing rich details never qualify as formal stable.
. (Join-Path $PSScriptRoot 'riot-catalog-rank-proof.ps1')
. (Join-Path $PSScriptRoot 'patch-detection-policy.ps1')
function Get-TftRiotNoClusterMinimumAppVersionCode { 65 }

function Assert-TftRiotCatalogFirstEvidence([object]$Catalog, [object]$Snapshot, [object]$Manifest) {
    $set = $Catalog.set
    $setNumber = [int]$set.number
    $profile = 'RIOT_DATA_DRAGON_CATALOG_FIRST_V1'
    if ($setNumber -lt 19 -or [string]$set.id -cne "TFTSet$setNumber" -or
        [string]$Catalog.sourceUniverse.evidenceKind -cne 'RIOT_DATA_DRAGON_CURRENT_SET' -or
        [string]$Manifest.sourceProfile -cne $profile -or $Snapshot.sourceProfile -cne $profile -or
        $Snapshot.readiness -cnotin @('CATALOG_READY','META_COLLECTING') -or $Snapshot.compositions -isnot [array] -or
        $Snapshot.PSObject.Properties['localCandidateOnly']) {
        throw 'RIOT_CATALOG_FIRST_INVALID_STATE'
    }
    $hasRankedStatistics = $Snapshot.readiness -ceq 'META_COLLECTING'
    $riotOnly = [string]$Snapshot.clusterId -ceq '0'
    $clusterUrl = 'https://api-hc.metatft.com/tft-comps-api/latest_cluster_info'
    $realmUrl = 'https://ddragon.leagueoflegends.com/realms/jp.json'
    if ($riotOnly -and ($hasRankedStatistics -or $Manifest.PSObject.Properties['rankProofs'] -or
        @($Manifest.sources | Where-Object sourceUrl -CEQ $clusterUrl).Count -or
        [string]$Manifest.coherenceStatus -cne 'VERIFIED' -or
        [string]$Manifest.sourceEvidence.set.value -cne [string]$set.id -or
        [string]$Manifest.sourceEvidence.set.status -cne 'OFFICIAL_EXPORT_VERIFIED' -or
        [string]$Manifest.sourceEvidence.patch.value -cne [string]$set.tftPatch -or
        [string]$Manifest.sourceEvidence.patch.status -cne 'AUTHORITY_VERIFIED' -or
        [string]$Manifest.sourceEvidence.revision.status -cne 'NOT_COLLECTED' -or
        [string]$Manifest.sourceEvidence.revision.value -cne '')) { throw 'RIOT_CATALOG_FIRST_NO_CLUSTER_IDENTITY' }
    if ($hasRankedStatistics) {
        if (-not $Snapshot.PSObject.Properties['compositionRanks'] -or -not $Manifest.PSObject.Properties['rankProofs']) {
            throw 'RIOT_CATALOG_FIRST_RANK_EVIDENCE_MISSING'
        }
    } elseif ($Snapshot.compositions.Count -ne 0 -or $Snapshot.PSObject.Properties['compositionRanks'] -or
        $Snapshot.PSObject.Properties['catalogStatistics'] -or [int64]$Snapshot.statsUpdatedEpochMs -ne 0) {
        throw 'RIOT_CATALOG_FIRST_INVALID_STATE'
    }
    $pin = [string]$set.dataDragonVersion
    $independentRoster = -not (Test-TftRiotDataDragonPin -SetId $set.id -Patch $set.tftPatch -Pin $pin)
    if ($independentRoster) {
        if ($riotOnly -or -not $hasRankedStatistics -or -not $Manifest.PSObject.Properties['catalogBinding'] -or
            $Manifest.catalogBinding -cne 'JP_REALM_STANDARD_ROSTER') { throw 'RIOT_CATALOG_FIRST_PATCH_PIN_MISMATCH' }
    }
    if ($hasRankedStatistics) {
        Assert-TftRiotRankProofs -Snapshot $Snapshot -Patch $set.tftPatch -Proofs @($Manifest.rankProofs) -RequireNativePatch:$independentRoster
    }
    $base = "https://ddragon.leagueoflegends.com/cdn/$pin"
    $requiredUrls = @("$base/data/ja_JP/tft-stage-round-data.json")
    if ($independentRoster) {
        $versionsUrl = 'https://ddragon.leagueoflegends.com/api/versions.json'
        $requiredUrls += @($realmUrl,$versionsUrl)
    }
    foreach ($locale in @('ja_JP','en_US')) {
        foreach ($kind in @('champion','trait','item','augments','unlockable')) {
            $requiredUrls += "$base/data/$locale/tft-$kind.json"
        }
    }
    $patchUrl = "https://teamfighttactics.leagueoflegends.com/ja-jp/news/game-updates/teamfight-tactics-patch-$($set.tftPatch.Replace('.', '-'))/"
    $patchIndexUrl = 'https://teamfighttactics.leagueoflegends.com/ja-jp/news/tags/patch-notes/'
    $requiredUrls += @($patchUrl, $patchIndexUrl, $(if ($riotOnly) { $realmUrl } else { $clusterUrl }))
    foreach ($url in $requiredUrls) {
        $rows = @($Manifest.sources | Where-Object sourceUrl -CEQ $url)
        if ($rows.Count -ne 1 -or $rows[0].hashBasis -cne 'source-response' -or $rows[0].responseHash -cnotmatch '^[a-f0-9]{64}$' -or
            $rows[0].verdict -cne 'VERIFIED') { throw "RIOT_CATALOG_FIRST_SOURCE_UNVERIFIED: $url" }
    }
    if ($independentRoster) {
        $realm = @($Manifest.sources | Where-Object sourceUrl -CEQ $realmUrl)[0].nativeClaims
        $listed = @($Manifest.sources | Where-Object sourceUrl -CEQ $versionsUrl)[0].nativeClaims.listedVersion
        if ((Get-TftVerifiedRosterPin $realm @($listed)) -cne $pin) { throw 'RIOT_CATALOG_FIRST_REALM_UNVERIFIED' }
    }
    $mode = @($Manifest.sources | Where-Object sourceUrl -CEQ "$base/data/ja_JP/tft-stage-round-data.json")[0].nativeClaims
    if ($riotOnly) {
        $realm = @($Manifest.sources | Where-Object sourceUrl -CEQ $realmUrl)[0].nativeClaims
        if ((Get-TftOfficialJpRealmPin $realm) -cne $pin) { throw 'RIOT_CATALOG_FIRST_REALM_UNVERIFIED' }
    } else {
        $cluster = @($Manifest.sources | Where-Object sourceUrl -CEQ $clusterUrl)[0].nativeClaims
        if ($cluster.setId -cne $set.id -or [string]$cluster.revisionId -cne [string]$Snapshot.clusterId -or $cluster.state -cne 'published') {
            throw 'RIOT_CATALOG_FIRST_IDENTITY_MISMATCH'
        }
    }
    $patchAuthority = @($Manifest.sources | Where-Object sourceUrl -CEQ $patchUrl)[0].nativeClaims
    $patchIndex = @($Manifest.sources | Where-Object sourceUrl -CEQ $patchIndexUrl)[0].nativeClaims
    if ($mode.mode -cne "Standard$setNumber" -or $mode.version -cne $pin -or
        $patchAuthority.patch -cne $set.tftPatch -or $patchIndex.patch -cne $set.tftPatch) { throw 'RIOT_CATALOG_FIRST_IDENTITY_MISMATCH' }
    if ([DateTimeOffset]$Snapshot.catalogSourceTimestampUtc -ne [DateTimeOffset]$mode.sourceUpdatedAtUtc -or
        [DateTimeOffset]$mode.sourceUpdatedAtUtc -lt [DateTimeOffset]'2020-01-01T00:00:00Z' -or
        [DateTimeOffset]$mode.sourceUpdatedAtUtc -gt [DateTimeOffset]::UtcNow.AddMinutes(1)) {
        throw 'RIOT_CATALOG_FIRST_SOURCE_TIME_UNVERIFIED'
    }
    $officialAugmentIds = @($Catalog.augments.id)
    if ($Snapshot.augments -isnot [array] -or @($Snapshot.augments | Where-Object { $_.id -cnotin $officialAugmentIds -or $_.rarity -cne '' }).Count -or
        (-not $hasRankedStatistics -and ($Snapshot.augments.Count -ne $Catalog.augments.Count -or
            @(Compare-Object $officialAugmentIds @($Snapshot.augments.id) -CaseSensitive).Count -or
            @($Snapshot.augments | Where-Object tier -CNE '').Count))) { throw 'RIOT_CATALOG_FIRST_AUGMENT_SCOPE_MISMATCH' }
}
