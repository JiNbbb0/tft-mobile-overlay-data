# Exact trait/augment identities are reviewed against the set's official launch notes.
# Requirements are read anew from the verified LIVE Data Dragon pin, not stored in the mapping.
function ConvertTo-TftRiotPrismaticQuestReference {
    param([string]$RepositoryRoot, [object]$Catalog, [string]$Version, [string]$SourceText,
        [string]$SourceSha256, [object]$SourceUpdatedAt)
    $set = [string]$Catalog.set.id; $patch = [string]$Catalog.set.tftPatch
    if ($set -cnotmatch '^TFTSet[0-9]+$' -or -not (Test-TftRiotDataDragonPin $set $patch $Version)) {
        throw 'RIOT_QUEST_CANDIDATE_MISMATCH'
    }
    $config = Join-Path $RepositoryRoot "config/reference-tables/$set-riot-prismatic-quests.json"
    $map = Get-Content -LiteralPath $config -Raw -Encoding utf8 | ConvertFrom-Json -AsHashtable
    if ($map.setId -cne $set -or $map.sourceUrl -cnotmatch '^https://teamfighttactics\.leagueoflegends\.com/ja-jp/news/game-updates/teamfight-tactics-patch-[0-9]+-[0-9]+/$' -or
        $map.traits -isnot [array] -or $map.traits.Count -notin 1..20) { throw 'RIOT_QUEST_CONFIG_INVALID' }
    $timestamp = Get-ReferenceTimestampText $SourceUpdatedAt
    if (-not $SourceText -or $SourceText.Length -gt 8000000 -or -not $timestamp) { throw 'RIOT_QUEST_PROOF_MISSING' }
    $sha = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($SourceText))).ToLowerInvariant()
    if ($sha -cne $SourceSha256) { throw 'RIOT_QUEST_SOURCE_HASH_MISMATCH' }
    $doc = $SourceText | ConvertFrom-Json -AsHashtable
    if ($doc.version -cne $Version -or $doc.data -isnot [System.Collections.IDictionary]) { throw 'RIOT_QUEST_SOURCE_VERSION_MISMATCH' }
    $rows = @(foreach ($definition in $map.traits) {
        $traits = @($Catalog.traits | Where-Object id -CEQ $definition.id)
        if ($traits.Count -ne 1 -or $traits[0].nameJa -cne $definition.name -or -not $traits[0].image -or
            $definition.augmentIds -isnot [array] -or $definition.augmentIds.Count -notin 1..8) { throw 'RIOT_QUEST_TRAIT_MISMATCH' }
        foreach ($id in $definition.augmentIds) {
            $members = @($Catalog.augments | Where-Object id -CEQ $id)
            $source = $doc.data[$id]
            if ($members.Count -ne 1 -or -not $members[0].image -or -not $source -or $source.id -cne $id -or
                $source.name -cne $members[0].nameJa -or -not $source.name.StartsWith("$($definition.name) ", [StringComparison]::Ordinal)) {
                throw 'RIOT_QUEST_AUGMENT_MISMATCH'
            }
            $paragraphs = @($source.description.Trim() -split '\r?\n\s*\r?\n')
            if ($paragraphs.Count -ne 2 -or $paragraphs[0] -cnotmatch 'プリズム\s*クエスト' -or
                -not $paragraphs[1].StartsWith('<rules>', [StringComparison]::Ordinal) -or
                -not $paragraphs[1].EndsWith('</>', [StringComparison]::Ordinal)) { throw 'RIOT_QUEST_CONDITION_UNVERIFIED' }
            # Only the official rules paragraph; preserve numbers between the style markers.
            $condition = ($paragraphs[1] -creplace '<rules>|</>', '').Trim()
            if ($condition -match '[<>]|\uFFFD|@[A-Za-z][^@]*@' -or
                -not $condition.Contains([string]$definition.name, [StringComparison]::Ordinal)) { throw 'RIOT_QUEST_CONDITION_UNVERIFIED' }
            [pscustomobject]@{ id=$id; cells=@([string]$source.name,$condition); iconKeys=@([string]$definition.id,[string]$id) }
        }
    })
    $table = [pscustomobject][ordered]@{
        id='riot-prismatic-quests'; title='プリズム特性クエスト'; setId=$set; patch=$patch; state='READY'; layout='REWARD'
        columns=@('クエスト','達成条件'); rows=$rows; sourceName='Riot公式 Data Dragon'; sourceUrl=$map.sourceUrl
        sourceUpdatedAt=$timestamp; note='プリズムオーグメントで受けられる、対象特性のクエスト。詳細な勝敗順などが書かれていないものは、対戦中の表示を参照してください。'
    }
    Assert-ReferenceTables @($table) $set $patch
    return $table
}

