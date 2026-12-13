# Only a validated catalog-first candidate can cross from acquisition to the
# publication workflow. This handoff never changes tracked roots or deploys.
function Get-TftCatalogFirstHandoff {
    param([string]$RepositoryRoot, [string]$SiteDirectory, [string]$BaselineSite,
        [string]$ExpectedSetId, [string]$ExpectedRevision)
    $repo = (Get-Item -LiteralPath $RepositoryRoot).FullName
    $siteRoot = Get-Item -LiteralPath $SiteDirectory
    $site = $siteRoot.FullName
    $stagingRoot = Join-Path $repo 'build/catalog-first-rehearsals'
    $prefix = $stagingRoot + [IO.Path]::DirectorySeparatorChar
    if (-not $site.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase) -or
        [IO.Path]::GetRelativePath($stagingRoot, $site) -cnotmatch ('^[a-f0-9]{32}' + [regex]::Escape([string][IO.Path]::DirectorySeparatorChar) + 'site$')) {
        throw 'CATALOG_FIRST_HANDOFF_PATH'
    }
    $source = Join-Path (Split-Path -Parent $site) 'source'
    foreach ($dir in @($siteRoot, (Get-Item -LiteralPath $source), (Get-Item -LiteralPath (Split-Path -Parent $site)))) {
        if (-not $dir.PSIsContainer -or $dir.Attributes.HasFlag([IO.FileAttributes]::ReparsePoint)) { throw 'CATALOG_FIRST_HANDOFF_REPARSE_POINT' }
    }
    $published = Get-TftPublishedDataInputs $site
    $stable = Get-TftPublishedDataInputs $site -Pointer Stable
    $old = Get-TftPublishedDataInputs $BaselineSite -Pointer Stable
    $previousAvailable = Get-TftPublishedDataInputs $BaselineSite
    Assert-TftSetPatchAlignment $published.version.setId $published.version.patch
    Assert-TftSetPatchAlignment $stable.version.setId $stable.version.patch
    if ($published.version.setId -cne $ExpectedSetId -or [string]$published.version.revision -cne $ExpectedRevision -or
        $published.version.releaseState -cne 'PARTIAL' -or $published.version.validationStatus -cne 'PARTIAL_PASS' -or
        $published.version.readiness -cnotin @('CATALOG_READY','META_COLLECTING') -or
        $published.snapshot.sourceProfile -cne 'RIOT_DATA_DRAGON_CATALOG_FIRST_V1' -or
        $published.snapshot.PSObject.Properties['localCandidateOnly'] -or $published.catalog.PSObject.Properties['distributionPolicy'] -or
        $stable.version.id -cne $published.index.latestVersionId -or $stable.version.id -cne $old.version.id -or
        $stable.version.manifestSha256 -cne $old.version.manifestSha256 -or
        $stable.version.releaseState -cne 'STABLE' -or $stable.version.validationStatus -cne 'PASS' -or
        $stable.version.sourceAlignment -cne 'VERIFIED' -or
        (Compare-TftReleaseChronology $stable.version.setId $stable.version.patch $published.version.setId $published.version.patch) -ge 0 -or
        (Compare-TftReleaseChronology $previousAvailable.version.setId $previousAvailable.version.patch $published.version.setId $published.version.patch) -gt 0 -or
        $previousAvailable.version.id -ceq $published.version.id) { throw 'CATALOG_FIRST_HANDOFF_IDENTITY' }

    # Workflow checks read source/current later, whereas Pages serves site/.
    # Verify all paired bytes, not just the two JSON payloads.
    $manifest = Get-Content -LiteralPath (Join-Path $site $published.version.manifestUrl) -Raw | ConvertFrom-Json
    $expected = [Collections.Generic.Dictionary[string,object]]::new([StringComparer]::Ordinal)
    foreach ($asset in $manifest.files) {
        # The history publisher adds this diagnostic; it is not in source/current.
        if ($asset.path -ceq 'metadata/STATS_BASIS.json') { continue }
        if (-not $expected.TryAdd([string]$asset.path,$asset)) { throw 'CATALOG_FIRST_HANDOFF_DUPLICATE_PATH' }
    }
    foreach ($entry in Get-ChildItem -LiteralPath $source -Recurse -Force) {
        if ($entry.Attributes.HasFlag([IO.FileAttributes]::ReparsePoint)) { throw 'CATALOG_FIRST_HANDOFF_REPARSE_POINT' }
        if ($entry.PSIsContainer) { continue }
        $key = [IO.Path]::GetRelativePath($source, $entry.FullName).Replace('\','/')
        if (-not $expected.ContainsKey($key)) { throw 'CATALOG_FIRST_HANDOFF_UNEXPECTED_FILE' }
        $spec = $expected[$key]
        if ($entry.Length -ne $spec.bytes -or
            (Get-FileHash -LiteralPath $entry.FullName -Algorithm SHA256).Hash.ToLowerInvariant() -cne $spec.sha256) {
            throw 'CATALOG_FIRST_HANDOFF_PAYLOAD_MISMATCH'
        }
        [void]$expected.Remove($key)
    }
    if ($expected.Count) { throw 'CATALOG_FIRST_HANDOFF_MISSING_FILES' }
    [pscustomobject]@{
        site=$site; source=$source; versionId=$published.version.id; setId=$published.version.setId
        patch=$published.version.patch; revision=[string]$published.version.revision
        updateKind=$published.version.updateKind; stableVersionId=$stable.version.id
    }
}
