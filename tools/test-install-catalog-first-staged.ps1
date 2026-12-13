param([Parameter(Mandatory)][string]$CandidateSite, [Parameter(Mandatory)][string]$BaselineSite)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$root = Split-Path -Parent $PSScriptRoot
. (Join-Path $PSScriptRoot 'published-data-contract.ps1')
$site = (Get-Item -LiteralPath $CandidateSite).FullName
$baseline = (Get-Item -LiteralPath $BaselineSite).FullName
$baselineVersion = Get-TftPublishedDataInputs $baseline
$candidateVersion = Get-TftPublishedDataInputs $site
$testRoot = Join-Path $root ('build/catalog-first-workflow-tests/' + [guid]::NewGuid().ToString('N'))
$stageRoot = Join-Path $root ('build/catalog-first-rehearsals/' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path (Join-Path $testRoot 'source'),$stageRoot | Out-Null
Copy-Item -LiteralPath $baseline -Destination (Join-Path $testRoot 'site') -Recurse
Copy-Item -LiteralPath (Join-Path (Split-Path -Parent $baseline) 'source') -Destination (Join-Path $testRoot 'source/current') -Recurse
Copy-Item -LiteralPath $site -Destination (Join-Path $stageRoot 'site') -Recurse
Copy-Item -LiteralPath (Join-Path (Split-Path -Parent $site) 'source') -Destination (Join-Path $stageRoot 'source') -Recurse
$opts = @{
    StagedSite=(Join-Path $stageRoot 'site'); ExpectedSetId=$candidateVersion.version.setId
    ExpectedRevision=[string]$candidateVersion.version.revision; ExpectedVersionId=$candidateVersion.version.id
    IsolatedTestWorkspace=$testRoot
}
$installer = Join-Path $PSScriptRoot 'install-catalog-first-staged.ps1'
$failurePath = Join-Path $stageRoot 'source'
$injectStageFailure = $true
function Move-Item {
    param([string]$LiteralPath, [string]$Destination)
    if ($injectStageFailure -and $LiteralPath -ieq $failurePath) { throw 'TEST_INSTALL_SECOND_MOVE_FAILED' }
    Microsoft.PowerShell.Management\Move-Item -LiteralPath $LiteralPath -Destination $Destination
}
try { & $installer @opts; throw 'UNEXPECTED_INSTALL_SUCCESS' }
catch { if ($_.Exception.Message -cne 'TEST_INSTALL_SECOND_MOVE_FAILED') { throw } }
$rollback = Get-TftPublishedDataInputs (Join-Path $testRoot 'site')
if ($rollback.version.id -cne $baselineVersion.version.id -or
    (Get-FileHash -LiteralPath (Join-Path $testRoot 'source/current/tft_static_snapshot.json')).Hash.ToLowerInvariant() -cne
        $baselineVersion.payloads['tft_static_snapshot.json'].sha256 -or -not (Test-Path -LiteralPath $opts.StagedSite)) {
    throw 'Failed install did not restore both roots.'
}
$injectStageFailure = $false
& $installer @opts
$actual = Get-TftPublishedDataInputs (Join-Path $testRoot 'site')
if ($actual.version.id -cne $candidateVersion.version.id -or $actual.index.latestVersionId -cne $baselineVersion.index.latestVersionId) {
    throw 'Wrong candidate or stable pointer in checkout.'
}
& (Join-Path $PSScriptRoot 'validate-data-compatibility.ps1') -SnapshotPath (Join-Path $testRoot 'source/current/tft_static_snapshot.json') `
    -CatalogPath (Join-Path $testRoot 'source/current/tft/tft_catalog.json')
Write-Output 'Catalog-first Actions checkout PASS: failed move restored both roots; successful move preserved stable and passed compatibility.'
