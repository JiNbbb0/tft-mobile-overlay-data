param(
    [string]$SetId = "TFTSet17",
    [int]$SetNumber = 17,
    [string]$SetNameJa = "スペースゴッズ",
    [string]$SetNameEn = "Space Gods",
    [string]$TftPatch = "17.8",
    [string]$RepositoryRootOverride = ""
)

$ErrorActionPreference = "Stop"
Set-StrictMode -Version Latest
Add-Type -AssemblyName System.Net.Http
. (Join-Path $PSScriptRoot 'catalog-image-policy.ps1')
. (Join-Path $PSScriptRoot 'patch-detection-policy.ps1')
. (Join-Path $PSScriptRoot 'normalize/Get-CurrentSetUniverse.ps1')
. (Join-Path $PSScriptRoot 'normalize/Get-EmblemMappings.ps1')
. (Join-Path $PSScriptRoot 'normalize/Resolve-SourceBackedArtifactDescription.ps1')
. (Join-Path $PSScriptRoot 'raw-champion-fallback.ps1')
. (Join-Path $PSScriptRoot 'optional-reference-tables.ps1')
. (Join-Path $PSScriptRoot 'riot-item-patch-reference.ps1')
. (Join-Path $PSScriptRoot 'riot-round-reference.ps1')
. (Join-Path $PSScriptRoot 'riot-prismatic-quest-reference.ps1')
. (Join-Path $PSScriptRoot 'champion-cost-policy.ps1')

$RepositoryRoot = if ($RepositoryRootOverride) {
    [IO.Path]::GetFullPath($RepositoryRootOverride)
} else {
    Split-Path -Parent $PSScriptRoot
}
$AssetRoot = Join-Path $RepositoryRoot "source/current/tft"
$ImageRoot = Join-Path $AssetRoot "images"
$ReportRoot = Join-Path $RepositoryRoot "reports"
$CatalogPath = Join-Path $AssetRoot "tft_catalog.json"
$ManifestPath = Join-Path $RepositoryRoot "source/current/DATA_SOURCE_MANIFEST.json"
$ObservationRoot = Join-Path $RepositoryRoot "build/source-observations"
$FetchedAtUtc = [DateTime]::UtcNow.ToString("yyyy-MM-ddTHH:mm:ssZ")
$UserAgent = "TFT-Mobile-Overlay-Data/1.0 public-catalog-refresh"

$Sources = [ordered]@{
    riotVersions = "https://ddragon.leagueoflegends.com/api/versions.json"
    riotPatch = "https://teamfighttactics.leagueoflegends.com/en-us/news/tags/patch-notes/"
    riotSetOverview = "https://teamfighttactics.leagueoflegends.com/en-us/news/"
    riotTftPolicy = "https://developer.riotgames.com/docs/tft"
    riotLegal = "https://www.riotgames.com/en/legal"
    communityDragonDocs = "https://communitydragon.org/documentation/assets"
    communityDragonJa = "https://raw.communitydragon.org/latest/cdragon/tft/ja_jp.json"
    communityDragonEn = "https://raw.communitydragon.org/latest/cdragon/tft/en_us.json"
    metaTftJapaneseLookup = "https://data.metatft.com/lookups/$($SetId)_latest_ja_jp.json"
    communityDragonChampionBinTemplate = "https://raw.communitydragon.org/latest/game/characters/{0}.cdtb.bin.json"
}

$Client = [Net.Http.HttpClient]::new()
$Client.Timeout = [TimeSpan]::FromSeconds(120)
$Client.DefaultRequestHeaders.UserAgent.ParseAdd($UserAgent)

function Get-Text {
    param([Parameter(Mandatory = $true)][string]$Url)
    for ($attempt = 1; $attempt -le 3; $attempt++) {
        try {
            $text = $Client.GetStringAsync($Url).GetAwaiter().GetResult()
            Write-SourceObservation -Url $Url -Text $text
            return $text
        } catch {
            if ($attempt -eq 3) { throw }
            Start-Sleep -Seconds $attempt
        }
    }
}

function Write-SourceObservation {
    param(
        [Parameter(Mandatory = $true)][string]$Url,
        [Parameter(Mandatory = $true)][string]$Text
    )
    New-Item -ItemType Directory -Force -Path $ObservationRoot | Out-Null
    $sha = [Security.Cryptography.SHA256]::Create()
    $urlBytes = [Text.Encoding]::UTF8.GetBytes($Url)
    $urlKey = ($sha.ComputeHash($urlBytes) | ForEach-Object { $_.ToString('x2') }) -join ''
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
        (($record | ConvertTo-Json).Replace("`r`n", "`n") + "`n"),
        [Text.UTF8Encoding]::new($false)
    )
}

function Write-SourceByteObservation {
    param(
        [Parameter(Mandatory = $true)][string]$Url,
        [Parameter(Mandatory = $true)][byte[]]$Bytes
    )
    New-Item -ItemType Directory -Force -Path $ObservationRoot | Out-Null
    $sha = [Security.Cryptography.SHA256]::Create()
    try {
        $urlKey = ($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($Url)) | ForEach-Object { $_.ToString('x2') }) -join ''
        $responseHash = ($sha.ComputeHash($Bytes) | ForEach-Object { $_.ToString('x2') }) -join ''
    } finally {
        $sha.Dispose()
    }
    $record = [ordered]@{
        sourceUrl = $Url
        finalUrl = $Url
        fetchedAt = [DateTime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ')
        responseHash = $responseHash
        bytes = [int64]$Bytes.Length
    }
    [IO.File]::WriteAllText(
        (Join-Path $ObservationRoot "$urlKey-$responseHash.json"),
        (($record | ConvertTo-Json).Replace("`r`n", "`n") + "`n"),
        [Text.UTF8Encoding]::new($false)
    )
}

function Get-Json {
    param([Parameter(Mandatory = $true)][string]$Url)
    return (Get-Text -Url $Url) | ConvertFrom-Json
}

function Normalize-Text {
    param(
        [AllowNull()][object]$Value,
        [AllowNull()][object]$Effects
    )
    if ($null -eq $Value) { return "" }
    $text = [string]$Value
    $effectValues = @{}
    if ($null -ne $Effects) {
        foreach ($property in $Effects.PSObject.Properties) {
            $effectValues[[string]$property.Name.ToLowerInvariant()] = $property.Value
            $replacement = if ($property.Value -is [Array]) {
                (@($property.Value) | ForEach-Object { Format-AbilityNumber -Value ([double]$_) }) -join "/"
            } elseif ($property.Value -is [ValueType]) {
                Format-AbilityNumber -Value ([double]$property.Value)
            } else {
                [string]$property.Value
            }
            $text = $text -replace [regex]::Escape("@$($property.Name)@"), $replacement
        }
    }
    $text = [regex]::Replace($text, '@([^@]+)@', {
        param($match)
        $expression = [string]$match.Groups[1].Value
        if ($expression -match '^([A-Za-z0-9_]+)(?:\*([0-9.]+))?$') {
            $key = [string]$Matches[1].ToLowerInvariant()
            $multiplier = if ($Matches[2]) { [double]$Matches[2] } else { 1.0 }
            if ($effectValues.ContainsKey($key)) {
                $rawValues = @($effectValues[$key])
                return (@($rawValues | ForEach-Object {
                    Format-AbilityNumber -Value ([double]$_ * $multiplier)
                }) -join '/')
            }
        }
        if ($expression -match '(?i)TFTUnitProperty|Stage|Current') { return '戦闘中の値' }
        return '可変値'
    })
    $text = $text -replace '(?i)<br\s*/?>', "`n"
    $text = $text -replace '<[^>]+>', ''
    $text = $text -replace '\{\{TFT17_SpaceGroove_TheGroove\}\}', '「グルーヴ」'
    $text = $text -replace '\{\{TFT_Keyword_Chill\}\}', '冷気'
    $text = $text -replace '\{\{[^}]+\}\}', '特殊効果'
    $iconLabels = [ordered]@{
        '%i:scaleAP%' = '[魔力]'
        '%i:scaleAD%' = '[攻撃力]'
        '%i:TFTBaseAD%' = '[攻撃力]'
        '%i:scaleArmor%' = '[物理防御]'
        '%i:scaleMR%' = '[魔法防御]'
        '%i:scaleHealth%' = '[体力]'
        '%i:scaleAS%' = '[攻撃速度]'
        '%i:scaleRange%' = '[射程]'
        '%i:set14AmpIcon%' = '[ミィプ]'
    }
    foreach ($icon in $iconLabels.Keys) {
        $text = $text.Replace([string]$icon, [string]$iconLabels[$icon])
    }
    $text = $text -replace '(?i)%i:goldCoins%', 'ゴールド'
    $text = $text -replace '(?i)%i:[^%]+%', ''
    $text = [Net.WebUtility]::HtmlDecode($text)
    return (($text -replace '[ \t]+', ' ') -replace "(`r?`n){3,}", "`n`n").Trim()
}