function Get-TftVerifiedRiotPrismaticQuestReference {
    param([string]$RepositoryRoot, [object]$Catalog, [System.Collections.IDictionary]$Report, [string]$CandidateDirectory)
    $set = [string]$Catalog.set.id; $patch = [string]$Catalog.set.tftPatch; $pin = [string]$Catalog.set.dataDragonVersion
    if ($set -cnotmatch '^TFTSet[0-9]+$' -or $pin -cnotmatch '^[0-9]+\.[0-9]+\.[0-9]+$' -or
        -not (Test-Path -LiteralPath (Join-Path $RepositoryRoot "config/reference-tables/$set-riot-prismatic-quests.json") -PathType Leaf)) { return }
    try {
        if ($Report.state -cne 'RIOT_BASE_CATALOG_CANDIDATE' -or $Report.verifiedMode -cne "Standard$($Catalog.set.number)" -or
            $set -cne $Report.setId -or $patch -cne $Report.patch -or $pin -cne $Report.dataDragonVersion) {
            throw 'RIOT_QUEST_CANDIDATE_MISMATCH'
        }
        $url = "https://ddragon.leagueoflegends.com/cdn/$pin/data/ja_JP/tft-augments.json"
        $evidence = $Report.sources[$url]
        $expected = [string]$evidence.sha256OfUtf8Text
        if ($expected -cnotmatch '^[a-f0-9]{64}$') { throw 'RIOT_QUEST_PROOF_MISSING' }
        $cache = Join-Path $CandidateDirectory "prismatic-quests-ja_JP-$expected.json"
        $cached = Test-Path -LiteralPath $cache -PathType Leaf
        $raw = if ($cached) { [IO.File]::ReadAllText($cache) }
            else { [string](Invoke-WebRequest -Uri $url -MaximumRedirection 0 -TimeoutSec 15).Content }
        $table = ConvertTo-TftRiotPrismaticQuestReference -RepositoryRoot $RepositoryRoot -Catalog $Catalog `
            -Version $pin -SourceText $raw -SourceSha256 $expected -SourceUpdatedAt $evidence.sourceUpdatedAt
        if (-not $cached) { [IO.File]::WriteAllText($cache, $raw) }
        return $table
    } catch {
        $reason = if ($_.Exception.Message -cmatch '^RIOT_QUEST_[A-Z_]+$') { $_.Exception.Message } else { 'UNVERIFIED' }
        Write-Warning "Prismatic quest table omitted: $reason"
    }
}

# Production refresh reuses the current Standard-mode proof from the round
# export. Do not use the head LoL version or try an older TFT pin on failure.
function Get-TftCurrentRiotPrismaticQuestReference {
    param([string]$RepositoryRoot, [object]$Catalog, [string]$VerifiedStandardVersion, [scriptblock]$Observe)
    $set = [string]$Catalog.set.id; $patch = [string]$Catalog.set.tftPatch
    if ($set -cnotmatch '^TFTSet[0-9]+$' -or $VerifiedStandardVersion -cnotmatch '^[0-9]+\.[0-9]+\.[0-9]+$' -or
        -not (Test-Path -LiteralPath (Join-Path $RepositoryRoot "config/reference-tables/$set-riot-prismatic-quests.json") -PathType Leaf)) { return }
    try {
        if (-not (Test-TftRiotDataDragonPin $set $patch $VerifiedStandardVersion)) { throw 'RIOT_QUEST_CANDIDATE_MISMATCH' }
        $url = "https://ddragon.leagueoflegends.com/cdn/$VerifiedStandardVersion/data/ja_JP/tft-augments.json"
        $response = Invoke-WebRequest -Uri $url -MaximumRedirection 0 -TimeoutSec 15
        $sourceTime = [string]@($response.Headers['Last-Modified'])[0]
        if (-not $sourceTime) { throw 'RIOT_QUEST_PROOF_MISSING' }
        $utc = [DateTimeOffset]::Parse($sourceTime, [Globalization.CultureInfo]::InvariantCulture).UtcDateTime.ToString('yyyy-MM-ddTHH:mm:ssZ')
        $raw = [string]$response.Content
        $sha = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($raw))).ToLowerInvariant()
        $table = ConvertTo-TftRiotPrismaticQuestReference -RepositoryRoot $RepositoryRoot -Catalog $Catalog `
            -Version $VerifiedStandardVersion -SourceText $raw -SourceSha256 $sha -SourceUpdatedAt $utc
        if ($Observe) { & $Observe $url $raw | Out-Null }
        return $table
    } catch {
        $reason = if ($_.Exception.Message -cmatch '^RIOT_QUEST_[A-Z_]+$') { $_.Exception.Message } else { 'UNVERIFIED' }
        Write-Warning "Prismatic quest table omitted: $reason"
    }
}
