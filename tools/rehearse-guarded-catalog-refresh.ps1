param(
    [Parameter(Mandatory)][string]$SetId,
    [Parameter(Mandatory)][string]$Revision,
    [Parameter(Mandatory)][string]$VerifiedBaselineSite,
    [string]$ReuseCandidateDirectory,
    [switch]$RiotOnlyCatalog,
    [switch]$ReadWorkspaceSite
)

# This entry point produces a candidate site in build/, never writes a public
# index, and never uses the TFTips-only data or the previous set's statistics.
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$root = Split-Path -Parent $PSScriptRoot
. (Join-Path $PSScriptRoot 'published-data-contract.ps1')
. (Join-Path $PSScriptRoot 'patch-detection-policy.ps1')

$baseline = (Get-Item -LiteralPath $VerifiedBaselineSite).FullName
$buildPrefix = (Join-Path $root 'build') + [IO.Path]::DirectorySeparatorChar
if (-not $baseline.StartsWith($buildPrefix, [StringComparison]::OrdinalIgnoreCase) -and
    -not ($ReadWorkspaceSite -and $baseline -ieq (Join-Path $root 'site'))) { throw 'Use a verified isolated baseline or the read-only workspace site.' }
if ($SetId -cnotmatch '^TFTSet[0-9]+$' -or $Revision -cnotmatch '^(0|[1-9][0-9]*)$' -or
    ([bool]$RiotOnlyCatalog -ne ($Revision -ceq '0'))) { throw 'Invalid detected set/revision.' }
$setNumber = [int]$SetId.Substring(6)
$stable = Get-TftPublishedDataInputs $baseline -Pointer Stable
Assert-TftSetPatchAlignment -SetId $stable.version.setId -Patch $stable.version.patch
if ($setNumber -lt 19 -or [int]$stable.version.setNumber -gt $setNumber -or
    $stable.version.id -cne $stable.index.latestVersionId -or $stable.version.releaseState -cne 'STABLE' -or
    $stable.version.validationStatus -cne 'PASS' -or $stable.version.sourceAlignment -cne 'VERIFIED') {
    throw 'A verified stable baseline is required.'
}

$indexUrl = 'https://teamfighttactics.leagueoflegends.com/ja-jp/news/tags/patch-notes/'
$patch = Resolve-LatestTftPatch -Documents @((Invoke-WebRequest -Uri $indexUrl -TimeoutSec 20).Content)
Assert-TftSetPatchAlignment -SetId $SetId -Patch $patch
$available = Get-TftPublishedDataInputs $baseline
if ((Compare-TftReleaseChronology $stable.version.setId $stable.version.patch $SetId $patch) -ge 0 -or
    (Compare-TftReleaseChronology $available.version.setId $available.version.patch $SetId $patch) -gt 0) {
    Write-Output 'CATALOG_FIRST_REHEARSAL_RESULT=KEEP_STABLE'
    Write-Output "CATALOG_FIRST_REHEARSAL_SITE=$baseline"
    return
}
$versions = (Invoke-WebRequest -Uri 'https://ddragon.leagueoflegends.com/api/versions.json' -TimeoutSec 20).Content | ConvertFrom-Json
$pins = @(Get-TftRiotCatalogPins -SetId $SetId -Patch $patch -Versions $versions)
$independentRoster = -not $pins.Count
if ($independentRoster) {
    if ($RiotOnlyCatalog) {
        Write-Output 'CATALOG_FIRST_REHEARSAL_RESULT=KEEP_VERIFIED'
        Write-Output "CATALOG_FIRST_REHEARSAL_SITE=$baseline"
        return
    }
    $realm = (Invoke-WebRequest -Uri 'https://ddragon.leagueoflegends.com/realms/jp.json' -TimeoutSec 20 -MaximumRedirection 0).Content | ConvertFrom-Json
    $pins = @(Get-TftVerifiedRosterPin $realm $versions)
}
if ($RiotOnlyCatalog) {
    if ($available.version.setId -ceq $SetId -and $available.version.patch -ceq $patch -and
        [string]$available.version.revision -cne '0') {
        Write-Output 'CATALOG_FIRST_REHEARSAL_RESULT=KEEP_VERIFIED'
        Write-Output "CATALOG_FIRST_REHEARSAL_SITE=$baseline"
        return
    }
    $realm = (Invoke-WebRequest -Uri 'https://ddragon.leagueoflegends.com/realms/jp.json' -TimeoutSec 20 -MaximumRedirection 0).Content | ConvertFrom-Json
    $realmPin = Get-TftOfficialJpRealmPin $realm
    if ($realmPin -cnotin $pins -or $realmPin -cnotin $versions) { throw 'RIOT_CATALOG_FIRST_REALM_UNVERIFIED' }
    $pins = @($realmPin)
}
if (-not $pins.Count) { throw 'No documented live Data Dragon pin matches the detected TFT patch.' }
$pin = $pins[0]