function Get-MetaTftSeries {
    param(
        [AllowNull()][object]$Container,
        [Parameter(Mandatory = $true)][string]$Name
    )
    if ($null -eq $Container) { return @() }
    $property = $Container.PSObject.Properties[$Name]
    if (-not $property) { return @() }
    $series = @($property.Value)
    if ($series.Count -eq 0) { return @() }
    $values = [Collections.Generic.List[double]]::new()
    foreach ($entry in $series) {
        $entryValues = @($entry)
        $candidate = if ($entryValues.Count -ge 2) { $entryValues[-1] } else { $entry }
        if ($candidate -is [ValueType]) { $values.Add([double]$candidate) }
    }
    return @($values)
}

function Format-MetaTftSeries {
    param(
        [Parameter(Mandatory = $true)][double[]]$Values,
        [AllowEmptyString()][string]$Format = ''
    )
    $formatted = [Collections.Generic.List[string]]::new()
    foreach ($value in $Values) {
        $displayValue = switch ($Format) {
            'percent' { $value * 100; break }
            'p' { $value * 100; break }
            'percentMinusOne' { ($value - 1) * 100; break }
            'invertedPercent' { (1 - $value) * 100; break }
            default { $value }
        }
        $suffix = if ($Format -in @('percent', 'p', 'percentMinusOne', 'invertedPercent')) { '%' } else { '' }
        $rendered = "$(Format-AbilityNumber -Value ([double]$displayValue))$suffix"
        if ($formatted.Count -eq 0 -or $formatted[-1] -ne $rendered) { $formatted.Add($rendered) }
    }
    return @($formatted) -join '/'
}

function Resolve-MetaTftDisplayText {
    param([Parameter(Mandatory = $true)][object]$Entity)
    $text = [string]$Entity.desc
    if (-not $text) { return '' }
    $text = [regex]::Replace($text, '<TFTCurveTable\s+([^>]+)/>', {
        param($match)
        $attributes = [string]$match.Groups[1].Value
        $rowMatch = [regex]::Match($attributes, '(?i)\brow="([^"]+)"')
        $formatMatch = [regex]::Match($attributes, '(?i)\bformat="([^"]+)"')
        if (-not $rowMatch.Success) { throw "METATFT_CURVE_ROW_MISSING entity=$($Entity.apiName)" }
        $rowName = [string]$rowMatch.Groups[1].Value
        $format = if ($formatMatch.Success) { [string]$formatMatch.Groups[1].Value } else { '' }
        $values = @(Get-MetaTftSeries -Container (Get-PropertyValue -Object $Entity -Name 'curveValues') -Name $rowName)
        if ($values.Count -eq 0) { $values = @(Get-MetaTftSeries -Container (Get-PropertyValue -Object $Entity -Name 'curveTable') -Name $rowName) }
        if ($values.Count -eq 0) { throw "METATFT_CURVE_VALUE_UNRESOLVED entity=$($Entity.apiName) row=$rowName" }
        return Format-MetaTftSeries -Values $values -Format $format
    })
    $text = [regex]::Replace($text, '<TFTAttribute\s+([^>]*)/?>', {
        param($match)
        $attributes = [string]$match.Groups[1].Value
        $attributeMatch = [regex]::Match($attributes, '(?i)\battributeId="([^"]+)"')
        $fallbackMatch = [regex]::Match($attributes, '(?i)\bfallbackRow="([^"]+)"')
        $formatMatch = [regex]::Match($attributes, '(?i)\bformat="([^"]+)"')
        $iconMatch = [regex]::Match($attributes, '(?i)\bicon="([^"]+)"')
        $format = if ($formatMatch.Success) { [string]$formatMatch.Groups[1].Value } else { '' }
        $values = @()
        if ($attributeMatch.Success) {
            $attributeId = [string]$attributeMatch.Groups[1].Value
            $values = @(Get-MetaTftSeries -Container (Get-PropertyValue -Object $Entity -Name 'attributeValues') -Name $attributeId)
            if ($values.Count -eq 0 -and $attributeId -match '(?i)Stack|Current|TFTUnitProperty|TFTTraitAttributes') {
                return '戦闘中の状態に応じて変化'
            }
        }
        if ($values.Count -eq 0 -and $fallbackMatch.Success) {
            $values = @(Get-MetaTftSeries -Container (Get-PropertyValue -Object $Entity -Name 'curveTable') -Name ([string]$fallbackMatch.Groups[1].Value))
        }
        if ($values.Count -gt 0) { return Format-MetaTftSeries -Values $values -Format $format }
        if ($iconMatch.Success) {
            $icon = [string]$iconMatch.Groups[1].Value
            if ($icon -match '(?i)health') { return '[体力]' }
            if ($icon -match '(?i)armor') { return '[物理防御]' }
            if ($icon -match '(?i)mana') { return '[マナ]' }
            if ($icon -match '(?i)mr') { return '[魔法防御]' }
            if ($icon -match '(?i)as') { return '[攻撃速度]' }
            if ($icon -match '(?i)ad') { return '[攻撃力]' }
            if ($icon -match '(?i)ap') { return '[魔力]' }
        }
        return ''
    })
    $text = $text -replace '(?i)<img\s+id="[^"]+"\s*/>', ''
    $text = $text -replace '\{[^{}]+\.CombatSpacer\}', "`n"
    $text = [regex]::Replace($text, '\{[^{}]+\}', '戦闘中の状態に応じて変化')
    return Normalize-Text -Value $text -Effects $null
}

function Get-PropertyValue {
    param(
        [AllowNull()][object]$Object,
        [Parameter(Mandatory = $true)][string]$Name
    )
    if ($null -eq $Object) { return $null }
    $property = $Object.PSObject.Properties[$Name]
    if ($property) { return $property.Value }
    return $null
}

function Format-AbilityNumber {
    param([Parameter(Mandatory = $true)][double]$Value)
    $rounded = [Math]::Round($Value, 2)
    if ([Math]::Abs($rounded - [Math]::Round($rounded)) -lt 0.0001) {
        return ([int][Math]::Round($rounded)).ToString([Globalization.CultureInfo]::InvariantCulture)
    }
    return $rounded.ToString('0.##', [Globalization.CultureInfo]::InvariantCulture)
}

function Format-AbilityValues {
    param(
        [AllowNull()][object]$Values,
        [double]$Multiplier = 1.0,
        [switch]$ScaleStatRatio
    )
    $all = @($Values)
    if ($all.Count -eq 0) { return '' }
    $starValues = if ($all.Count -ge 5) { @($all[1..4]) } elseif ($all.Count -ge 4) { @($all[0..3]) } else { @($all) }
    $formatted = @($starValues | ForEach-Object {
        $numeric = [double]$_
        $statMultiplier = if ($ScaleStatRatio -and [Math]::Abs($numeric) -le 10) { 100.0 } else { 1.0 }
        Format-AbilityNumber -Value ($numeric * $Multiplier * $statMultiplier)
    })
    if (@($formatted | Select-Object -Unique).Count -eq 1) { return [string]$formatted[0] }
    return ($formatted -join '/')
}

