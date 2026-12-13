param([string]$CandidateDirectory)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
. (Join-Path $PSScriptRoot 'reference-table-contract.ps1')
. (Join-Path $PSScriptRoot 'patch-detection-policy.ps1')
. (Join-Path $PSScriptRoot 'riot-round-reference.ps1')
. (Join-Path $PSScriptRoot 'riot-prismatic-quest-reference.ps1')
$root = Split-Path -Parent $PSScriptRoot
if (-not $CandidateDirectory) {
    # Simulate a later native TFT patch: no 19.1 alias and no live requests.
    $fixtureVersion = '19.2.1'
    $fixtureBase = "https://ddragon.leagueoflegends.com/cdn/$fixtureVersion/data/ja_JP"
    $map = Get-Content -LiteralPath "$root/config/reference-tables/TFTSet19-riot-prismatic-quests.json" -Raw | ConvertFrom-Json
    $baseCatalog = [pscustomobject]@{
        set=[pscustomobject]@{id='TFTSet19'; number=19; tftPatch='19.2'; dataDragonVersion='16.99.9'}
        traits=@(foreach ($t in $map.traits) { [pscustomobject]@{id=$t.id;nameJa=$t.name;image="tft/images/$($t.id).png"} })
        augments=@(foreach ($t in $map.traits) { foreach ($id in $t.augmentIds) {
            [pscustomobject]@{id=$id;nameJa="$($t.name) $id";image="tft/images/$id.png"}
        } })
    }
    $sourceAugments = [ordered]@{}
    foreach ($t in $map.traits) { foreach ($id in $t.augmentIds) {
        $name = ($baseCatalog.augments | Where-Object id -CEQ $id).nameJa
        $threshold = if ($id.EndsWith('Plus')) { 42 } else { 24 }
        $sourceAugments[$id] = [ordered]@{ id=$id; name=$name; description="プリズムクエスト`n`n<rules>$($t.name) に対するテスト用条件 ${threshold}</>" }
    } }
    $fixtureAugments = @{version=$fixtureVersion; data=$sourceAugments} | ConvertTo-Json -Depth 8 -Compress
    $fixtureRounds = @{
        version=$fixtureVersion
        data=@{ Standard19=@{
            stages=@{'1'=@{rounds=@{'1'=@{name='DA_Round_Encounter'}}};'2'=@{rounds=@{'1'=@{name='DA_Round_Combat'}}}}
            icons=@{DA_Round_Encounter=@{};DA_Round_Combat=@{}}
        }}
    } | ConvertTo-Json -Depth 10 -Compress
    $calls = [Collections.Generic.List[string]]::new()
    $observations = [Collections.Generic.List[string]]::new()
    $serveBadMode = $false
    $serveUnknownRound = $false
    $serveWrongVersion = $false
    function Invoke-WebRequest {
        param([string]$Uri, [int]$MaximumRedirection, [int]$TimeoutSec)
        $calls.Add($Uri)
        $body = switch -CaseSensitive ($Uri) {
            "$fixtureBase/tft-stage-round-data.json" {
                if ($serveBadMode) { $fixtureRounds.Replace('Standard19','Standard18') }
                elseif ($serveUnknownRound) { $fixtureRounds.Replace('DA_Round_Combat','DA_Round_FutureUnknown') }
                else { $fixtureRounds }
            }
            "$fixtureBase/tft-augments.json" {
                if ($serveWrongVersion) { $fixtureAugments.Replace($fixtureVersion,'19.1.1') } else { $fixtureAugments }
            }
            default { throw "Unexpected fixture request: $Uri" }
        }
        [pscustomobject]@{Content=$body; Headers=@{'Last-Modified'='Tue, 15 Dec 2026 21:19:00 GMT'}}
    }
    function Get-TestProductionTables {
        $pin = 'stale-pin-should-not-be-reused'
        $observe = { param($url,$content) $observations.Add($url) }
        Get-TftCurrentRiotRoundReference -SetId $baseCatalog.set.id -Patch $baseCatalog.set.tftPatch -Versions @($fixtureVersion) `
            -Observe $observe -VerifiedStandardVersion ([ref]$pin)
        Get-TftCurrentRiotPrismaticQuestReference -RepositoryRoot $root -Catalog $baseCatalog -VerifiedStandardVersion $pin -Observe $observe
    }
    $tables = @(Get-TestProductionTables)
    $quests = @($tables | Where-Object id -CEQ 'riot-prismatic-quests')
    if ($tables.Count -ne 2 -or $quests.Count -ne 1 -or $quests[0].patch -cne '19.2' -or $quests[0].rows.Count -ne 9 -or
        @($quests[0].rows | Where-Object { $_.id.EndsWith('Plus') -and $_.cells[1] -notlike '*42' }).Count -or
        $calls.Count -ne 2 -or $observations.Count -ne 2) { throw 'Normal refresh did not consume the new-version quest rules.' }
    $calls.Clear()
    $serveBadMode = $true
    if (@(Get-TestProductionTables 3>$null).Count -ne 0 -or $calls.Count -ne 1) { throw 'Wrong-set content read the augment source.' }
    $serveBadMode = $false
    $serveUnknownRound = $true
    $stillReady = @(Get-TestProductionTables 3>$null)
    if ($stillReady.Count -ne 1 -or $stillReady[0].id -cne 'riot-prismatic-quests') { throw 'A round-layout change incorrectly disabled quest data.' }
    $serveUnknownRound = $false
    $serveWrongVersion = $true
    $roundOnly = @(Get-TestProductionTables 3>$null)
    if ($roundOnly.Count -ne 1 -or $roundOnly[0].id -cne 'riot-round-schedule') { throw 'Wrong-patch quest data was accepted or blocked the round table.' }
    Write-Output 'Riot prismatic quest production PASS: fixture patch update, shared source proof, mismatched version and mode guards.'
    return
}
$dir = (Get-Item -LiteralPath $CandidateDirectory).FullName
$report = Get-Content -Raw -LiteralPath (Join-Path $dir 'candidate-report.json') | ConvertFrom-Json -AsHashtable
$catalog = Get-Content -Raw -LiteralPath (Join-Path $dir 'tft/tft_catalog.json') | ConvertFrom-Json
$table = Get-TftVerifiedRiotPrismaticQuestReference -RepositoryRoot $root -Catalog $catalog -Report $report -CandidateDirectory $dir
$byId = @{}
foreach ($row in $table.rows) { $byId[$row.id] = $row }
if ($table.rows.Count -ne 9 -or $table.layout -cne 'REWARD' -or $table.id -cne 'riot-prismatic-quests' -or
    $byId['DA_19_PentakillPrismaticTour'].cells[1] -cnotmatch 'レベル7に' -or
    $byId['DA_19_PentakillPrismaticTourPlus'].cells[1] -cnotmatch 'レベル10に' -or
    $byId['DA_19_KDAPrismaticTour'].cells[1] -cnotmatch '21に' -or
    $byId.ContainsKey('DA_19_TrueDamagePrismaticTourPlus') -or
    @($table.rows | Where-Object { $_.iconKeys.Count -ne 2 -or $_.iconKeys[1] -cne $_.id }).Count) {
    throw 'The official quest variants or icons do not match the audited data.'
}
$mutated = $catalog | ConvertTo-Json -Depth 30 | ConvertFrom-Json
$mutated.set.tftPatch = '19.2'
if (Get-TftVerifiedRiotPrismaticQuestReference -RepositoryRoot $root -Catalog $mutated -Report $report -CandidateDirectory $dir 3>$null) {
    throw 'Different-patch data was accepted.'
}
$mutated.set.tftPatch = $catalog.set.tftPatch
$mutated.augments = @($mutated.augments | Where-Object id -CNE 'DA_19_PentakillPrismaticTourPlus')
if (Get-TftVerifiedRiotPrismaticQuestReference -RepositoryRoot $root -Catalog $mutated -Report $report -CandidateDirectory $dir 3>$null) {
    throw 'A missing variant produced a deceptively complete table.'
}
function Invoke-WebRequest {
    param([string]$Uri, [int]$MaximumRedirection, [int]$TimeoutSec)
    [pscustomobject]@{ Content = '{"version":"16.24.1","data":{}}' }
}
# Use a directory without the proof cache so a tampered response is tested.
if (Get-TftVerifiedRiotPrismaticQuestReference -RepositoryRoot $root -Catalog $catalog -Report $report -CandidateDirectory $PSScriptRoot 3>$null) {
    throw 'A mismatching source SHA-256 was accepted.'
}
Write-Output 'Riot prismatic quests PASS: all nine exact variants, icons, separate requirements, patch and hash guards.'
