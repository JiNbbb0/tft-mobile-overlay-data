function Get-TftTooltipField($Object, [string]$Key) {
    if ($null -eq $Object) { return $null }
    $property = $Object.PSObject.Properties | Where-Object Name -CEQ $Key | Select-Object -First 1
    if ($property) { return ,$property.Value }
}

function Convert-MetaTftReferenceText([string]$Text, [object[]]$Contexts) {
    if ([string]::IsNullOrWhiteSpace($Text)) { return '' }
    # In an unselected tooltip the alternate active-only styles are hidden.
    $Text = $Text -replace '(?i)<TFTConditionalStyle\b[^>]*inactiveStyle="hide"[^>]*>(?:<[^>]+/>|[^<])*</>', ''
    $missing = '〈数値未照合〉'
    $attribute = [regex]::new('([A-Za-z]+)="([^"]*)"')
    $statNames = @{
        AP='魔力'; AD='攻撃力'; AS='攻撃速度'; Armor='物理防御'; MR='魔法防御'
        HP='体力'; Mana='マナ'; ManaRegen='マナ自動回復'; Crit='クリティカル率'
        CritChance='クリティカル率'; CritDamage='クリティカルダメージ'; Omnivamp='オムニヴァンプ'
        DamageAmp='ダメージ増加'; Physical='物理ダメージ'; Magic='魔法ダメージ'
    }
    $Text = [regex]::Replace($Text, '<(TFTCurveTable|TFTAttribute)\b([^>]*)/?>', {
        param($m)
        $attrs = @{ attributeID=''; row=''; fallbackRow=''; format=''; type=''; icon='' }
        foreach ($pair in $attribute.Matches($m.Groups[2].Value)) { $attrs[$pair.Groups[1].Value] = $pair.Groups[2].Value }
        $reading = $null; $curve = $false
        foreach ($context in $Contexts) {
            if ($attrs.attributeID) {
                $reading = Get-TftTooltipField (Get-TftTooltipField $context 'attributeValues') $attrs.attributeID
                if ($null -ne $reading) { break }
            }
            $row = if ($attrs.row) { $attrs.row } else { $attrs.fallbackRow }
            if (-not $row) { continue }
            foreach ($field in @('curveValues','curveTable')) {
                $reading = Get-TftTooltipField (Get-TftTooltipField $context $field) $row
                if ($null -ne $reading) { $curve = $true; break }
            }
            if ($null -ne $reading) { break }
        }
        $values = [Collections.Generic.List[string]]::new()
        foreach ($entry in @($reading)) {
            if ($null -eq $entry) { continue }
            $n = if ($curve -and $entry -is [array] -and $entry.Count -eq 2) { $entry[1] } elseif (-not $curve) { $entry } else { $null }
            if ($null -eq $n -or $n -is [string] -or $n -is [bool] -or $n -is [array]) { return $missing }
            $v = [double]$n
            if ([double]::IsNaN($v) -or [double]::IsInfinity($v)) { return $missing }
            $percent = $attrs.format -in @('p','percent','invertedPercent','percentMinusOne')
            if ($attrs.format -eq 'invertedPercent') { $v = 1 - $v }
            if ($attrs.format -eq 'percentMinusOne') { $v -= 1 }
            if ($percent) { $v *= 100 }
            $s = $v.ToString('0.##', [Globalization.CultureInfo]::InvariantCulture)
            if ($percent) { $s += '%' }
            if ($values.Count -eq 0 -or $values[-1] -cne $s) { $values.Add($s) }
        }
        $result = if ($values.Count) { $values -join '/' } else { $missing }
        if ($attrs.type -eq 'stat' -and $attrs.icon) {
            $key = $attrs.icon -replace '(?i)^icon\.', ''
            if ($statNames.ContainsKey($key)) { return "$($statNames[$key]) $result" }
            return $missing
        }
        return $result
    })
    $Text = $Text -replace '(?i)<br\s*/?>|\{[^{}]+\.CombatSpacer\}', "`n"
    $Text = $Text -replace '\{[^{}]+\}|@[^@\r\n]+@|%i:[^%\r\n]+%', $missing
    $Text = [Net.WebUtility]::HtmlDecode(($Text -replace '<[^>]+>', '')).Trim()
    if ($Text -match '<[^>]+>|@[^@]+@|%i:|\{\{|\bNaN\b|\bInfinity\b|\uFFFD') { return '' }
    if (-not ($Text.Replace($missing,'') -match '\p{L}')) { return '' }
    return $Text
}

