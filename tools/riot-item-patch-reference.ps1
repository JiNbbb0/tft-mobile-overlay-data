# Curated patch-note facts, not inferred item tooltips. A release may expose the
# table only on its exact set+patch and only for exact current catalog IDs.
function Get-RiotItemPatchReference {
    param([string]$RepositoryRoot, [string]$SetId, [string]$Patch, [object[]]$Items)
    if ($SetId -cnotmatch '^TFTSet[0-9]+$' -or $Patch -cnotmatch '^[0-9]+\.[0-9]+[a-z]?$') { return }
    $path = Join-Path $RepositoryRoot "config/reference-tables/$SetId-$Patch-riot-items.json"
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { return }
    $definition = Get-Content -Raw -Encoding utf8 -LiteralPath $path | ConvertFrom-Json -AsHashtable
    $expectedUrl = "https://teamfighttactics.leagueoflegends.com/ja-jp/news/game-updates/teamfight-tactics-patch-$($Patch.Replace('.', '-'))/"
    if ($definition.setId -cne $SetId -or $definition.patch -cne $Patch -or $definition.sourceUrl -cne $expectedUrl -or
        $definition.rows -isnot [array] -or $definition.rows.Count -notin 1..100) { throw 'RIOT_PATCH_REFERENCE_IDENTITY_INVALID' }
    $byId = [Collections.Generic.Dictionary[string,object]]::new([StringComparer]::Ordinal)
    foreach ($item in $Items) {
        if ($item.id -and -not $byId.TryAdd([string]$item.id, $item)) { throw 'RIOT_PATCH_REFERENCE_DUPLICATE_CATALOG_ID' }
    }
    $rows = @(foreach ($reviewed in $definition.rows) {
        if (-not $reviewed.id -or -not $byId.ContainsKey([string]$reviewed.id)) { continue }
        $item = $byId[[string]$reviewed.id]
        if ($item.nameJa -cne $reviewed.nameJa -or -not $item.image) { continue }
        [pscustomobject]@{ id=$item.id; cells=@($item.nameJa, [string]$reviewed.changeJa) }
    })
    if (-not $rows.Count) { return }
    $table = [pscustomobject][ordered]@{
        id='riot-patch-items'; title="$Patch アイテム変更"; setId=$SetId; patch=$Patch; state='READY'
        columns=@('アイテム','変更点'); rows=$rows; sourceName='Riot公式パッチノート'; sourceUrl=$expectedUrl
        sourceUpdatedAt=(Get-ReferenceTimestampText $definition.publishedAtUtc)
        note='初版で変更された主な項目。アイテムの全効果や合成レシピを示す表ではありません。'
    }
    Assert-ReferenceTables @($table) $SetId $Patch
    return $table
}
