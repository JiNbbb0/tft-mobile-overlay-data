param([Parameter(Mandatory)][string]$CandidateSite, [Parameter(Mandatory)][string]$BaselineSite)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$root = Split-Path -Parent $PSScriptRoot
. (Join-Path $PSScriptRoot 'published-data-contract.ps1')
. (Join-Path $PSScriptRoot 'patch-detection-policy.ps1')
. (Join-Path $PSScriptRoot 'catalog-first-handoff.ps1')

function Assert-HandoffRejected([scriptblock]$Test, [string]$Code) {
    try { & $Test | Out-Null; throw 'UNEXPECTED_HANDOFF_ACCEPTANCE' }
    catch { if ($_.Exception.Message -cne $Code) { throw } }
}
$site = (Get-Item -LiteralPath $CandidateSite).FullName
$baseline = (Get-Item -LiteralPath $BaselineSite).FullName
$published = Get-TftPublishedDataInputs $site
$inputs = @{
    RepositoryRoot=$root; SiteDirectory=$site; BaselineSite=$baseline
    ExpectedSetId=$published.version.setId; ExpectedRevision=[string]$published.version.revision
}
$hashBefore = (Get-FileHash -LiteralPath (Join-Path $baseline 'data-index.json')).Hash
$proof = Get-TftCatalogFirstHandoff @inputs
if ($proof.versionId -cne $published.version.id -or $proof.versionId -ceq $proof.stableVersionId) { throw 'Incorrect queue for the candidate.' }

$wrong = $inputs.Clone(); $wrong.ExpectedRevision = ([int64]$inputs.ExpectedRevision + 1).ToString()
Assert-HandoffRejected { Get-TftCatalogFirstHandoff @wrong } 'CATALOG_FIRST_HANDOFF_IDENTITY'
$wrong = $inputs.Clone(); $wrong.BaselineSite = $site
Assert-HandoffRejected { Get-TftCatalogFirstHandoff @wrong } 'CATALOG_FIRST_HANDOFF_IDENTITY'
$wrong = $inputs.Clone(); $wrong.SiteDirectory = Join-Path $root 'site'
Assert-HandoffRejected { Get-TftCatalogFirstHandoff @wrong } 'CATALOG_FIRST_HANDOFF_PATH'

# Inject a bad SHA through the hash boundary. The real site and source are
# immutable, so no test needs to corrupt the validated candidate's bytes.
$badFile = Join-Path $proof.source 'tft/tft_catalog.json'
function Get-FileHash {
    param([string]$LiteralPath, [string]$Algorithm = 'SHA256')
    if ($LiteralPath -ieq $badFile) { return [pscustomobject]@{ Hash=('f' * 64) } }
    Microsoft.PowerShell.Utility\Get-FileHash -LiteralPath $LiteralPath -Algorithm $Algorithm
}
Assert-HandoffRejected { Get-TftCatalogFirstHandoff @inputs } 'CATALOG_FIRST_HANDOFF_PAYLOAD_MISMATCH'
if ((Get-FileHash -LiteralPath (Join-Path $baseline 'data-index.json')).Hash -cne $hashBefore) { throw 'Baseline index changed during read-only verification.' }
Write-Output "Catalog-first handoff PASS: $($proof.versionId), separate stable $($proof.stableVersionId), wrong identity/path and changed source rejected."