function Add-MetaTftTooltipReferences {
    param([Parameter(Mandatory)]$Catalog, [Parameter(Mandatory)]$Lookup)
    $set = [string]$Catalog.set.id
    $patch = [string]$Catalog.set.tftPatch
    $url = "https://data.metatft.com/lookups/${set}_latest_ja_jp.json"
    $meta = Get-TftTooltipField $Lookup '_metadata'
    $release = [string](Get-TftTooltipField $meta 'release')
    $lookupSet = [string](Get-TftTooltipField $meta 'set')
    $basePatch = [regex]::Match($patch, '^\d+\.\d+').Value
    if ($set -cnotmatch '^TFTSet\d+$' -or $lookupSet -cne $set -or -not $basePatch -or
        $release -cnotmatch ('^rls-' + [regex]::Escape($basePatch) + '\.\d+(?:[.\-]|$)')) {
        throw 'MetaTFT tooltip lookup does not match the selected set and patch family.'
    }
    $isPreview = ([string](Get-TftTooltipField $meta 'patch') -match '(?i)^pbe$' -or $release -match '(?i)(?:^|[.\-])pbe(?:[.\-]|$)')
    $prefix = if ($isPreview) { 'MetaTFT参考（PBE版・本番と異なる場合があります）' } else { 'MetaTFT参考（適用中パッチの数値は未照合）' }
    $counts = [ordered]@{ champions=0; items=0 }
    $pending = [Collections.Generic.List[object]]::new()
    foreach ($group in @('champions','items')) {
        $sourceGroup = if ($group -eq 'champions') { 'units' } else { 'items' }
        $eligible = [Collections.Generic.HashSet[string]]::new([string[]]@($Catalog.$group.id), [StringComparer]::Ordinal)
        $source = [Collections.Generic.Dictionary[string,object]]::new([StringComparer]::Ordinal)
        foreach ($row in @(Get-TftTooltipField $Lookup $sourceGroup)) {
            foreach ($entry in $row) {
                $id = [string](Get-TftTooltipField $entry 'apiName')
                if (-not $eligible.Contains($id)) { continue }
                if ($source.ContainsKey($id)) { throw 'Duplicate exact identity in MetaTFT tooltip source.' }
                $source.Add($id,$entry)
            }
        }
        foreach ($row in $Catalog.$group) {
            $target = if ($group -eq 'champions') { $row.ability } else { $row }
            if (-not $target -or $target.descriptionJa -or -not $source.ContainsKey([string]$row.id)) { continue }
            $entry = $source[[string]$row.id]
            $entity = if ($group -eq 'champions') { Get-TftTooltipField $entry 'ability' } else { $entry }
            $body = Convert-MetaTftReferenceText ([string](Get-TftTooltipField $entity 'desc')) @($entity,$entry)
            $stat = if ($group -eq 'items') { Convert-MetaTftReferenceText ([string](Get-TftTooltipField $entry 'statLine')) @($entry) } else { '' }
            $description = @($body,$stat) | Where-Object { $_ }
            if (-not $description) { continue }
            $pending.Add(@{ target=$target; description="${prefix}`n$($description -join "`n")" })
            $counts[$group]++
        }
    }
    foreach ($row in $pending) { $row.target.descriptionJa = $row.description }
    if ($pending.Count) {
        $Catalog.sources | Add-Member -Force NoteProperty metaTftTooltipReference ([pscustomobject]@{
            url=$url; setId=$set; catalogPatch=$patch; sourceRelease=$release; preview=$isPreview
        })
    }
    return [pscustomobject]$counts
}
