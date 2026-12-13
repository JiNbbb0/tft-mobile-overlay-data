$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
. (Join-Path $PSScriptRoot 'champion-cost-policy.ps1')

$catalogPath = Join-Path $PSScriptRoot 'refresh-catalog.ps1'
$gatedPath = Join-Path $PSScriptRoot 'refresh-live-data-gated.ps1'
$obsoleteHotfixPath = Join-Path (Split-Path -Parent $PSScriptRoot) '.github/workflows/one-shot-current-set-champion-hotfix.yml'
foreach ($path in @($catalogPath, $gatedPath)) {
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { throw "Missing source under test: $path" }
}

$catalog = [IO.File]::ReadAllText($catalogPath).Replace("`r`n", "`n")
$gated = [IO.File]::ReadAllText($gatedPath).Replace("`r`n", "`n")

if ($catalog -match '\$playableChampions\s*=\s*@\([\s\S]{0,900}?apiName\s+-match\s+"\^TFT\$\{SetNumber\}_"') {
    throw 'Playable champion selection must not depend on a TFT{SetNumber}_ API-name prefix.'
}
if (-not $catalog.Contains('Get-PropertyValue -Object $_ -Name ''traits''')) {
    throw 'Playable champion selection must access traits through the safe property accessor.'
}
if (-not $catalog.Contains('Get-PropertyValue -Object $champion -Name ''traits''')) {
    throw 'Trait-name flattening must tolerate champion records without a direct traits property.'
}
if (-not $catalog.Contains('$expectedChampionIds = @{}')) {
    throw 'Out-of-set validation must use the actual selected current-set champion IDs.'
}

# New-set fallback is permanent generator behavior. The gate may inspect source
# readiness, but it must never rewrite production scripts at runtime.
if (-not $catalog.Contains(". (Join-Path `$PSScriptRoot 'raw-champion-fallback.ps1')") -or
    -not $catalog.Contains('Get-RawSetChampions -SetNumber $SetNumber')) {
    throw 'Current-set catalog does not contain its permanent raw LIVE champion fallback.'
}
if ($gated.Contains('$catalogText') -or $gated.Contains('Write-Utf8NoBom') -or $gated -match 'setNumber\s+-eq\s+18') {
    throw 'Source-readiness gate must not self-modify generators or contain a Set 18 patch.'
}
if (Test-Path -LiteralPath $obsoleteHotfixPath -PathType Leaf) {
    throw 'Obsolete one-shot workflow can rewrite production generators and must not be present.'
}

# Synthetic behavior fixture: current-set membership is data membership, not a
# namespace-prefix guess. DA_18_* is valid for Set 18, while malformed records
# are ignored without StrictMode property errors.
$fixture = @(
    [pscustomobject]@{ apiName='DA_18_Ahri'; cost=4; name='Ahri'; traits=@('Witch') },
    [pscustomobject]@{ apiName='TFT18_Kobuko'; cost=2; name='Kobuko'; traits=@('Brawler') },
    [pscustomobject]@{ apiName='DA_18_NoTraits'; cost=1; name='Broken' },
    [pscustomobject]@{ apiName='DA_18_ZeroCost'; cost=0; name='Internal'; traits=@('Internal') }
)
function Get-SafeProperty($Object, [string]$Name) {
    if ($null -eq $Object) { return $null }
    $p = $Object.PSObject.Properties[$Name]
    if ($p) { return $p.Value }
    return $null
}
$selected = @(
    $fixture | Where-Object {
        $id = [string](Get-SafeProperty $_ 'apiName')
        $cost = Get-SafeProperty $_ 'cost'
        $name = Get-SafeProperty $_ 'name'
        $traits = Get-SafeProperty $_ 'traits'
        $id -and (Test-TftPlayableChampionCost $cost $id) -and $name -and @($traits | Where-Object { $_ }).Count -gt 0
    }
)
if ($selected.Count -ne 2) { throw "Current-set membership fixture selected $($selected.Count), expected 2." }
if (@($selected.apiName) -notcontains 'DA_18_Ahri') { throw 'DA_18 current-set champion was incorrectly rejected.' }

$lookup = [pscustomobject]@{
    _metadata=[pscustomobject]@{set='TFTSet20'; patch='20.1'; release='rls-20.1.0.Shipping.live'}
    units=@(
        [pscustomobject]@{apiName='DA_VerifiedExtendedUnit'; assetNames=@('DA_VerifiedExtendedAlias'); shopUnit=$true; cost=7},
        [pscustomobject]@{apiName='DA_BoardHelper'; shopUnit=$false; cost=7},
        [pscustomobject]@{apiName='DA_FractionalCost'; shopUnit=$true; cost=6.5}
    )
}
$costs = Get-TftVerifiedExtendedShopCosts $lookup TFTSet20 '20.1'
if (-not (Test-TftPlayableChampionCost 7 'DA_VerifiedExtendedUnit' $costs) -or
    -not (Test-TftPlayableChampionCost 7 'DA_VerifiedExtendedAlias' $costs) -or
    (Test-TftPlayableChampionCost 6 'DA_VerifiedExtendedUnit' $costs) -or
    (Test-TftPlayableChampionCost 7 'da_verifiedextendedunit' $costs) -or
    (Test-TftPlayableChampionCost 7 'DA_BoardHelper' $costs) -or
    (Test-TftPlayableChampionCost 6.5 'DA_FractionalCost' $costs) -or
    (Test-TftPlayableChampionCost 7 'DA_Unverified' $costs)) { throw 'Extended champion cost must match the exact shop identity' }
$lookup._metadata.release = 'rls-20.1.0.Shipping.pbe'
try { Get-TftVerifiedExtendedShopCosts $lookup TFTSet20 '20.1' | Out-Null; throw 'Unverified extended catalog accepted' }
catch { if ($_.Exception.Message -cnotlike 'PBE_LOOKUP_REJECTED*') { throw } }

Write-Output 'Current-set champion membership regression passed.'
