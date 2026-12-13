param(
    [Parameter(Mandatory)][string]$StagedSite,
    [Parameter(Mandatory)][string]$ExpectedSetId,
    [Parameter(Mandatory)][string]$ExpectedRevision,
    [Parameter(Mandatory)][string]$ExpectedVersionId,
    [string]$IsolatedTestWorkspace
)

# Activate local files only. The existing workflow owns commit, deploy and
# remote verification, and reaches them only after its regular checks pass.
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$root = (Get-Item -LiteralPath (Split-Path -Parent $PSScriptRoot)).FullName
. (Join-Path $PSScriptRoot 'patch-detection-policy.ps1')
. (Join-Path $PSScriptRoot 'published-data-contract.ps1')
. (Join-Path $PSScriptRoot 'catalog-first-handoff.ps1')

function Assert-RealDirectory([string]$Path, [string]$ExpectedParent) {
    $directory = Get-Item -LiteralPath $Path
    if (-not $directory.PSIsContainer -or $directory.Attributes.HasFlag([IO.FileAttributes]::ReparsePoint) -or
        $directory.Parent.FullName -ine $ExpectedParent) { throw 'CATALOG_FIRST_INSTALL_UNSAFE_DIRECTORY' }
    return $directory.FullName
}

$target = $root
if ($IsolatedTestWorkspace) {
    $testParent = Join-Path $root 'build/catalog-first-workflow-tests'
    $target = Assert-RealDirectory $IsolatedTestWorkspace $testParent
    if ((Split-Path -Leaf $target) -cnotmatch '^[a-f0-9]{32}$') { throw 'CATALOG_FIRST_INSTALL_UNSAFE_TEST_ROOT' }
} elseif ($env:GITHUB_ACTIONS -cne 'true' -or -not $env:GITHUB_WORKSPACE -or
    (Get-Item -LiteralPath $env:GITHUB_WORKSPACE).FullName -ine $root) {
    throw 'CATALOG_FIRST_INSTALL_REQUIRES_ACTIONS_CHECKOUT'
}

$site = Assert-RealDirectory (Join-Path $target 'site') $target
$sourceParent = Assert-RealDirectory (Join-Path $target 'source') $target
$source = Assert-RealDirectory (Join-Path $sourceParent 'current') $sourceParent
$handoff = Get-TftCatalogFirstHandoff -RepositoryRoot $root -SiteDirectory $StagedSite -BaselineSite $site `
    -ExpectedSetId $ExpectedSetId -ExpectedRevision $ExpectedRevision
if ($handoff.versionId -cne $ExpectedVersionId) { throw 'CATALOG_FIRST_INSTALL_VERSION_CHANGED' }

$backupParent = Assert-RealDirectory (Join-Path $root 'build') $root
$backup = Join-Path $backupParent ('catalog-first-install-' + [guid]::NewGuid().ToString('N'))
New-Item -Path $backup -ItemType Directory | Out-Null
$backup = Assert-RealDirectory $backup $backupParent
$oldSite = Join-Path $backup 'site'; $oldSource = Join-Path $backup 'current'
$siteInstalled = $false; $sourceInstalled = $false
try {
    Move-Item -LiteralPath $site -Destination $oldSite
    Move-Item -LiteralPath $source -Destination $oldSource
    Move-Item -LiteralPath $handoff.site -Destination $site
    $siteInstalled = $true
    Move-Item -LiteralPath $handoff.source -Destination $source
    $sourceInstalled = $true
    $current = Get-TftPublishedDataInputs $site
    if ($current.version.id -cne $handoff.versionId -or $current.index.latestVersionId -cne $handoff.stableVersionId) {
        throw 'CATALOG_FIRST_INSTALL_POINTER_CHANGED'
    }
    foreach ($key in @('tft_static_snapshot.json','tft/tft_catalog.json')) {
        if ((Get-FileHash -LiteralPath (Join-Path $source $key) -Algorithm SHA256).Hash.ToLowerInvariant() -cne $current.payloads[$key].sha256) {
            throw 'CATALOG_FIRST_INSTALL_PAYLOAD_CHANGED'
        }
    }
} catch {
    if ($sourceInstalled) { Move-Item -LiteralPath $source -Destination $handoff.source }
    if ($siteInstalled) { Move-Item -LiteralPath $site -Destination $handoff.site }
    if (Test-Path -LiteralPath $oldSource) { Move-Item -LiteralPath $oldSource -Destination $source }
    if (Test-Path -LiteralPath $oldSite) { Move-Item -LiteralPath $oldSite -Destination $site }
    throw
}
if ($env:GITHUB_OUTPUT -and -not $IsolatedTestWorkspace) {
    Add-Content -LiteralPath $env:GITHUB_OUTPUT -Value 'changed=true' -Encoding UTF8
}
Write-Output "Prepared checkout: $($handoff.versionId); stable $($handoff.stableVersionId) remains unchanged."