function Resolve-FormulaNode {
    param(
        [AllowNull()][object]$Node,
        [Parameter(Mandatory = $true)][hashtable]$DataValues,
        [Parameter(Mandatory = $true)][object]$Calculations,
        [Parameter(Mandatory = $true)][hashtable]$Seen
    )
    if ($null -eq $Node) { return '' }
    if ($Node -is [Array]) {
        return (@($Node | ForEach-Object { Resolve-FormulaNode -Node $_ -DataValues $DataValues -Calculations $Calculations -Seen $Seen } | Where-Object { $_ }) -join ' + ')
    }
    if ($Node -isnot [pscustomobject]) {
        if ($Node -is [ValueType]) { return Format-AbilityNumber -Value ([double]$Node) }
        return ''
    }

    $dataValueName = Get-PropertyValue -Object $Node -Name 'mDataValue'
    if ($dataValueName -and $DataValues.ContainsKey([string]$dataValueName)) {
        $hasStatScale = $null -ne (Get-PropertyValue -Object $Node -Name 'mStat')
        return Format-AbilityValues -Values $DataValues[[string]$dataValueName] -ScaleStatRatio:$hasStatScale
    }
    $calculationKey = Get-PropertyValue -Object $Node -Name 'mSpellCalculationKey'
    if ($calculationKey) {
        return Resolve-Calculation -Key ([string]$calculationKey) -DataValues $DataValues -Calculations $Calculations -Seen $Seen
    }
    $number = Get-PropertyValue -Object $Node -Name 'mNumber'
    if ($null -ne $number) { return Format-AbilityNumber -Value ([double]$number) }

    $subpart = Get-PropertyValue -Object $Node -Name 'mSubpart'
    if ($subpart) {
        $subpartDataValue = Get-PropertyValue -Object $subpart -Name 'mDataValue'
        $hasStatScale = $null -ne (Get-PropertyValue -Object $Node -Name 'mStat')
        if ($hasStatScale -and $subpartDataValue -and $DataValues.ContainsKey([string]$subpartDataValue)) {
            return Format-AbilityValues -Values $DataValues[[string]$subpartDataValue] -ScaleStatRatio
        }
        return Resolve-FormulaNode -Node $subpart -DataValues $DataValues -Calculations $Calculations -Seen $Seen
    }
    $subparts = Get-PropertyValue -Object $Node -Name 'mSubparts'
    if ($subparts) {
        return (@($subparts | ForEach-Object { Resolve-FormulaNode -Node $_ -DataValues $DataValues -Calculations $Calculations -Seen $Seen } | Where-Object { $_ }) -join ' + ')
    }

    $left = Get-PropertyValue -Object $Node -Name 'mPart1'
    if (-not $left) { $left = Get-PropertyValue -Object $Node -Name 'part1' }
    $right = Get-PropertyValue -Object $Node -Name 'mPart2'
    if (-not $right) { $right = Get-PropertyValue -Object $Node -Name 'part2' }
    if ($left -or $right) {
        $leftText = Resolve-FormulaNode -Node $left -DataValues $DataValues -Calculations $Calculations -Seen $Seen
        $rightText = Resolve-FormulaNode -Node $right -DataValues $DataValues -Calculations $Calculations -Seen $Seen
        if ($leftText -and $rightText) { return "($leftText)×($rightText)" }
        return "$leftText$rightText"
    }
    return ''
}

function Resolve-Calculation {
    param(
        [Parameter(Mandatory = $true)][string]$Key,
        [Parameter(Mandatory = $true)][hashtable]$DataValues,
        [Parameter(Mandatory = $true)][object]$Calculations,
        [Parameter(Mandatory = $true)][hashtable]$Seen
    )
    if ($Seen.ContainsKey($Key)) { return '' }
    $property = $Calculations.PSObject.Properties[$Key]
    if (-not $property) { return '' }
    $nextSeen = @{} + $Seen
    $nextSeen[$Key] = $true
    $calculation = $property.Value

    $modifiedKey = Get-PropertyValue -Object $calculation -Name 'mModifiedGameCalculation'
    if ($modifiedKey) {
        $base = Resolve-Calculation -Key ([string]$modifiedKey) -DataValues $DataValues -Calculations $Calculations -Seen $nextSeen
        $multiplier = Resolve-FormulaNode -Node (Get-PropertyValue -Object $calculation -Name 'mMultiplier') -DataValues $DataValues -Calculations $Calculations -Seen $nextSeen
        if ($base -and $multiplier) { return "($base)×($multiplier)" }
        return "$base$multiplier"
    }
    return Resolve-FormulaNode -Node (Get-PropertyValue -Object $calculation -Name 'mFormulaParts') -DataValues $DataValues -Calculations $Calculations -Seen $nextSeen
}

function Get-PrimarySpellContext {
    param([Parameter(Mandatory = $true)][object]$BinJson)
    $entries = @($BinJson.PSObject.Properties.Value)
    $record = @($entries | Where-Object { Get-PropertyValue -Object $_ -Name 'spells' } | Select-Object -First 1)
    $spellEntry = $null
    if ($record.Count -gt 0) {
        $spellRef = @((Get-PropertyValue -Object $record[0] -Name 'spells')) | Where-Object { $_ -and [string]$_ -ne '{00000000}' } | Select-Object -First 1
        if ($spellRef) {
            $spellProperty = $BinJson.PSObject.Properties[[string]$spellRef]
            if ($spellProperty) { $spellEntry = $spellProperty.Value }
        }
    }
    if (-not $spellEntry) {
        $spellEntry = @($entries | Where-Object {
            $spell = Get-PropertyValue -Object $_ -Name 'mSpell'
            $spell -and (Get-PropertyValue -Object $spell -Name 'mSpellCalculations')
        } | Select-Object -First 1)
        if ($spellEntry -is [Array]) { $spellEntry = $spellEntry | Select-Object -First 1 }
    }
    if (-not $spellEntry) { return $null }
    $spell = Get-PropertyValue -Object $spellEntry -Name 'mSpell'
    return [pscustomobject]@{
        dataValues = @(Get-PropertyValue -Object $spell -Name 'DataValues') + @(Get-PropertyValue -Object $spell -Name 'mDataValues')
        calculations = Get-PropertyValue -Object $spell -Name 'mSpellCalculations'
    }
}

function Resolve-AbilityDescription {
    param(
        [Parameter(Mandatory = $true)][object]$Champion,
        [Parameter(Mandatory = $true)][string]$BinUrl
    )
    $bin = Get-Json -Url $BinUrl
    $spellContext = Get-PrimarySpellContext -BinJson $bin
    $dataValues = @{}
    $spellVariables = if ($spellContext) { @($spellContext.dataValues) } else { @() }
    foreach ($variable in @($Champion.ability.variables) + $spellVariables) {
        $name = Get-PropertyValue -Object $variable -Name 'name'
        if (-not $name) { $name = Get-PropertyValue -Object $variable -Name 'mName' }
        $values = Get-PropertyValue -Object $variable -Name 'value'
        if ($null -eq $values) { $values = Get-PropertyValue -Object $variable -Name 'values' }
        if ($null -eq $values) { $values = Get-PropertyValue -Object $variable -Name 'mValues' }
        if ($name -and $null -ne $values) { $dataValues[[string]$name] = @($values) }
    }

    $description = [string]$Champion.ability.desc
    foreach ($match in @([regex]::Matches($description, '@([^@]+)@'))) {
        $token = [string]$match.Groups[1].Value
        $baseToken = $token
        $multiplier = 1.0
        if ($token -match '^(.+)\*100$') { $baseToken = [string]$Matches[1]; $multiplier = 100.0 }
        $replacement = ''
        if ($dataValues.ContainsKey($baseToken)) {
            $replacement = Format-AbilityValues -Values $dataValues[$baseToken] -Multiplier $multiplier
        } elseif ($spellContext -and $spellContext.calculations -and $spellContext.calculations.PSObject.Properties[$baseToken]) {
            $replacement = Resolve-Calculation -Key $baseToken -DataValues $dataValues -Calculations $spellContext.calculations -Seen @{}
        } elseif ($baseToken.StartsWith('Modified') -and $dataValues.ContainsKey($baseToken.Substring('Modified'.Length))) {
            $replacement = Format-AbilityValues -Values $dataValues[$baseToken.Substring('Modified'.Length)] -Multiplier $multiplier
        } elseif ($baseToken -match '^TFTUnitProperty') {
            $replacement = '戦闘中に変動'
        } elseif ($baseToken -match '^Augmented') {
            $replacement = ''
        } else {
            # CommunityDragon can expose a new playable unit before every derived
            # tooltip value is available in the champion bin. Never invent a
            # number and never block the entire live-meta publication for it.
            $replacement = '戦闘中に変動'
        }
        $description = $description.Replace([string]$match.Value, [string]$replacement)
    }
    return Normalize-Text -Value $description -Effects $null
}

