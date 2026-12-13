param([string]$CandidateDirectory)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
. (Join-Path $PSScriptRoot 'patch-detection-policy.ps1')
. (Join-Path $PSScriptRoot 'reference-table-contract.ps1')
. (Join-Path $PSScriptRoot 'riot-round-reference.ps1')

function Get-TextSha256([string]$Text) {
    [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($Text))).ToLowerInvariant()
}
function Assert-Rejected([scriptblock]$Load, [string]$Code) {
    try { & $Load | Out-Null; throw 'UNEXPECTED_ROUND_ACCEPTANCE' }
    catch { if ($_.Exception.Message -cne $Code) { throw } }
}
if ($CandidateDirectory) {
    $candidate = (Get-Item -LiteralPath $CandidateDirectory).FullName
    $report = Get-Content -LiteralPath (Join-Path $candidate 'candidate-report.json') -Raw | ConvertFrom-Json -AsHashtable
    $prefix = 'https://ddragon.leagueoflegends.com/cdn/' + $report.dataDragonVersion
    $entry = $report.sources["$prefix/data/ja_JP/tft-stage-round-data.json"]
    $raw = [IO.File]::ReadAllText((Join-Path $candidate "round-source-$($entry.sha256OfUtf8Text).json"))
} else {
    # CI fixture: use a future set and a different schedule, no live requests.
    $report = @{setId='TFTSet20'; patch='20.1'; dataDragonVersion='20.1.1'; verifiedMode='Standard20'}
    $raw = @'
{"version":"20.1.1","data":{"UnavailableMode":{},"Standard20":{"stages":{"1":{"rounds":{"1":{"name":"DA_Round_Encounter"}}},"2":{"rounds":{"1":{"name":"DA_Round_Combat"},"2":{"name":"DA_Round_Augment"},"3":{"name":"DA_Round_Carousel"}}}},"icons":{"DA_Round_Encounter":{},"DA_Round_Combat":{},"DA_Round_Augment":{},"DA_Round_Carousel":{}}}}}
'@
    $entry = @{sha256OfUtf8Text=(Get-TextSha256 $raw); sourceUpdatedAt='2026-12-08T21:19:00Z'}
}
$params = @{SourceSha256=$entry.sha256OfUtf8Text; SourceUpdatedAt=$entry.sourceUpdatedAt; SetId=$report.setId;
    Patch=$report.patch; Version=$report.dataDragonVersion}
$actual = ConvertTo-TftRiotRoundReference -SourceText $raw @params
if ($report.setId -ceq 'TFTSet19' -and $report.patch -ceq '19.1') {
    if ($actual.rows.Count -ne 8 -or ($actual.rows[1..3] | ForEach-Object { $_.cells[1] }) -join ',' -cne '2-1,3-2,4-2' -or
        $actual.rows[7].cells[2] -cne '8-4' -or $actual.rows[7].cells[3] -cne '8-7 ボス戦' -or
        $actual.rows[0].cells[3] -cnotlike "1-1 遭遇`n*") { throw 'Current official schedule differs from the independently read rounds' }
} elseif (-not $CandidateDirectory -and ($actual.rows[1].cells[1] -cne '2-2' -or $actual.rows[1].cells[2] -cne '2-3')) {
    throw 'Future set schedule must follow the source instead of the Set 19 timings'
}
Assert-Rejected { ConvertTo-TftRiotRoundReference -SourceText ($raw + ' ') @params } 'RIOT_ROUNDS_UNVERIFIED_RESPONSE'

$newMode = $raw | ConvertFrom-Json -AsHashtable
$newMode.data = [ordered]@{ UnrelatedMode=$newMode.data[$report.verifiedMode] }
$changed = $newMode | ConvertTo-Json -Depth 15 -Compress
$bad = $params.Clone(); $bad.SourceSha256 = Get-TextSha256 $changed
Assert-Rejected { ConvertTo-TftRiotRoundReference -SourceText $changed @bad } 'RIOT_ROUNDS_MODE_MISMATCH'

$newMode = $raw | ConvertFrom-Json -AsHashtable
$mode = $newMode.data[$report.verifiedMode]
$mode.stages['1'].rounds['1'].name = 'DA_Round_UnsupportedExample'
$mode.icons['DA_Round_UnsupportedExample'] = $mode.icons['DA_Round_Encounter']
$changed = $newMode | ConvertTo-Json -Depth 15 -Compress
$bad.SourceSha256 = Get-TextSha256 $changed
Assert-Rejected { ConvertTo-TftRiotRoundReference -SourceText $changed @bad } 'RIOT_ROUNDS_UNKNOWN_TYPE'
Write-Output 'Riot round schedule PASS: correct chronology, source-driven timing, and rejected hash/mode/round mismatches.'
