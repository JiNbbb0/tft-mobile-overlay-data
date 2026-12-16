$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
. (Join-Path $PSScriptRoot 'metatft-tooltip-reference.ps1')
$catalog = [pscustomobject]@{
    set=[pscustomobject]@{ id='TFTSet20'; tftPatch='20.2' }; sources=[pscustomobject]@{}
    champions=@([pscustomobject]@{id='Unit'; ability=[pscustomobject]@{descriptionJa=''}})
    items=@([pscustomobject]@{id='Item'; descriptionJa='既存の説明'})
}
$lookup = [pscustomobject]@{
    _metadata=[pscustomobject]@{set='TFTSet20'; release='rls-20.2.0.Shipping.pbe'; patch='pbe'}
    units=@([pscustomobject]@{apiName='Unit'; ability=[pscustomobject]@{desc='回復する。'}})
    items=@([pscustomobject]@{apiName='Item'; desc='上書き禁止'})
}
$counts = Add-MetaTftTooltipReferences $catalog $lookup
if ($counts.champions -ne 1 -or $catalog.champions[0].ability.descriptionJa -notlike '*PBE*回復する。' -or
    $catalog.items[0].descriptionJa -cne '既存の説明') { throw 'Reference disclosure or preservation failed.' }
$lookup._metadata.release = 'rls-20.20.0.Shipping.pbe'
try { Add-MetaTftTooltipReferences $catalog $lookup; throw 'Wrong patch accepted' }
catch { if ($_.Exception.Message -notlike 'MetaTFT tooltip lookup does not match*') { throw } }
Write-Output 'Tooltip references PASS'