function Convert-AssetUrl {
    param([AllowNull()][string]$AssetPath)
    if (-not $AssetPath -or $AssetPath.Trim() -in @('None', 'null')) { return "" }
    $normalized = $AssetPath.Replace('\', '/').TrimStart('/').ToLowerInvariant()
    $normalized = $normalized -replace '\.(tex|dds)$', '.png'
    if ($normalized.StartsWith('lol-game-data/assets/')) {
        $relative = $normalized.Substring('lol-game-data/assets/'.Length)
        return "https://raw.communitydragon.org/latest/plugins/rcp-be-lol-game-data/global/default/$relative"
    }
    if ($normalized.StartsWith('assets/')) {
        return "https://raw.communitydragon.org/latest/game/$normalized"
    }
    return "https://raw.communitydragon.org/latest/game/$normalized"
}

function Get-UrlHash {
    param([Parameter(Mandatory = $true)][string]$Value)
    $sha = [Security.Cryptography.SHA256]::Create()
    try {
        $bytes = [Text.Encoding]::UTF8.GetBytes($Value)
        return ([BitConverter]::ToString($sha.ComputeHash($bytes))).Replace('-', '').Substring(0, 24).ToLowerInvariant()
    } finally {
        $sha.Dispose()
    }
}

$DownloadedByUrl = @{}
$DownloadFailures = [Collections.Generic.List[object]]::new()
$PendingDownloads = [Collections.Generic.List[object]]::new()

function Complete-PendingDownloads {
    if ($PendingDownloads.Count -eq 0) { return }

    $tasks = [Threading.Tasks.Task[]]@($PendingDownloads | ForEach-Object { $_.task })
    try {
        [Threading.Tasks.Task]::WaitAll($tasks)
    } catch {
        # Individual failures are retried below so one missing asset does not cancel the batch.
    }

    foreach ($pending in @($PendingDownloads)) {
        $bytes = if ($pending.task.Status -eq [Threading.Tasks.TaskStatus]::RanToCompletion) {
            [byte[]]$pending.task.Result
        } else {
            $null
        }
        for ($attempt = 1; $attempt -le 2 -and ($null -eq $bytes -or $bytes.Length -lt 8); $attempt++) {
            try {
                $bytes = $Client.GetByteArrayAsync([string]$pending.url).GetAwaiter().GetResult()
            } catch {
                if ($attempt -lt 2) { Start-Sleep -Milliseconds 250 }
            }
        }
        if ($null -eq $bytes -or $bytes.Length -lt 8) {
            $DownloadFailures.Add([pscustomobject]@{
                category = [string]$pending.category
                id = [string]$pending.id
                reason = "取得失敗"
                url = [string]$pending.url
            })
            continue
        }
        Write-SourceByteObservation -Url ([string]$pending.url) -Bytes $bytes
        [IO.File]::WriteAllBytes([string]$pending.destination, $bytes)
    }
    $PendingDownloads.Clear()
}

function Save-Asset {
    param(
        [AllowNull()][string]$AssetPath,
        [Parameter(Mandatory = $true)][string]$OwnerId,
        [Parameter(Mandatory = $true)][string]$Category
    )
    $url = Convert-AssetUrl -AssetPath $AssetPath
    if (-not $url) {
        if ($Category -eq "ability") { return "" }
        $DownloadFailures.Add([pscustomobject]@{ category = $Category; id = $OwnerId; reason = "画像パスなし" })
        return ""
    }
    if ($DownloadedByUrl.ContainsKey($url)) { return [string]$DownloadedByUrl[$url] }

    $fileName = (Get-UrlHash -Value $url) + ".png"
    $relativePath = "tft/images/$fileName"
    $destination = Join-Path $ImageRoot $fileName
    if (-not (Test-Path -LiteralPath $destination)) {
        $PendingDownloads.Add([pscustomobject]@{
            category = $Category
            id = $OwnerId
            url = $url
            destination = $destination
            task = $Client.GetByteArrayAsync($url)
        })
    }
    $DownloadedByUrl[$url] = $relativePath
    if ($PendingDownloads.Count -ge 8) { Complete-PendingDownloads }
    return $relativePath
}

function Get-ItemCategory {
    param(
        [Parameter(Mandatory = $true)][object]$Item,
        [AllowNull()][object]$MetaTftItem
    )
    $id = [string]$Item.apiName
    $name = [string]$Item.name
    $tags = if ($MetaTftItem) { @($MetaTftItem.tags) -join ',' } else { '' }
    if ($tags -match 'Item\.Equippable\.Consumable|Item\.Equippable\.Item\.Temporary') { return "消耗品" }
    if ($tags -match 'Item\.Equippable\.Item\.Emblem') { return "紋章" }
    if ($tags -match 'Item\.Equippable\.Item\.Radiant') { return "レディアント" }
    if ($tags -match 'Item\.Equippable\.Item\.Artifact|(^|,)Artifact(,|$)') { return "アーティファクト" }
    if ($tags -match 'Item\.Equippable\.Item\.Support') { return "サポート" }
    if ($tags -match 'Item\.Equippable\.Item\.Component') { return "素材アイテム" }
    if ($tags -match 'Item\.Equippable\.Item\.Craftable') { return "通常完成アイテム" }
    if ($id -match 'Consumable|Remover|Reroller|Duplicator|Reforger|Armory|Anvil') { return "消耗品" }
    if ($name -match '紋章' -or $id -match 'Emblem') { return "紋章" }
    if ($id -match 'Radiant|TFT5_Radiant') { return "レディアント" }
    if ($id -match 'Ornn|Artifact') { return "アーティファクト" }
    if ($id -match 'Support') { return "サポート" }
    if (@($Item.from).Count -eq 2) { return "通常完成アイテム" }
    if ($id -match '^TFT_Item_(BFSword|RecurveBow|NeedlesslyLargeRod|TearOfTheGoddess|ChainVest|NegatronCloak|GiantsBelt|SparringGloves|Spatula)$') { return "素材アイテム" }
    if ($id -match ("^TFT{0}_" -f $SetNumber)) { return "セット固有" }
    return "その他"
}

function Get-AugmentRarity {
    param([Parameter(Mandatory = $true)][object]$Augment)
    $icon = [string]$Augment.icon
    if ($icon -match '(?i)(_III|Prismatic|3)\.tex$') { return "プリズム" }
    if ($icon -match '(?i)(_II|Gold|2)\.tex$') { return "ゴールド" }
    if ($icon -match '(?i)(_I|Silver|1)\.tex$') { return "シルバー" }
    return "分類未取得"
}

function Convert-MetaTftAugmentRarity {
    param([AllowNull()][string]$Value)
    switch ([string]$Value) {
        'Silver' { return 'シルバー' }
        'Gold' { return 'ゴールド' }
        'Prismatic' { return 'プリズム' }
        default { return '' }
    }
}

function To-SearchKeywords {
    param([string[]]$Values)
    return (@($Values | Where-Object { $_ } | ForEach-Object { $_.ToLowerInvariant() } | Select-Object -Unique) -join ' ')
}

New-Item -ItemType Directory -Force -Path $AssetRoot, $ImageRoot, $ReportRoot | Out-Null

$versions = Get-Json -Url $Sources.riotVersions
$dataDragonVersion = [string]@($versions)[0]
$ja = Get-Json -Url $Sources.communityDragonJa
$en = Get-Json -Url $Sources.communityDragonEn
$metaTftLookup = Get-Json -Url $Sources.metaTftJapaneseLookup
Assert-TftLookupMatchesRelease -Lookup $metaTftLookup -SetId $SetId -Patch $TftPatch
$extendedShopCosts = Get-TftVerifiedExtendedShopCosts -Lookup $metaTftLookup -SetId $SetId -Patch $TftPatch
$setJa = $ja.setData | Where-Object { $_.mutator -eq $SetId } | Select-Object -First 1
$setEn = $en.setData | Where-Object { $_.mutator -eq $SetId } | Select-Object -First 1
if (-not $setJa -or -not $setEn) { throw "Set $SetId was not found in CommunityDragon." }

$enChampionMap = @{}
foreach ($entry in $setEn.champions) { $enChampionMap[[string]$entry.apiName] = $entry }
$enTraitMap = @{}
foreach ($entry in $setEn.traits) { $enTraitMap[[string]$entry.apiName] = $entry }
$jaItemMap = @{}
foreach ($entry in $ja.items) { if ($entry.apiName) { $jaItemMap[[string]$entry.apiName] = $entry } }
$enItemMap = @{}
foreach ($entry in $en.items) { if ($entry.apiName) { $enItemMap[[string]$entry.apiName] = $entry } }
$metaTftItemMap = @{}
foreach ($entry in @($metaTftLookup.items)) { if ($entry.apiName) { $metaTftItemMap[[string]$entry.apiName] = $entry } }
$metaTftTraitMap = @{}
foreach ($entry in @($metaTftLookup.traits)) { if ($entry.apiName) { $metaTftTraitMap[[string]$entry.apiName] = $entry } }
$metaTftAugmentMap = @{}
foreach ($entry in @($metaTftLookup.augments)) { if ($entry.apiName) { $metaTftAugmentMap[[string]$entry.apiName] = $entry } }
$metaTftShopUnits = @(
    $metaTftLookup.units |
        Where-Object { $_.shopUnit -eq $true -and (Test-TftPlayableChampionCost $_.cost ([string]$_.apiName) $extendedShopCosts) } |
        Sort-Object cost, name
)

$playableChampions = @(
    $setJa.champions |
        Where-Object {
            $apiName = [string](Get-PropertyValue -Object $_ -Name 'apiName')
            $cost = Get-PropertyValue -Object $_ -Name 'cost'
            $name = Get-PropertyValue -Object $_ -Name 'name'
            $championTraits = Get-PropertyValue -Object $_ -Name 'traits'
            $apiName -and
            (Test-TftPlayableChampionCost $cost $apiName $extendedShopCosts) -and
            $name -and @($championTraits | Where-Object { $_ }).Count -gt 0
        } |
        Sort-Object cost, name
)
$rawChampionFallbackUsed = $false
if ($playableChampions.Count -lt 40) {
    $playableChampions = @(Get-RawSetChampions -SetNumber $SetNumber -SetJa $setJa -SetEn $setEn -ExtendedCosts $extendedShopCosts)
    $rawChampionFallbackUsed = $true
    $Sources['communityDragonRawMap22'] = 'https://raw.communitydragon.org/latest/game/data/maps/shipping/map22/map22.bin.json'
    $Sources['communityDragonJaStringTable'] = 'https://raw.communitydragon.org/latest/game/ja_jp/data/menu/en_us/tft.stringtable.json'
    $Sources['communityDragonEnStringTable'] = 'https://raw.communitydragon.org/latest/game/en_us/data/menu/en_us/tft.stringtable.json'
}
$metaTftChampionCatalogUsed = $false
if ($metaTftShopUnits.Count -ge 40) {
    $sourceChampionById = @{}
    foreach ($sourceChampion in $playableChampions) {
        if ($sourceChampion.apiName) { $sourceChampionById[[string]$sourceChampion.apiName] = $sourceChampion }
    }
    $canonicalChampions = [Collections.Generic.List[object]]::new()
    foreach ($metaUnit in $metaTftShopUnits) {
        $sourceChampion = if ($sourceChampionById.ContainsKey([string]$metaUnit.apiName)) {
            $sourceChampionById[[string]$metaUnit.apiName]
        } else {
            $matched = $null
            foreach ($assetName in @($metaUnit.assetNames)) {
                if ($sourceChampionById.ContainsKey([string]$assetName)) {
                    $matched = $sourceChampionById[[string]$assetName]
                    break
                }
            }
            $matched
        }
        if (-not $sourceChampion) {
            throw "METATFT_CHAMPION_ASSET_MAPPING_MISSING unit=$($metaUnit.apiName) assets=$(@($metaUnit.assetNames) -join ',')"
        }
        $canonicalChampions.Add([pscustomobject]@{
            # Publication IDs must remain compatible with MetaTFT composition and
            # statistics payloads, which use the exact asset identity rather than
            # the display lookup's TFT18_* character identity.
            apiName = [string]$sourceChampion.apiName
            name = [string]$metaUnit.name
            nameEn = [string]$metaUnit.en_name
            cost = [int]$metaUnit.cost
            squareIcon = [string]$sourceChampion.squareIcon
            traits = @($metaUnit.traits)
            ability = [pscustomobject]@{
                name = [string]$metaUnit.ability.name
                nameEn = ''
                desc = [string]$metaUnit.ability.desc
                icon = [string]$sourceChampion.ability.icon
                variables = @()
                metaTftEntity = [pscustomobject]@{
                    apiName = [string]$metaUnit.apiName
                    desc = [string]$metaUnit.ability.desc
                    curveValues = Get-PropertyValue -Object $metaUnit -Name 'curveValues'
                    curveTable = Get-PropertyValue -Object $metaUnit -Name 'curveTable'
                    attributeValues = Get-PropertyValue -Object $metaUnit.ability -Name 'attributeValues'
                }
            }
            stats = $sourceChampion.stats
            metaTftUnit = $metaUnit
        })
    }
    $playableChampions = @($canonicalChampions)
    $metaTftChampionCatalogUsed = $true
}
$championIdsByTraitName = @{}
foreach ($champion in $playableChampions) {
    foreach ($traitName in @(Get-PropertyValue -Object $champion -Name 'traits')) {
        if (-not $championIdsByTraitName.ContainsKey([string]$traitName)) {
            $championIdsByTraitName[[string]$traitName] = [Collections.Generic.List[string]]::new()
        }
        $championIdsByTraitName[[string]$traitName].Add([string]$champion.apiName)
    }
}

$champions = [Collections.Generic.List[object]]::new()
$processed = 0
foreach ($champion in $playableChampions) {
    $id = [string]$champion.apiName
    $english = if ($enChampionMap.ContainsKey($id)) { $enChampionMap[$id] } else { $null }
    $image = Save-Asset -AssetPath ([string]$champion.squareIcon) -OwnerId $id -Category "champion"
    $abilityIcon = Save-Asset -AssetPath ([string]$champion.ability.icon) -OwnerId "$id-ability" -Category "ability"
    $englishName = if ($english) { [string]$english.name } elseif ($champion.PSObject.Properties['nameEn']) { [string]$champion.nameEn } else { "" }
    $championBinUrl = [string]::Format(
        [string]$Sources.communityDragonChampionBinTemplate,
        $id.ToLowerInvariant()
    )
    $abilityDescription = if ($champion.ability.PSObject.Properties['metaTftEntity']) {
        Resolve-MetaTftDisplayText -Entity $champion.ability.metaTftEntity
    } else {
        Resolve-AbilityDescription -Champion $champion -BinUrl $championBinUrl
    }
    $searchValues = @([string]$champion.name, $englishName, $id) + @($champion.traits)
    $champions.Add([pscustomobject][ordered]@{
        id = $id
        nameJa = [string]$champion.name
        nameEn = $englishName
        cost = [int]$champion.cost
        image = $image
        traits = @($champion.traits | Where-Object { $_ })
        ability = [ordered]@{
            nameJa = [string]$champion.ability.name
            nameEn = if ($english) { [string]$english.ability.name } elseif ($champion.ability.PSObject.Properties['nameEn']) { [string]$champion.ability.nameEn } else { "" }
            descriptionJa = $abilityDescription
            valuesSource = if ($champion.ability.PSObject.Properties['metaTftEntity']) { 'MetaTFT current-set Japanese lookup' } else { 'CommunityDragon latest TFT JSON + champion game bin calculations' }
            icon = $abilityIcon
        }
        mana = [ordered]@{ initial = [int]$champion.stats.initialMana; maximum = [int]$champion.stats.mana }
        stats = [ordered]@{
            hp = [double]$champion.stats.hp
            attackDamage = [double]$champion.stats.damage
            attackSpeed = [double]$champion.stats.attackSpeed
            armor = [double]$champion.stats.armor
            magicResist = [double]$champion.stats.magicResist
            range = [double]$champion.stats.range
        }
        searchKeywords = To-SearchKeywords -Values $searchValues
    })
    $processed++
    if ($processed % 25 -eq 0) { Write-Output "Champion assets: $processed/$($playableChampions.Count)" }
}

$traitNames = @(
    $playableChampions |
        ForEach-Object { @(Get-PropertyValue -Object $_ -Name 'traits') } |
        Where-Object { $_ } |
        Sort-Object -Unique
)
$traits = [Collections.Generic.List[object]]::new()
foreach ($traitName in $traitNames) {
    $trait = $setJa.traits | Where-Object { $_.name -eq $traitName } | Select-Object -First 1
    if (-not $trait) { continue }
    $id = [string]$trait.apiName
    $english = if ($enTraitMap.ContainsKey($id)) { $enTraitMap[$id] } else { $null }
    $englishName = if ($english) { [string]$english.name } else { "" }
    $image = Save-Asset -AssetPath ([string]$trait.icon) -OwnerId $id -Category "trait"
    $steps = foreach ($effect in @($trait.effects)) {
        [pscustomobject][ordered]@{
            minimumUnits = [int]$effect.minUnits
            maximumUnits = [int]$effect.maxUnits
            style = [int]$effect.style
            variables = $effect.variables
        }
    }
    $traitDescription = if ($metaTftTraitMap.ContainsKey($id)) {
        Resolve-MetaTftDisplayText -Entity $metaTftTraitMap[$id]
    } else {
        Normalize-Text -Value $trait.desc -Effects $null
    }
    if (-not $traitDescription) {
        $activationSummary = @($steps | ForEach-Object { [int]$_.minimumUnits } | Where-Object { $_ -gt 0 -and $_ -lt 25000 } | Sort-Object -Unique) -join ' / '
        $traitDescription = "MetaTFTでは詳細説明が提供されていません。発動人数: $activationSummary。"
    }
    $traits.Add([pscustomobject][ordered]@{
        id = $id
        nameJa = [string]$trait.name
        nameEn = if ($english) { [string]$english.name } else { "" }
        image = $image
        descriptionJa = $traitDescription
        activationLevels = @($steps)
        championIds = @($championIdsByTraitName[[string]$traitName])
        searchKeywords = To-SearchKeywords -Values @([string]$trait.name, $englishName, $id)
    })
}

$declaredSetItemIds = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
foreach ($id in @($setJa.items)) {
    if ($id) { [void]$declaredSetItemIds.Add([string]$id) }
}
$emblemMappingResult = Get-TftEmblemMappings `
    -Traits @($setJa.traits) `
    -Items @($ja.items) `
    -SetNumber $SetNumber `
    -AllowedItemIds @($setJa.items)
$emblemTraitNameByItemId = @{}
$mappedEmblemIds = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
foreach ($mapping in @($emblemMappingResult.mappings)) {
    $emblemId = [string]$mapping.emblemId
    if (-not $emblemId) { continue }
    [void]$mappedEmblemIds.Add($emblemId)
    $emblemTraitNameByItemId[$emblemId] = [string]$mapping.traitName
}
$currentSetUniverse = Get-TftCurrentSetUniverse `
    -SetNumber $SetNumber `
    -SetData $setJa `
    -AllItems @($ja.items) `
    -AdditionalItemIds @($emblemMappingResult.mappings | ForEach-Object { [string]$_.emblemId }) `
    -ExcludedItemIds @($setJa.augments)
$setItemIds = @{}
foreach ($id in @($currentSetUniverse.itemIds)) { $setItemIds[[string]$id] = $true }
$augmentIds = @{}
foreach ($id in @($setJa.augments)) { $augmentIds[[string]$id] = $true }
$candidateItems = @(
    $currentSetUniverse.items |
        Where-Object {
            $id = [string]$_.apiName
            -not $augmentIds.ContainsKey($id) -and
            $_.name -and $_.icon -and (
                $_.desc -or
                ($metaTftItemMap.ContainsKey($id) -and [string]$metaTftItemMap[$id].desc) -or
                $mappedEmblemIds.Contains($id) -or
                $id -match '(?i)^DA_Artifact_'
            )
        } |
        Sort-Object name, apiName
)
$supplementalItemCount = @(
    $currentSetUniverse.itemIds |
        Where-Object { -not $declaredSetItemIds.Contains([string]$_) }
).Count
Write-Output "Current-set item universe: Declared=$($declaredSetItemIds.Count) Included=$(@($currentSetUniverse.itemIds).Count) Supplemental=$supplementalItemCount MappedEmblems=$($mappedEmblemIds.Count) EmblemAmbiguities=$(@($emblemMappingResult.ambiguous).Count) Exclusions=$(@($currentSetUniverse.explicitExclusions).Count) MissingSeeds=$(@($currentSetUniverse.missingSeedIds).Count)"

$items = [Collections.Generic.List[object]]::new()
$processed = 0
foreach ($item in $candidateItems) {
    $id = [string]$item.apiName
    $english = if ($enItemMap.ContainsKey($id)) { $enItemMap[$id] } else { $null }
    $metaTftItem = if ($metaTftItemMap.ContainsKey($id)) { $metaTftItemMap[$id] } else { $null }
    $englishName = if ($english) { [string]$english.name } else { "" }
    $image = Save-Asset -AssetPath ([string]$item.icon) -OwnerId $id -Category "item"
    $itemDescriptionJa = if ($metaTftItem) { Resolve-MetaTftDisplayText -Entity $metaTftItem } else { Normalize-Text -Value $item.desc -Effects $item.effects }
    if (-not $itemDescriptionJa -and $emblemTraitNameByItemId.ContainsKey($id)) {
        $itemDescriptionJa = "装備者に「$([string]$emblemTraitNameByItemId[$id])」特性を付与する。"
    }
    if (-not $itemDescriptionJa -and $id -match '(?i)^DA_Artifact_') {
        $descriptionSource = Get-TftSourceBackedArtifactDescriptionCandidate -TargetItem $item -AllItems @($ja.items)
        $itemDescriptionJa = Normalize-Text -Value $descriptionSource.desc -Effects $descriptionSource.effects
    }
    if (-not $itemDescriptionJa) { throw "ITEM_DESCRIPTION_UNRESOLVED id=$id" }
    $items.Add([pscustomobject][ordered]@{
        id = $id
        nameJa = Normalize-Text -Value $(if ($metaTftItem -and $metaTftItem.name) { $metaTftItem.name } else { $item.name }) -Effects $item.effects
        nameEn = if ($metaTftItem -and $metaTftItem.en_name) { [string]$metaTftItem.en_name } elseif ($english) { Normalize-Text -Value $english.name -Effects $english.effects } else { "" }
        image = $image
        descriptionJa = $itemDescriptionJa
        stats = $item.effects
        recipe = @($item.from | Where-Object { $_ })
        restrictions = [ordered]@{
            unique = [bool]$item.unique
            composition = @($item.composition | Where-Object { $_ })
            incompatibleTraits = @($item.incompatibleTraits | Where-Object { $_ })
        }
        category = Get-ItemCategory -Item $item -MetaTftItem $metaTftItem
        searchKeywords = To-SearchKeywords -Values @([string]$item.name, $englishName, $id)
    })
    $processed++
    if ($processed % 100 -eq 0) { Write-Output "Item assets: $processed/$($candidateItems.Count)" }
}

$augments = [Collections.Generic.List[object]]::new()
$skippedAugments = [Collections.Generic.List[object]]::new()
$processed = 0
$activeAugmentIds = @($setJa.augments | Sort-Object -Unique)
foreach ($augmentId in $activeAugmentIds) {
    $id = [string]$augmentId
    if (-not $jaItemMap.ContainsKey($id)) {
        $skippedAugments.Add([pscustomobject]@{ id = $id; reason = "日本語データに定義なし" })
        continue
    }
    $augment = $jaItemMap[$id]
    $metaTftAugment = if ($metaTftAugmentMap.ContainsKey($id)) { $metaTftAugmentMap[$id] } else { $null }
    if (-not $augment.name -or -not $augment.desc -or -not $augment.icon) {
        $skippedAugments.Add([pscustomobject]@{ id = $id; reason = "名前・説明・画像のいずれかが欠損" })
        continue
    }
    $english = if ($enItemMap.ContainsKey($id)) { $enItemMap[$id] } else { $null }
    $englishName = if ($english) { [string]$english.name } else { "" }
    $searchValues = @([string]$augment.name, $englishName, $id) + @($augment.associatedTraits)
    $image = Save-Asset -AssetPath ([string]$augment.icon) -OwnerId $id -Category "augment"
    $augmentAssociatedTraits = @(
        if ($metaTftAugment) { @($metaTftAugment.associatedTraits | Where-Object { $_ }) }
        else { @($augment.associatedTraits | Where-Object { $_ }) }
    )
    $augments.Add([pscustomobject][ordered]@{
        id = $id
        nameJa = if ($metaTftAugment) { Normalize-Text -Value $metaTftAugment.name -Effects $null } else { Normalize-Text -Value $augment.name -Effects $augment.effects }
        nameEn = if ($metaTftAugment -and $metaTftAugment.en_name) { [string]$metaTftAugment.en_name } elseif ($english) { Normalize-Text -Value $english.name -Effects $english.effects } else { "" }
        image = $image
        rarity = if ($metaTftAugment) { Convert-MetaTftAugmentRarity -Value ([string]$metaTftAugment.rarity) } else { Get-AugmentRarity -Augment $augment }
        descriptionJa = if ($metaTftAugment) { Resolve-MetaTftDisplayText -Entity $metaTftAugment } else { Normalize-Text -Value $augment.desc -Effects $augment.effects }
        associatedTraits = @($augmentAssociatedTraits)
        associatedChampionIds = @()
        associatedItemIds = @($augment.composition | Where-Object { $_ })
        searchKeywords = To-SearchKeywords -Values $searchValues
    })
    $processed++
    if ($processed % 75 -eq 0) { Write-Output "Augment assets: $processed/$($activeAugmentIds.Count)" }
}

Complete-PendingDownloads

$expectedChampionIds = @($playableChampions | ForEach-Object { [string]$_.apiName } | Where-Object { $_ } | Sort-Object -Unique)
$expectedTraitIds = @(
    foreach ($traitName in $traitNames) {
        $sourceTrait = @($setJa.traits | Where-Object { [string]$_.name -eq [string]$traitName }) | Select-Object -First 1
        if ($sourceTrait -and $sourceTrait.apiName) { [string]$sourceTrait.apiName }
    }
    ) | Sort-Object -Unique
$expectedItemIds = @($candidateItems | ForEach-Object { [string]$_.apiName } | Where-Object { $_ } | Sort-Object -Unique)
$expectedAugmentIds = @(
    foreach ($augmentId in $activeAugmentIds) {
        if ($jaItemMap.ContainsKey([string]$augmentId)) { [string]$augmentId }
    }
)

$officialStandardVersion = ''
$observeOfficialReference = {
    param($Url, $Text)
    Write-SourceObservation -Url $Url -Text $Text
}
$catalog = [pscustomobject][ordered]@{
    schemaVersion = 1
    fetchedAtUtc = $FetchedAtUtc
    set = [ordered]@{
        id = $SetId
        number = $SetNumber
        nameJa = $SetNameJa
        nameEn = $SetNameEn
        tftPatch = $TftPatch
        dataDragonVersion = $dataDragonVersion
        modes = @("通常", "ハイパーロール", "ダブルアップ", "トッカーの試練を含むPvE")
        mechanics = @()
    }
    sources = $Sources
    sourceUniverse = [ordered]@{
        evidenceKind = 'COMMUNITYDRAGON_CURRENT_SET'
        setId = $SetId
        championIds = $expectedChampionIds
        traitIds = $expectedTraitIds
        itemIds = $expectedItemIds
        augmentIds = $expectedAugmentIds
    }
    champions = @($champions)
    traits = @($traits)
    items = @($items)
    augments = @($augments)
    systemData = [ordered]@{
        referenceTables = @(
            Get-OptionalReferenceTables -RepositoryRoot $RepositoryRoot -SetId $SetId -Patch $TftPatch -JapaneseItems $jaItemMap -CurrentSetData $setJa
            Get-RiotItemPatchReference -RepositoryRoot $RepositoryRoot -SetId $SetId -Patch $TftPatch -Items @($items)
            Get-TftCurrentRiotRoundReference -SetId $SetId -Patch $TftPatch -Versions $versions `
                -Observe $observeOfficialReference -VerifiedStandardVersion ([ref]$officialStandardVersion)
        )
        shopOdds = @()
        experienceTable = @()
        stageDefinitions = @()
        status = "公式またはCommunityDragonの統一構造から未取得"
    }
}
$catalog.systemData.referenceTables += @(Get-TftCurrentRiotPrismaticQuestReference -RepositoryRoot $RepositoryRoot `
    -Catalog $catalog -VerifiedStandardVersion $officialStandardVersion -Observe $observeOfficialReference)

$json = $catalog | ConvertTo-Json -Depth 30
[IO.File]::WriteAllText($CatalogPath, ($json.Replace("`r`n", "`n") + "`n"), [Text.UTF8Encoding]::new($false))

$allRecords = @($champions) + @($traits) + @($items) + @($augments)
$missingName = @($allRecords | Where-Object { -not $_.nameJa })
$missingDescription = @($champions | Where-Object { -not $_.ability.descriptionJa }) +
    @($traits | Where-Object { -not $_.descriptionJa }) +
    @($items | Where-Object { -not $_.descriptionJa }) +
    @($augments | Where-Object { -not $_.descriptionJa })
$missingImage = @(
    $allRecords | Where-Object {
        -not $_.image -or
        -not (Test-Path -LiteralPath (Join-Path $AssetRoot ([string]$_.image -replace '^tft/', '')))
    }
)
$referencedImagePaths = @(
    @($champions | ForEach-Object { $_.image }) +
    @($champions | ForEach-Object { $_.ability.icon }) +
    @($traits | ForEach-Object { $_.image }) +
    @($items | ForEach-Object { $_.image }) +
    @($augments | ForEach-Object { $_.image })
) | Where-Object { $_ } | Sort-Object -Unique

# Reuse unchanged assets during generation, then remove only files that the
# newly generated catalog no longer references. The refresh coordinator keeps
# a complete source backup, so a later validation failure still restores the
# previous known-good set atomically.
if ($missingImage.Count -gt 0 -or $DownloadFailures.Count -gt 0) {
    foreach ($failure in $DownloadFailures) {
        Write-Warning ("Catalog asset failure: category={0} id={1} reason={2} url={3}" -f $failure.category, $failure.id, $failure.reason, $failure.url)
    }
    throw "Catalog images are incomplete; refusing to prune the previous asset set. Missing=$($missingImage.Count) Downloads=$($DownloadFailures.Count)"
}
$prunedImageNames = @(Remove-UnreferencedCatalogImages -ImageRoot $ImageRoot -ReferencedImagePaths $referencedImagePaths)
$assetFiles = @(Get-ChildItem -LiteralPath $ImageRoot -File -Filter *.png)
$badPng = [Collections.Generic.List[string]]::new()
foreach ($file in $assetFiles) {
    $bytes = [IO.File]::ReadAllBytes($file.FullName)
    if ($bytes.Length -lt 8 -or $bytes[0] -ne 137 -or $bytes[1] -ne 80 -or $bytes[2] -ne 78 -or $bytes[3] -ne 71) {
        $badPng.Add($file.Name)
    }
}
$duplicateIds = @($allRecords | Group-Object id | Where-Object Count -gt 1)
$duplicateContentHashes = @(
    $assetFiles |
        ForEach-Object { [pscustomobject]@{ path = $_.Name; hash = (Get-FileHash -Algorithm SHA256 $_.FullName).Hash } } |
        Group-Object hash |
        Where-Object Count -gt 1
)
$catalogRoundTripValid = $true
try {
    $null = $json | ConvertFrom-Json
} catch {
    $catalogRoundTripValid = $false
}
$mojibakeMatches = @([regex]::Matches($json, [char]0xFFFD))
$championIdSet = @{}
foreach ($champion in $champions) { $championIdSet[[string]$champion.id] = $true }
$traitNameSet = @{}
foreach ($trait in $traits) { $traitNameSet[[string]$trait.nameJa] = $true }
$invalidChampionTraitReferences = @(
    $champions | ForEach-Object {
        $champion = $_
        @($champion.traits) | Where-Object { -not $traitNameSet.ContainsKey([string]$_) } | ForEach-Object {
            "$($champion.id) -> $_"
        }
    }
)
$invalidTraitChampionReferences = @(
    $traits | ForEach-Object {
        $trait = $_
        @($trait.championIds) | Where-Object { -not $championIdSet.ContainsKey([string]$_) } | ForEach-Object {
            "$($trait.id) -> $_"
        }
    }
)
$invalidRecipeReferences = @(
    $items | ForEach-Object {
        $item = $_
        @($item.recipe) | Where-Object { -not $jaItemMap.ContainsKey([string]$_) } | ForEach-Object {
            "$($item.id) -> $_"
        }
    }
)
$expectedChampionIds = @{}
foreach ($expectedChampion in $playableChampions) {
    $expectedChampionIds[[string]$expectedChampion.apiName] = $true
}
$outOfSetChampions = @($champions | Where-Object { -not $expectedChampionIds.ContainsKey([string]$_.id) })
$missingReferencedImagePaths = @(
    $referencedImagePaths | Where-Object {
        -not (Test-Path -LiteralPath (Join-Path $AssetRoot ([string]$_ -replace '^tft/', '')))
    }
)
$unreferencedAssetFiles = @(
    $assetFiles | Where-Object { "tft/images/$($_.Name)" -notin $referencedImagePaths }
)
$categoryCoverage = @($items | Group-Object category | Sort-Object Name | ForEach-Object { "- $($_.Name): $($_.Count)件" }) -join [Environment]::NewLine

$coverage = @"
# DATA COVERAGE REPORT

生成日時: $FetchedAtUtc
対象: $SetNameJa / Set $SetNumber / TFT patch $TftPatch
Data Dragon配布版: $dataDragonVersion

| カテゴリ | 取得元件数 | 組み込み件数 | 欠損件数 | 画像欠損 | 日本語説明欠損 |
|---|---:|---:|---:|---:|---:|
| チャンピオン | $($playableChampions.Count) | $($champions.Count) | $($playableChampions.Count - $champions.Count) | $(@($champions | Where-Object {-not $_.image}).Count) | $(@($champions | Where-Object {-not $_.ability.descriptionJa}).Count) |
| 特性 | $($traitNames.Count) | $($traits.Count) | $($traitNames.Count - $traits.Count) | $(@($traits | Where-Object {-not $_.image}).Count) | $(@($traits | Where-Object {-not $_.descriptionJa}).Count) |
| アイテム | $($candidateItems.Count) | $($items.Count) | $($candidateItems.Count - $items.Count) | $(@($items | Where-Object {-not $_.image}).Count) | $(@($items | Where-Object {-not $_.descriptionJa}).Count) |
| オーグメント | $($activeAugmentIds.Count) | $($augments.Count) | $($activeAugmentIds.Count - $augments.Count) | $(@($augments | Where-Object {-not $_.image}).Count) | $(@($augments | Where-Object {-not $_.descriptionJa}).Count) |

統計値はこの静的カタログへ混在させず、``source/current/tft_static_snapshot.json``で扱う。

## アイテムカテゴリ内訳

$categoryCoverage
"@
[IO.File]::WriteAllText((Join-Path $ReportRoot "DATA_COVERAGE_REPORT.md"), $coverage, [Text.UTF8Encoding]::new($false))

$sourceManifest = [pscustomobject][ordered]@{
    generatedAtUtc = $FetchedAtUtc
    targetSet = $catalog.set
    sources = @(
        [ordered]@{ name = "Riot Data Dragon versions"; url = $Sources.riotVersions; type = "Riot公式"; use = "最新配布版番号"; terms = "Riot Developer Policy / Legal Notices" },
        [ordered]@{ name = "TFT patch $TftPatch"; url = $Sources.riotPatch; type = "Riot公式"; use = "現行パッチ確認"; terms = "Riot website terms" },
        [ordered]@{ name = "TFT Set $SetNumber news"; url = $Sources.riotSetOverview; type = "Riot公式"; use = "セット情報の確認先"; terms = "Riot website terms" },
        [ordered]@{ name = "Riot TFT Developer Policy"; url = $Sources.riotTftPolicy; type = "Riot公式"; use = "製品登録・許容機能・ゲーム整合性の確認"; terms = "Riot Developer Policy" },
        [ordered]@{ name = "Riot Legal"; url = $Sources.riotLegal; type = "Riot公式"; use = "知的財産・利用条件へのリンク"; terms = "Riot Legal Notices" },
        [ordered]@{ name = "CommunityDragon asset documentation"; url = $Sources.communityDragonDocs; type = "CommunityDragon公式文書"; use = "静的JSON・画像の取得規則"; terms = "Riot Legal Jibber Jabber; CommunityDragon is not endorsed by Riot" },
        [ordered]@{ name = "CommunityDragon TFT ja_jp"; url = $Sources.communityDragonJa; type = "Riotクライアント抽出コミュニティ配布"; use = "日本語静的データと画像パス"; terms = "Riot Legal Jibber Jabber; CommunityDragon is not endorsed by Riot" },
        [ordered]@{ name = "CommunityDragon TFT en_us"; url = $Sources.communityDragonEn; type = "Riotクライアント抽出コミュニティ配布"; use = "英語名"; terms = "Riot Legal Jibber Jabber; CommunityDragon is not endorsed by Riot" }
        [ordered]@{ name = "CommunityDragon champion calculation bins"; url = $Sources.communityDragonChampionBinTemplate; type = "Riotクライアント抽出コミュニティ配布"; use = "チャンピオンスキル数式の現在値解決"; terms = "Riot Legal Jibber Jabber; CommunityDragon is not endorsed by Riot" }
        [ordered]@{ name = "MetaTFT Japanese lookup"; url = $Sources.metaTftJapaneseLookup; type = "公開配信データ"; use = "現在セットの名称・ID・表示文言の照合"; terms = "Public endpoint; availability and terms must be monitored" }
        if (@($catalog.systemData.referenceTables | Where-Object { $_.id -eq 'wisp_tiers' -and $_.state -eq 'READY' }).Count -gt 0) {
            [ordered]@{name='MetaTFT Wisp editorial ratings';url='https://api-hc.metatft.com/tft-stat-api/wisp_tiers';type='公開編集評価';use='強さ評価だけ。ユーザー許可により採用。現行セットIDとパッチ公開後の更新を照合';terms='Public endpoint; not a statistical win-rate ranking; availability and terms must be monitored'}
        }
        if (@($catalog.systemData.referenceTables | Where-Object { $_.id -eq 'wisp_reference' -and $_.state -eq 'READY' }).Count -gt 0) {
            $referenceDefinition = Get-Content -Raw -Encoding UTF8 (Join-Path $RepositoryRoot "config/reference-tables/$SetId-$TftPatch.json") | ConvertFrom-Json
            [ordered]@{ name='Little Buddy Bot Wisp public sheet'; url=$referenceDefinition.csvUrl; type='公開されたゲーム事実'; use='照合済みの価格・効果・条件のみ'; terms='Little Buddy Bot terms attribute TFT content to Riot; no partnership or commercial redistribution license claimed' }
            [ordered]@{ name='Little Buddy Bot Wisp page'; url=$referenceDefinition.pageUrl; type='公開ページ'; use='表の対象パッチ確認'; terms='https://www.littlebuddybot.com/terms-of-service' }
            [ordered]@{ name='Riot reference verification notes'; url=$referenceDefinition.officialUrl; type='Riot公式'; use='定義作成時の18.3・18.3B・hotfix照合。自動で新パッチの翻訳を生成したとはみなさない'; terms='Riot website terms' }
        }
        if ($rawChampionFallbackUsed) {
            [ordered]@{ name = "CommunityDragon raw Map22"; url = $Sources.communityDragonRawMap22; type = "Riotクライアント抽出コミュニティ配布"; use = "derivedデータ欠損時の現在セットshop roster復元"; terms = "Riot Legal Jibber Jabber; CommunityDragon is not endorsed by Riot" }
            [ordered]@{ name = "CommunityDragon Japanese string table"; url = $Sources.communityDragonJaStringTable; type = "Riotクライアント抽出コミュニティ配布"; use = "raw rosterの日本語表示復元"; terms = "Riot Legal Jibber Jabber; CommunityDragon is not endorsed by Riot" }
            [ordered]@{ name = "CommunityDragon English string table"; url = $Sources.communityDragonEnStringTable; type = "Riotクライアント抽出コミュニティ配布"; use = "raw rosterの英語表示復元"; terms = "Riot Legal Jibber Jabber; CommunityDragon is not endorsed by Riot" }
        }
    )
}
[IO.File]::WriteAllText($ManifestPath, (($sourceManifest | ConvertTo-Json -Depth 10).Replace("`r`n", "`n") + "`n"), [Text.UTF8Encoding]::new($false))

$missing = @"
# MISSING DATA REPORT

生成日時: $FetchedAtUtc

- 名前欠損: $($missingName.Count)
- 日本語説明欠損: $($missingDescription.Count)
- 画像参照欠損: $($missingImage.Count)
- 画像取得失敗: $($DownloadFailures.Count)
- ID重複: $($duplicateIds.Count)
- JSON再解析エラー: $(if ($catalogRoundTripValid) { 0 } else { 1 })
- Unicode置換文字: $($mojibakeMatches.Count)
- チャンピオン→特性の不正参照: $($invalidChampionTraitReferences.Count)
- 特性→チャンピオンの不正参照: $($invalidTraitChampionReferences.Count)
- 合成レシピの存在しない参照: $($invalidRecipeReferences.Count)
- 対象セット外チャンピオン: $($outOfSetChampions.Count)
- ショップ確率: 未取得
- 必要経験値: 未取得
- ステージ・ラウンド定義: 未取得
- オーグメント平均順位・使用率・Top4率・勝率: Riot方針変更後の信頼できる公開値を確認できず未取得

## 除外されたオーグメント

$(@($skippedAugments | ForEach-Object { "- $($_.id): $($_.reason)" }) -join [Environment]::NewLine)

欠損はUIで「未取得」と表示し、架空値で補完しない。
"@
[IO.File]::WriteAllText((Join-Path $ReportRoot "MISSING_DATA_REPORT.md"), $missing, [Text.UTF8Encoding]::new($false))

$assetReport = @"
# ASSET VALIDATION REPORT

生成日時: $FetchedAtUtc

- PNGファイル数: $($assetFiles.Count)
- PNGシグネチャ不正: $($badPng.Count)
- 同一内容の重複画像グループ: $($duplicateContentHashes.Count)
- 参照画像欠損: $($missingImage.Count)
- 全画像参照数（スキル画像を含む）: $($referencedImagePaths.Count)
- 実ファイルがない参照: $($missingReferencedImagePaths.Count)
- 未参照のカタログ画像: $($unreferencedAssetFiles.Count)
- 今回安全に削除した旧画像: $($prunedImageNames.Count)
- ダウンロード失敗: $($DownloadFailures.Count)
- カタログJSON: ``source/current/tft/tft_catalog.json``
- 画像ディレクトリ: ``source/current/tft/images/``

画像URL単位でファイルを共有し、同一URLの重複保存を防止した。内容ハッシュ重複はレポート対象とする。
"@
[IO.File]::WriteAllText((Join-Path $ReportRoot "ASSET_VALIDATION_REPORT.md"), $assetReport, [Text.UTF8Encoding]::new($false))

Write-Output "Catalog: $CatalogPath"
Write-Output "Set=$SetId Patch=$TftPatch DataDragon=$dataDragonVersion"
Write-Output "Champions=$($champions.Count) Traits=$($traits.Count) Items=$($items.Count) Augments=$($augments.Count) Images=$($assetFiles.Count)"
Write-Output "MissingImages=$($missingImage.Count) DownloadFailures=$($DownloadFailures.Count) BadPng=$($badPng.Count)"

$Client.Dispose()
