function Get-RiotOpeningEncounterReference {
    param([string]$RepositoryRoot, [string]$SetId, [string]$Patch, [string]$Version, [scriptblock]$GetOfficialSource)
    if ($SetId -cnotmatch '^TFTSet[0-9]+$' -or $Patch -cnotmatch '^[0-9]+\.[0-9]+[a-z]?$') { return }
    $config = Join-Path $RepositoryRoot "config/reference-tables/$SetId-$Patch-riot-encounters.json"
    if (-not (Test-Path -LiteralPath $config -PathType Leaf)) { return }
    $definition = Get-Content -Raw -Encoding utf8 -LiteralPath $config | ConvertFrom-Json -AsHashtable
    $expectedUrl = "https://teamfighttactics.leagueoflegends.com/en-us/news/game-updates/teamfight-tactics-patch-$($Patch.Replace('.', '-'))/"
    if ($definition.setId -cne $SetId -or $definition.patch -cne $Patch -or $definition.sourceUrl -cne $expectedUrl -or
        $definition.rows -isnot [array] -or $definition.rows.Count -notin 1..40) { throw 'RIOT_OPENING_REFERENCE_IDENTITY_INVALID' }
    $notes = & $GetOfficialSource $expectedUrl
    if ($notes -notmatch '(?i)new opening encounters' -or $notes -notmatch '(?i)item forge') { throw 'RIOT_OPENING_REFERENCE_NOTES_UNAVAILABLE' }
    $url = "https://ddragon.leagueoflegends.com/cdn/$Version/data/ja_JP/tft-encounters.json"
    $document = (& $GetOfficialSource $url) | ConvertFrom-Json -AsHashtable
    if ($document.version -cne $Version -or -not $document.data) { throw 'RIOT_OPENING_REFERENCE_CATALOG_MISMATCH' }
    $rows = @(foreach ($entry in $definition.rows) {
        if (-not $document.data.Contains($entry.id) -or $document.data[$entry.id].name -cne $entry.nameJa) {
            throw "RIOT_OPENING_REFERENCE_NAME_MISMATCH: $($entry.id)"
        }
        [pscustomobject]@{ id=$entry.id; cells=@([string]$entry.nameJa, [string]$entry.summaryJa) }
    })
    $table = [pscustomobject][ordered]@{
        id='riot-opening-encounters'; title='開幕イベント'; setId=$SetId; patch=$Patch; state='READY'
        columns=@('イベント','効果'); rows=$rows; sourceName='Riot公式パッチノート・Data Dragon'; sourceUrl=$expectedUrl
        sourceUpdatedAt=(Get-ReferenceTimestampText $definition.publishedAtUtc)
        note='公式告知で効果を確認できたイベントのみ。出現率は掲載していません。'
    }
    Assert-ReferenceTables @($table) $SetId $Patch
    return $table
}
