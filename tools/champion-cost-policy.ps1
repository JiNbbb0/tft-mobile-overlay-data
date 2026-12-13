. (Join-Path $PSScriptRoot 'patch-detection-policy.ps1')

function Get-TftVerifiedExtendedShopCosts([object]$Lookup, [string]$SetId, [string]$Patch) {
    Assert-TftLookupMatchesRelease -Lookup $Lookup -SetId $SetId -Patch $Patch
    $result = [Collections.Generic.Dictionary[string,int]]::new([StringComparer]::Ordinal)
    foreach ($unit in @($Lookup.units)) {
        if (-not $unit.PSObject.Properties['shopUnit'] -or $unit.shopUnit -isnot [bool] -or -not $unit.shopUnit -or
            -not $unit.PSObject.Properties['cost'] -or -not $unit.PSObject.Properties['apiName']) { continue }
        $cost = 0
        if (-not [int]::TryParse([string]$unit.cost, [ref]$cost) -or $cost -le 5) { continue }
        $ids = @($unit.apiName) + @(if ($unit.PSObject.Properties['assetNames']) { $unit.assetNames })
        foreach ($id in @($ids | Where-Object { [string]$_ -cmatch '^[A-Za-z0-9_.-]{1,120}$' })) {
            if ($result.ContainsKey([string]$id) -and $result[[string]$id] -ne $cost) { throw 'CONFLICTING_SHOP_COST_EVIDENCE' }
            $result[[string]$id] = $cost
        }
    }
    return ,$result
}

function Test-TftPlayableChampionCost($Value, [string]$Id, [System.Collections.IDictionary]$ExtendedCosts = @{}) {
    $cost = 0
    if ($null -eq $Value -or -not [int]::TryParse([string]$Value, [ref]$cost) -or $cost -lt 1) { return $false }
    # Existing playable membership rules cover ordinary costs. Above five,
    # require the exact live shop identity AND matching native cost.
    return ($cost -le 5 -or ($Id -and $ExtendedCosts.Keys -ccontains $Id -and [int]$ExtendedCosts[$Id] -eq $cost))
}
