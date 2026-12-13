# A shop tier is an explicit Riot field; a unit's purchase price is distinct.
function Add-TftVerifiedRiotShopTiers {
    param([object]$Catalog, [System.Collections.IDictionary]$Report, [string]$CandidateDirectory)
    $pin = [string]$Catalog.set.dataDragonVersion
    if ($Catalog.set.id -cne $Report.setId -or $Catalog.set.tftPatch -cne $Report.patch -or $pin -cne $Report.dataDragonVersion) {
        throw 'RIOT_SHOP_TIER_CANDIDATE_MISMATCH'
    }
    try {
        $data = @{}
        foreach ($locale in @('ja_JP','en_US')) {
            $url = "https://ddragon.leagueoflegends.com/cdn/$pin/data/$locale/tft-champion.json"
            $expected = [string]$Report.sources[$url].sha256OfUtf8Text
            if ($expected -cnotmatch '^[a-f0-9]{64}$') { throw 'RIOT_SHOP_TIER_MISSING_PROOF' }
            $cache = Join-Path $CandidateDirectory "shop-tiers-$locale-$expected.json"
            $cached = Test-Path -LiteralPath $cache -PathType Leaf
            $text = if ($cached) { [IO.File]::ReadAllText($cache) }
                else { [string](Invoke-WebRequest -Uri $url -MaximumRedirection 0 -TimeoutSec 15).Content }
            $sha = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($text))).ToLowerInvariant()
            if ($sha -cne $expected) { throw 'RIOT_SHOP_TIER_UNVERIFIED_RESPONSE' }
            $document = $text | ConvertFrom-Json -AsHashtable
            if ($document.version -cne $pin -or $document.data -isnot [System.Collections.IDictionary] -or
                $document.data.Count -ne $Catalog.champions.Count) { throw 'RIOT_SHOP_TIER_CATALOG_MISMATCH' }
            if (-not $cached) { [IO.File]::WriteAllText($cache, $text) }
            $data[$locale] = $document.data
        }
        $verified = foreach ($champion in $Catalog.champions) {
            $id = [string]$champion.id
            $ja = $data.ja_JP[$id]; $en = $data.en_US[$id]
            if ($ja.id -cne $id -or $en.id -cne $id -or $ja.name -cne $champion.nameJa -or $en.name -cne $champion.nameEn -or
                $ja.cost -ne $champion.cost -or $en.cost -ne $champion.cost -or
                [string]$ja.tier -cnotmatch '^[1-9][0-9]?$' -or $ja.tier -ne $en.tier) {
                throw 'RIOT_SHOP_TIER_UNIT_MISMATCH'
            }
            [pscustomobject]@{ row=$champion; tier=[int]$ja.tier }
        }
        foreach ($entry in $verified) {
            if ($entry.row -is [System.Collections.IDictionary]) { $entry.row['shopTier'] = $entry.tier }
            else { $entry.row | Add-Member -Force -NotePropertyName shopTier -NotePropertyValue $entry.tier }
        }
    } catch {
        $reason = if ($_.Exception.Message -cmatch '^RIOT_SHOP_TIER_[A-Z0-9_]+$') { $_.Exception.Message } else { 'SOURCE_UNAVAILABLE' }
        Write-Warning "Riot shop tier omitted: $reason"
    }
}
