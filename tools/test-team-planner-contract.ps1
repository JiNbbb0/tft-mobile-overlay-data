$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'team-planner-contract.ps1')
function Check($Condition, [string]$Message) { if (-not $Condition) { throw $Message } }
function Reject([scriptblock]$Action) {
    $rejected = $false
    try { & $Action | Out-Null } catch { $rejected = $true }
    Check $rejected 'Invalid planner source was accepted'
}
$doc = [pscustomobject]@{ TFTSet18 = @(
    [pscustomobject]@{character_id='ExactA';team_planner_code=1043},
    [pscustomobject]@{character_id='ExactB';team_planner_code=1065},
    [pscustomobject]@{character_id='ExactA_variant';team_planner_code=999}
) }
$index = New-TftTeamPlannerIndex -Document $doc -SetId TFTSet18 -ChampionIds @('ExactA','ExactB')
$code = Get-TftTeamPlannerCode -SetId TFTSet18 -UnitIds @('ExactA','ExactB','ExactA') -Index $index
Check ($code -ceq ('02413429413' + ('000' * 7) + 'TFTSet18')) 'Riot v2 golden code differs'
Check ($index.Count -eq 2) 'Non-catalog helper entered planner mapping'
Check ((Get-TftTeamPlannerCode -SetId TFTSet18 -UnitIds @('ExactA_variant') -Index $index) -ceq '') 'Guessed ID alias accepted'
Check ((Get-TftTeamPlannerCode -SetId TFTSet18 -UnitIds (@('ExactA') * 11) -Index $index) -ceq '') 'Over-sized board exported'
Reject { New-TftTeamPlannerIndex -Document $doc -SetId TFTSet19 -ChampionIds @('ExactA') }
$ambiguous = [pscustomobject]@{TFTSet18=@($doc.TFTSet18[0], [pscustomobject]@{character_id='ExactA';team_planner_code=2})}
Reject { New-TftTeamPlannerIndex -Document $ambiguous -SetId TFTSet18 -ChampionIds @('ExactA') }
$bad = [pscustomobject]@{TFTSet18=@([pscustomobject]@{character_id='ExactA';team_planner_code=4096})}
Reject { New-TftTeamPlannerIndex -Document $bad -SetId TFTSet18 -ChampionIds @('ExactA') }
$snapshot = [pscustomobject]@{setId='TFTSet18';compositions=@([pscustomobject]@{teamPlannerCode=$code;finalBoard=@{units=@(1,2,3)}})}
Assert-TftTeamPlannerCodes $snapshot
$snapshot.setId = 'TFTSet19'
Reject { Assert-TftTeamPlannerCodes $snapshot }
Assert-TftTeamPlannerCodes ([pscustomobject]@{setId='TFTSet19';compositions=@()})
Assert-TftTeamPlannerCodes ([pscustomobject]@{setId='TFTSet19';compositions=$null})
$web = [pscustomobject]@{
    _metadata = [pscustomobject]@{ set='TFTSet19'; patch='pbe' }
    units = @(
        [pscustomobject]@{ apiName='ExactJax'; code='407'; codeValue=1031 },
        [pscustomobject]@{ apiName='ExactHelper'; code='408'; codeValue=1032 }
    )
}
$webIndex = New-MetaTftTeamPlannerIndex -Lookup $web -SetId TFTSet19 -ChampionIds @('ExactJax')
Check ($webIndex.Count -eq 1) 'MetaTFT planner used a non-catalog unit'
Check ((Get-TftTeamPlannerCode -SetId TFTSet19 -UnitIds @('ExactJax') -Index $webIndex) -ceq ('02407' + ('000' * 9) + 'TFTSet19')) 'MetaTFT web copy wire code differs'
Check ((Get-TftTeamPlannerCode -SetId TFTSet19 -UnitIds @('exactjax') -Index $webIndex) -ceq '') 'Case-insensitive ID accepted'
Reject { New-MetaTftTeamPlannerIndex -Lookup $web -SetId TFTSet18 -ChampionIds @('ExactJax') }
$web.units[0].codeValue = 999
Reject { New-MetaTftTeamPlannerIndex -Lookup $web -SetId TFTSet19 -ChampionIds @('ExactJax') }
$web.units[0].codeValue = 1031
$web.units += [pscustomobject]@{ apiName='ExactJax'; code='408' }
Reject { New-MetaTftTeamPlannerIndex -Lookup $web -SetId TFTSet19 -ChampionIds @('ExactJax') }
Write-Output 'Team planner contract PASS: CommunityDragon and MetaTFT golden codes, exact IDs, wrong set, conflicting slots, overflow.'
