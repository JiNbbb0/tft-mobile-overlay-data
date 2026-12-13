# Derive a compact standard-mode schedule from the exact Riot source already
# verified for the catalog. Unknown round types must not become empty cells.
function ConvertTo-TftRiotRoundReference {
    param(
        [Parameter(Mandatory)][string]$SourceText,
        [Parameter(Mandatory)][string]$SourceSha256,
        [Parameter(Mandatory)][object]$SourceUpdatedAt,
        [Parameter(Mandatory)][string]$SetId,
        [Parameter(Mandatory)][string]$Patch,
        [Parameter(Mandatory)][string]$Version,
        [ref]$VerifiedStandardVersion
    )
    if ($VerifiedStandardVersion) { $VerifiedStandardVersion.Value = '' }
    if ($SetId -cnotmatch '^TFTSet([0-9]+)$' -or -not (Test-TftRiotDataDragonPin $SetId $Patch $Version)) {
        throw 'RIOT_ROUNDS_INVALID_RELEASE'
    }
    $setNumber = [int]$SetId.Substring(6)
    $expectedMode = "Standard$setNumber"
    $sha = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($SourceText))).ToLowerInvariant()
    if ($sha -cne $SourceSha256) { throw 'RIOT_ROUNDS_UNVERIFIED_RESPONSE' }
    $document = $SourceText | ConvertFrom-Json -AsHashtable
    if ($document.version -cne $Version -or $document.data -isnot [System.Collections.IDictionary] -or
        @($document.data.Keys | Where-Object { $_ -ceq $expectedMode }).Count -ne 1) { throw 'RIOT_ROUNDS_MODE_MISMATCH' }
    $mode = $document.data[$expectedMode]
    if ($mode -isnot [System.Collections.IDictionary]) { throw 'RIOT_ROUNDS_MODE_MISMATCH' }
    if ($VerifiedStandardVersion) { $VerifiedStandardVersion.Value = $Version }
    if ($mode.stages -isnot [System.Collections.IDictionary] -or $mode.icons -isnot [System.Collections.IDictionary] -or
        $mode.stages.Count -notin 2..20 -or @($mode.stages.Keys | Where-Object { $_ -cnotmatch '^[1-9][0-9]?$' }).Count) {
        throw 'RIOT_ROUNDS_INVALID_STAGES'
    }
    $specialNames = [Collections.Generic.Dictionary[string,string]]::new([StringComparer]::Ordinal)
    $specialNames['DA_Round_Encounter'] = '遭遇'
    $specialNames['DA_Round_Intro1'] = '序盤戦'
    $specialNames['DA_Round_Intro2'] = '序盤戦'
    $specialNames['DA_Round_Intro3'] = '序盤戦'
    $specialNames['DA_Round_Krugs'] = 'クルーグ'
    $specialNames['DA_Round_Wolves'] = 'ウルフ'
    $specialNames['DA_Round_Raptors'] = 'ラプター'
    $specialNames['DA_Round_Boss_Stage5'] = 'ボス戦'
    $specialNames['DA_Round_Boss_Stage6+'] = 'ボス戦'
    $rows = @(foreach ($stage in 1..$mode.stages.Count) {
        $item = $mode.stages[[string]$stage]
        if (-not $item -or $item.rounds -isnot [System.Collections.IDictionary] -or $item.rounds.Count -notin 1..20 -or
            @($item.rounds.Keys | Where-Object { $_ -cnotmatch '^[1-9][0-9]?$' }).Count) { throw 'RIOT_ROUNDS_INVALID_ROUNDS' }
        $augments = @(); $carousel = @()
        $other = [ordered]@{}
        foreach ($round in 1..$item.rounds.Count) {
            if (-not $item.rounds.Contains([string]$round)) { throw 'RIOT_ROUNDS_INVALID_ROUNDS' }
            $row = $item.rounds[[string]$round]
            $name = [string]$row.name
            if (-not $mode.icons.Contains($name)) { throw 'RIOT_ROUNDS_UNKNOWN_ICON' }
            $number = "$stage-$round"
            switch -CaseSensitive ($name) {
                'DA_Round_Augment' { $augments += $number }
                'DA_Round_Carousel' { $carousel += $number }
                'DA_Round_Combat' { }
                default {
                    if (-not $specialNames.ContainsKey($name)) { throw 'RIOT_ROUNDS_UNKNOWN_TYPE' }
                    $label = $specialNames[$name]
                    $other[$label] = @($other[$label] | Where-Object { $_ }) + $number
                }
            }
        }
        $events = @(foreach ($group in $other.GetEnumerator()) {
            ($group.Value -join '・') + ' ' + $group.Key
        })
        [pscustomobject]@{ id="stage-$stage"; cells=@(
            [string]$stage,
            $(if ($augments.Count) { $augments -join '・' } else { '—' }),
            $(if ($carousel.Count) { $carousel -join '・' } else { '—' }),
            $(if ($events.Count) { $events -join "`n" } else { '—' })
        ) }
    })
    $table = [pscustomobject][ordered]@{
        id='riot-round-schedule'; title='ラウンド進行'; setId=$SetId; patch=$Patch; state='READY'
        columns=@('ステージ','オーグメント','ドラフト','開幕・モンスター戦'); rows=$rows
        sourceName='Riot Data Dragon'; sourceUpdatedAt=(Get-ReferenceTimestampText $SourceUpdatedAt)
        sourceUrl="https://ddragon.leagueoflegends.com/cdn/$Version/data/ja_JP/tft-stage-round-data.json"
        note='通常ルールの基本日程。対人戦と、遭遇による置き換えは掲載していません。'
    }
    Assert-ReferenceTables @($table) $SetId $Patch
    return $table
}

