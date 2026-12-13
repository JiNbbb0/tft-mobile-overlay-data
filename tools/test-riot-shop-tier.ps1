param([Parameter(Mandatory)][string]$CandidateDirectory)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
. (Join-Path $PSScriptRoot 'riot-shop-tier.ps1')

$dir = (Get-Item -LiteralPath $CandidateDirectory).FullName
$catalogPath = Join-Path $dir 'tft/tft_catalog.json'
$report = Get-Content -LiteralPath (Join-Path $dir 'candidate-report.json') -Raw | ConvertFrom-Json -AsHashtable
function Invoke-WebRequest { throw 'Fixture can only use the already observed Riot response.' }

$catalog = Get-Content -LiteralPath $catalogPath -Raw | ConvertFrom-Json -AsHashtable
Add-TftVerifiedRiotShopTiers $catalog $report $dir
if (@($catalog.champions | Where-Object { -not $_.Contains('shopTier') }).Count) { throw 'Exact Riot-tier coverage is incomplete.' }
if ($catalog.set.id -ceq 'TFTSet19' -and $catalog.set.tftPatch -ceq '19.1' -and
    @($catalog.champions | Where-Object { $_.cost -eq 7 -and $_.shopTier -eq 5 }).Count -ne 4) {
    throw 'Set 19 must preserve the independently verified price-7 / tier-5 distinction.'
}

$mismatched = Get-Content -LiteralPath $catalogPath -Raw | ConvertFrom-Json -AsHashtable
$mismatched.champions[-1].cost = [int]$mismatched.champions[-1].cost + 1
Add-TftVerifiedRiotShopTiers $mismatched $report $dir
if (@($mismatched.champions | Where-Object { $_.Contains('shopTier') }).Count) { throw 'Invalid cost evidence applied a partial roster.' }

$mismatched.set.id = 'TFTSetNotTheProof'
try { Add-TftVerifiedRiotShopTiers $mismatched $report $dir; throw 'UNEXPECTED_WRONG_SET_ACCEPTANCE' }
catch { if ($_.Exception.Message -cne 'RIOT_SHOP_TIER_CANDIDATE_MISMATCH') { throw } }

'Riot shop tier PASS: exact localized roster; all-or-nothing; wrong price and wrong set rejected.'