if ($ReuseCandidateDirectory) {
    $candidate = (Get-Item -LiteralPath $ReuseCandidateDirectory).FullName
    $candidatePrefix = (Join-Path $root 'build/riot-catalog-candidates') + [IO.Path]::DirectorySeparatorChar
    if (-not $candidate.StartsWith($candidatePrefix, [StringComparison]::OrdinalIgnoreCase)) { throw 'Candidate reuse is restricted to isolated Riot candidates.' }
    & (Join-Path $PSScriptRoot 'test-riot-catalog-candidate.ps1') -CandidateDirectory $candidate
    $report = Get-Content -LiteralPath (Join-Path $candidate 'candidate-report.json') -Raw | ConvertFrom-Json
    if ($report.setId -cne $SetId -or $report.patch -cne $patch -or $report.dataDragonVersion -cnotin $pins) {
        throw 'The reusable catalog is not a verified official export for the current set and patch.'
    }
    if ($report.dataDragonVersion -cne $pin) {
        Write-Warning "Using previously verified official catalog $($report.dataDragonVersion) for $SetId/$patch. The newest official pin $pin has not been staged."
    }
} else {
    # Names are informational only; the active pin and native Standard mode
    # must prove the set even when an upcoming set is unnamed here.
    $nameJa, $nameEn = if ($SetId -ceq 'TFTSet19') { 'プリズムツアー', 'Prismatic Tour' } else { "セット $setNumber", "Set $setNumber" }
    $built = @(& (Join-Path $PSScriptRoot 'build-riot-catalog-candidate.ps1') -SetId $SetId -Patch $patch `
        -DataDragonVersion $pin -SetNameJa $nameJa -SetNameEn $nameEn -DownloadImages -ReuseVerifiedSiteImagesFrom $baseline -IndependentRoster:$independentRoster)
    $built | Write-Output
    $candidate = [string]($built | Select-Object -Last 1)
    $candidatePrefix = (Join-Path $root 'build/riot-catalog-candidates') + [IO.Path]::DirectorySeparatorChar
    if (-not $candidate.StartsWith($candidatePrefix, [StringComparison]::OrdinalIgnoreCase) -or
        -not (Test-Path -LiteralPath (Join-Path $candidate 'candidate-report.json') -PathType Leaf)) {
        throw 'Could not identify the verified Riot candidate directory.'
    }
}

if ($RiotOnlyCatalog) {
    & (Join-Path $PSScriptRoot 'stage-riot-catalog-first-release.ps1') -CandidateDirectory $candidate -VerifiedBaselineSite $baseline `
        -ExpectedRevision $Revision -RiotOnlyCatalog -ReadWorkspaceSite:$ReadWorkspaceSite
    return
}

$snapshotPath = Join-Path $candidate ('ranked-refresh-' + [guid]::NewGuid().ToString('N') + '.json')
try {
    & (Join-Path $PSScriptRoot 'refresh-ranked-compositions.ps1') -AllowPartial -RiotCatalogCandidateDirectory $candidate `
        -ForCatalogFirstRehearsal -OutputPath $snapshotPath
} catch {
    if ($_.Exception.Message -cnotmatch '^RIOT_RANK_(PATCH_(UNVERIFIED|MISMATCH|ENVELOPE_MISMATCH)|MIXED_HOTFIX)$') { throw }
    if ($independentRoster) {
        Write-Warning 'Rank patch not verified; retaining the last verified release.'
        Write-Output 'CATALOG_FIRST_REHEARSAL_RESULT=KEEP_VERIFIED'
        Write-Output "CATALOG_FIRST_REHEARSAL_SITE=$baseline"
        return
    }
    Write-Warning 'Rank patch identity is absent or inconsistent; use only the verified current catalog.'
    $snapshotPath = ''
}
& (Join-Path $PSScriptRoot 'stage-riot-catalog-first-release.ps1') -CandidateDirectory $candidate -VerifiedBaselineSite $baseline `
    -RankedRehearsalSnapshotPath $snapshotPath -ExpectedRevision $Revision -ReadWorkspaceSite:$ReadWorkspaceSite -RequireNativeRankPatch