function Get-TftVerifiedRiotRoundReference {
    param([object]$Catalog, [System.Collections.IDictionary]$Report, [string]$CandidateDirectory)
    $pin = [string]$Catalog.set.dataDragonVersion
    $url = "https://ddragon.leagueoflegends.com/cdn/$pin/data/ja_JP/tft-stage-round-data.json"
    $entry = $Report.sources[$url]
    if (-not $entry -or -not $entry.sourceUpdatedAt -or $entry.sha256OfUtf8Text -cnotmatch '^[a-f0-9]{64}$') { return }
    try {
        $cache = Join-Path $CandidateDirectory "round-source-$($entry.sha256OfUtf8Text).json"
        $cached = Test-Path -LiteralPath $cache -PathType Leaf
        $text = if ($cached) { [IO.File]::ReadAllText($cache) }
            else { [string](Invoke-WebRequest -Uri $url -MaximumRedirection 0 -TimeoutSec 15).Content }
        $table = ConvertTo-TftRiotRoundReference -SourceText $text -SourceSha256 $entry.sha256OfUtf8Text `
            -SourceUpdatedAt $entry.sourceUpdatedAt -SetId $Catalog.set.id -Patch $Catalog.set.tftPatch -Version $pin
        if (-not $cached) { [IO.File]::WriteAllText($cache, $text) }
        return $table
    } catch {
        $reason = if ($_.Exception.Message -cmatch '^RIOT_ROUNDS_[A-Z0-9_]+$') { $_.Exception.Message } else { 'SOURCE_UNAVAILABLE' }
        Write-Warning "Riot round schedule omitted: $reason"
    }
}

# The normal (fully sourced) refresh also includes the schedule so approved
# stable releases do not lose a table introduced by catalog-first delivery.
function Get-TftCurrentRiotRoundReference {
    param([string]$SetId, [string]$Patch, [string[]]$Versions, [scriptblock]$Observe, [ref]$VerifiedStandardVersion)
    if ($VerifiedStandardVersion) { $VerifiedStandardVersion.Value = '' }
    if ($SetId -cnotmatch '^TFTSet[0-9]+$' -or [int]$SetId.Substring(6) -lt 19) { return }
    $pins = @(Get-TftRiotCatalogPins -SetId $SetId -Patch $Patch -Versions $Versions)
    if (-not $pins.Count) { return }
    $pin = $pins[0]
    $url = "https://ddragon.leagueoflegends.com/cdn/$pin/data/ja_JP/tft-stage-round-data.json"
    try {
        $response = Invoke-WebRequest -Uri $url -MaximumRedirection 0 -TimeoutSec 15
        $sourceTime = [string]@($response.Headers['Last-Modified'])[0]
        if (-not $sourceTime) { throw 'RIOT_ROUNDS_UNVERIFIED_SOURCE_TIME' }
        $utc = [DateTimeOffset]::Parse($sourceTime, [Globalization.CultureInfo]::InvariantCulture).UtcDateTime.ToString('yyyy-MM-ddTHH:mm:ssZ')
        $text = [string]$response.Content
        $sha = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($text))).ToLowerInvariant()
        $table = ConvertTo-TftRiotRoundReference -SourceText $text -SourceSha256 $sha -SourceUpdatedAt $utc -SetId $SetId -Patch $Patch -Version $pin `
            -VerifiedStandardVersion $VerifiedStandardVersion
        if ($Observe) { & $Observe $url $text | Out-Null }
        return $table
    } catch {
        $reason = if ($_.Exception.Message -cmatch '^RIOT_ROUNDS_[A-Z0-9_]+$') { $_.Exception.Message } else { 'SOURCE_UNAVAILABLE' }
        Write-Warning "Riot round schedule omitted: $reason"
    }
}
