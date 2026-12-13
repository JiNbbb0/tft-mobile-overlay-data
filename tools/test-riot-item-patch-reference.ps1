$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
. (Join-Path $PSScriptRoot 'reference-table-contract.ps1')
. (Join-Path $PSScriptRoot 'riot-item-patch-reference.ps1')
$root = Split-Path -Parent $PSScriptRoot
$items = @(
    [pscustomobject]@{ id='DA_Deathblade'; nameJa='デスブレード'; image='tft/images/fixture.png' },
    [pscustomobject]@{ id='DA_BlueBuff'; nameJa='別名'; image='tft/images/fixture.png' },
    [pscustomobject]@{ id='DA_IonicSpark'; nameJa='アイオニック スパーク'; image='' },
    [pscustomobject]@{ id='different-id'; nameJa='ショウジンの矛'; image='tft/images/fixture.png' }
)
$table = Get-RiotItemPatchReference -RepositoryRoot $root -SetId TFTSet19 -Patch '19.1' -Items $items
if ($table.rows.Count -ne 1 -or $table.rows[0].id -cne 'DA_Deathblade' -or $table.rows[0].cells[1] -notmatch '60%') {
    throw 'Patch table must use an exact current catalog ID, Japanese name, and image.'
}
foreach ($target in @(@('TFTSet18','19.1'),@('TFTSet19','19.1b'),@('TFTSet20','20.1'))) {
    if (Get-RiotItemPatchReference -RepositoryRoot $root -SetId $target[0] -Patch $target[1] -Items $items) {
        throw 'Patch table leaked into another set or patch.'
    }
}
Write-Output 'Riot item patch reference PASS: exact identity, image, and patch scoping'
