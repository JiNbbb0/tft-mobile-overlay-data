param([string]$ExistingRankSnapshot)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
. (Join-Path $PSScriptRoot 'riot-catalog-rank-proof.ps1')
function Assert-Rejected([scriptblock]$Operation, [string]$Code) {
    try { & $Operation | Out-Null; throw 'UNEXPECTED_ACCEPTANCE' }
    catch { if ($_.Exception.Message -cne $Code) { throw } }
}
$response = '{"resolved_patch":{"patch":"19.1","b_patch_version":"c"}}' | ConvertFrom-Json
$observed = Get-TftNativeMetaRankPatch $response
if ($observed -cne '19.1c') { throw 'Native hotfix label was lost.' }
Assert-TftNativeMetaRankPatch $observed '19.1'
Assert-TftNativeMetaRankPatch $observed '19.1c'
Assert-Rejected { Assert-TftNativeMetaRankPatch $observed '19.2' } 'RIOT_RANK_PATCH_MISMATCH'
Assert-Rejected { Assert-TftNativeMetaRankPatch $observed '19.1b' } 'RIOT_RANK_PATCH_MISMATCH'
Assert-Rejected { Get-TftNativeMetaRankPatch ([pscustomobject]@{}) } 'RIOT_RANK_PATCH_UNVERIFIED'
Assert-Rejected { Get-TftNativeMetaRankPatch ('{"resolved_patch":{"patch":"current","b_patch_version":"c"}}' | ConvertFrom-Json) } 'RIOT_RANK_PATCH_UNVERIFIED'
if ($ExistingRankSnapshot) {
    # A prior, fully validated acquisition exercises the actual 7-rank shape.
    # Patch variants below are in-memory gate fixtures, never publish inputs.
    $snapshot = Get-Content -LiteralPath $ExistingRankSnapshot -Raw | ConvertFrom-Json
    $proof = Get-Content -LiteralPath "$ExistingRankSnapshot.rank-evidence.json" -Raw | ConvertFrom-Json
    if ($snapshot.compositionRanks.patch -cne '19.1') { throw 'Select the audited Set 19 launch snapshot.' }
    Assert-TftRiotRankProofs -Snapshot $snapshot -Patch '19.1' -Proofs $proof.ranks
    Assert-Rejected { Assert-TftRiotRankProofs -Snapshot $snapshot -Patch '19.1' -Proofs $proof.ranks -RequireNativePatch } 'RIOT_RANK_PATCH_UNVERIFIED'
    $snapshot.compositionRanks | Add-Member -NotePropertyName statisticsPatch -NotePropertyValue '19.1c' -Force
    Assert-Rejected { Assert-TftRiotRankProofs -Snapshot $snapshot -Patch '19.1' -Proofs $proof.ranks } 'RIOT_RANK_PATCH_UNVERIFIED'
    foreach ($row in $proof.ranks) { $row | Add-Member -NotePropertyName resolvedPatch -NotePropertyValue '19.1c' -Force }
    Assert-TftRiotRankProofs -Snapshot $snapshot -Patch '19.1' -Proofs $proof.ranks -RequireNativePatch
    $proof.ranks[-1].resolvedPatch = '19.1b'
    Assert-Rejected { Assert-TftRiotRankProofs -Snapshot $snapshot -Patch '19.1' -Proofs $proof.ranks -RequireNativePatch } 'RIOT_RANK_MIXED_HOTFIX'
    $proof.ranks[-1].resolvedPatch = '19.1c'
    $snapshot.compositionRanks.statisticsPatch = '19.1b'
    Assert-Rejected { Assert-TftRiotRankProofs -Snapshot $snapshot -Patch '19.1' -Proofs $proof.ranks -RequireNativePatch } 'RIOT_RANK_PATCH_ENVELOPE_MISMATCH'
}
Write-Output 'Native MetaTFT patch proof PASS: same family, explicit hotfix, missing evidence and mismatched patch guards.'
