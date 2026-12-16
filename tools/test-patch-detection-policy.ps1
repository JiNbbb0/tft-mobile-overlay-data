$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
. (Join-Path $PSScriptRoot 'patch-detection-policy.ps1')

function Assert-Equal($Expected, $Actual, [string]$Message) {
    if ($Expected -ne $Actual) { throw "$Message Expected=$Expected Actual=$Actual" }
}

$english = '<a href="/en-us/news/game-updates/teamfight-tactics-patch-17-9-notes/">Teamfight Tactics patch 17.9</a>'
$japanese = '<a href="/ja-jp/news/game-updates/teamfight-tactics-patch-17-10-notes/">パッチ 17.10</a>'
Assert-Equal '17.10' (Resolve-LatestTftPatch -Documents @($english, $japanese)) 'Newest official patch must win across localized documents.'
Assert-Equal '18.1' (Resolve-LatestTftPatch -Documents @('<h2>Teamfight Tactics patch 18.1</h2>')) 'Visible-title fallback must work.'

$failed = $false
try { Resolve-LatestTftPatch -Documents @('<html>format changed</html>') | Out-Null } catch { $failed = $true }
Assert-Equal $true $failed 'Unknown official formats must fail closed.'

function Assert-Rejected([scriptblock]$Operation, [string]$Code) {
    try { & $Operation; throw 'UNEXPECTED_ACCEPTANCE' }
    catch { if ($_.Exception.Message -notlike "$Code*") { throw } }
}
Assert-TftSetPatchAlignment -SetId TFTSet19 -Patch '19.1'
Assert-TftSetPatchAlignment -SetId TFTSet19 -Patch '19.1b'
Assert-TftSetPatchAlignment -SetId TFTSet20 -Patch '20.1'
Assert-Rejected { Assert-TftSetPatchAlignment -SetId TFTSet18 -Patch '19.1' } 'SET_PATCH_MISMATCH'
Assert-Rejected { Assert-TftSetPatchAlignment -SetId TFTSet19 -Patch '20.1' } 'SET_PATCH_MISMATCH'
Assert-Equal $true (Test-TftRiotDataDragonPin TFTSet19 '19.1' '16.24.1') 'Verified updated official CDN pin.'
Assert-Equal $true (Test-TftRiotDataDragonPin TFTSet19 '19.1' '16.23.1') 'Old manifest must remain valid.'
Assert-Equal $false (Test-TftRiotDataDragonPin TFTSet19 '19.2' '16.24.1') 'Must not reuse the official export for a different patch.'
Assert-Equal $true (Test-TftRiotDataDragonPin TFTSet20 '20.1' '20.1.2') 'Future documented patch version is supported.'
$realm = [pscustomobject]@{ l='ja_JP'; v='16.24.1'; dd='16.24.1'; cdn='https://ddragon.leagueoflegends.com/cdn' }
Assert-Equal '16.24.1' (Get-TftOfficialJpRealmPin $realm) 'Consistent current JP realm pin.'
Assert-Equal '16.24.1' (Get-TftVerifiedRosterPin $realm @('16.24.1','16.23.1')) 'Listed JP roster.'
Assert-Rejected { Get-TftVerifiedRosterPin $realm @('16.23.1') } 'RIOT_CATALOG_FIRST_REALM_UNLISTED'
$realm.dd = '16.23.1'
Assert-Rejected { Get-TftOfficialJpRealmPin $realm } 'RIOT_CATALOG_FIRST_REALM_UNVERIFIED'
$realm.dd = $realm.v
$realm.l = 'en_US'
Assert-Rejected { Get-TftOfficialJpRealmPin $realm } 'RIOT_CATALOG_FIRST_REALM_UNVERIFIED'
Assert-Rejected { Get-TftOfficialJpRealmPin ([pscustomobject]@{}) } 'RIOT_CATALOG_FIRST_REALM_UNVERIFIED'
Assert-Equal 'TFTSet19' (Get-TftRiotCatalogOnlySet '19.1' '') 'No statistics cluster must not block attempting the official catalog.'
Assert-Equal 'TFTSet20' (Get-TftRiotCatalogOnlySet '20.1' 'TFTSet19') 'A stale cluster must not select the old set.'
Assert-Equal '' (Get-TftRiotCatalogOnlySet '19.1' 'TFTSet19') 'A current cluster must keep the normal rank lane.'
Assert-Equal '' (Get-TftRiotCatalogOnlySet '19.1' 'TFTSet20') 'An upstream set that appears ahead must not cause a downgrade.'
Assert-Equal '' (Get-TftRiotCatalogOnlySet '18.7' '') 'Do not reinterpret legacy versions in the new official lane.'
Assert-Equal $true ((Compare-TftReleaseChronology TFTSet19 '19.2' TFTSet19 '19.10') -lt 0) 'New patches must use numeric ordering.'
Assert-Equal $true ((Compare-TftReleaseChronology TFTSet19 '19.1c' TFTSet19 '19.2') -lt 0) 'A hotfix must precede the next regular patch.'
Assert-Equal $true ((Compare-TftReleaseChronology TFTSet19 '19.1b' TFTSet19 '19.1c') -lt 0) 'Hotfix labels preserve order.'
Assert-Equal 0 (Compare-TftReleaseChronology TFTSet19 '19.1.0' TFTSet19 '19.1') 'Equivalent identities do not permit a downgrade.'
Assert-Equal $true ((Compare-TftReleaseChronology TFTSet18 '18.7' TFTSet19 '19.1') -lt 0) 'A verified older set can remain stable.'
Assert-Rejected { Compare-TftReleaseChronology TFTSet18 '19.1' TFTSet19 '19.2' } 'SET_PATCH_MISMATCH'
Assert-TftLookupIsNotPreview -Lookup ([pscustomobject]@{ _metadata = [pscustomobject]@{ patch='19.1'; release='rls-19.1.0.Shipping.live' } })
Assert-Rejected { Assert-TftLookupIsNotPreview -Lookup ([pscustomobject]@{ _metadata = [pscustomobject]@{ patch='pbe' } }) } 'PBE_LOOKUP_REJECTED'
Assert-Rejected { Assert-TftLookupIsNotPreview -Lookup ([pscustomobject]@{ _metadata = [pscustomobject]@{ patch='19.1'; release='rls-19.1.0.Shipping.pbe' } }) } 'PBE_LOOKUP_REJECTED'

function New-Lookup([string]$Set, [string]$Patch, [string]$Release) {
    [pscustomobject]@{ _metadata = [pscustomobject]@{ set=$Set; patch=$Patch; release=$Release } }
}
Assert-TftLookupMatchesRelease -Lookup (New-Lookup TFTSet19 'live' 'rls-19.1.0.123.Set19.Shipping.live') -SetId TFTSet19 -Patch '19.1'
Assert-TftLookupMatchesRelease -Lookup (New-Lookup TFTSet20 'live' 'rls-20.1.2.123.Set20.Shipping.live') -SetId TFTSet20 -Patch '20.1'
Assert-TftLookupMatchesRelease -Lookup (New-Lookup TFTSet18 'live' '') -SetId TFTSet18 -Patch '18.7'
Assert-Rejected { Assert-TftLookupMatchesRelease -Lookup (New-Lookup TFTSet19 'live' 'rls-19.1.0.Shipping.live') -SetId TFTSet19 -Patch '19.2' } 'LOOKUP_PATCH_MISMATCH'
Assert-Rejected { Assert-TftLookupMatchesRelease -Lookup (New-Lookup TFTSet19 'live' 'rls-19.2.0.Shipping.live') -SetId TFTSet19 -Patch '19.1' } 'LOOKUP_PATCH_MISMATCH'
Assert-Rejected { Assert-TftLookupMatchesRelease -Lookup (New-Lookup TFTSet19 '19.1' 'rls-19.1.0.Shipping') -SetId TFTSet19 -Patch '19.1' } 'LOOKUP_LIVE_RELEASE_UNVERIFIED'
Assert-Rejected { Assert-TftLookupMatchesRelease -Lookup (New-Lookup TFTSet19 'live' 'rls-19.1.0.Shipping.pbe') -SetId TFTSet19 -Patch '19.1' } 'PBE_LOOKUP_REJECTED'
Assert-Rejected { Assert-TftLookupMatchesRelease -Lookup (New-Lookup TFTSet18 'live' 'rls-19.1.0.Shipping.live') -SetId TFTSet19 -Patch '19.1' } 'LOOKUP_SET_MISMATCH'
Assert-Rejected { Assert-TftLookupMatchesRelease -Lookup (New-Lookup TFTSet19 '19.1a' 'rls-19.1.0.Shipping.live') -SetId TFTSet19 -Patch '19.1b' } 'LOOKUP_PATCH_MISMATCH'

Write-Output 'Patch detection policy tests passed.'
