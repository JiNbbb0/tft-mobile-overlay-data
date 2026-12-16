# Previous immutable blobs are only a cache. Current Riot JSON still chooses
# every URL. A changed document may only reuse an identical versioned URL
# (image path = SHA-256 of URL) for the same official entity and name.
function Get-TftPublishedRiotImageCache {
    param([string]$SiteDirectory, [string]$SetId, [string]$Patch, [string]$Version,
        [System.Collections.IDictionary]$CurrentSources, [switch]$IndependentRoster,
        [System.Collections.IDictionary]$CurrentGroups)
    $cache = [Collections.Generic.Dictionary[string,object]]::new([StringComparer]::Ordinal)
    try {
        $site = (Get-Item -LiteralPath $SiteDirectory).FullName
        $previous = Get-TftPublishedDataInputs $site
        if ($previous.version.setId -cne $SetId -or (-not $IndependentRoster -and $previous.version.patch -cne $Patch) -or
            $previous.catalog.set.dataDragonVersion -cne $Version -or $previous.version.releaseState -cne 'PARTIAL' -or
            $previous.version.validationStatus -cne 'PARTIAL_PASS' -or
            $previous.snapshot.sourceProfile -cne 'RIOT_DATA_DRAGON_CATALOG_FIRST_V1' -or
            $previous.snapshot.PSObject.Properties['localCandidateOnly'] -or $previous.catalog.PSObject.Properties['distributionPolicy']) { return ,$cache }
        $manifestPath = Join-Path $site $previous.version.manifestUrl
        $manifest = Get-Content -LiteralPath $manifestPath -Raw | ConvertFrom-Json
        $evidence = @($manifest.files | Where-Object path -CEQ 'metadata/DATA_SOURCE_MANIFEST.json')
        if ($evidence.Count -ne 1 -or $evidence[0].url -cne 'files/metadata/DATA_SOURCE_MANIFEST.json') { return ,$cache }
        $path = Join-Path (Split-Path -Parent $manifestPath) $evidence[0].url
        $file = Get-Item -LiteralPath $path
        if ($file.Length -ne $evidence[0].bytes -or $file.Length -gt 2MB -or
            (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash.ToLowerInvariant() -cne $evidence[0].sha256) { return ,$cache }
        $source = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json
        if ($source.sourceProfile -cne 'RIOT_DATA_DRAGON_CATALOG_FIRST_V1' -or $source.setId -cne $SetId -or
            $source.patch -cne $previous.version.patch -or [string]$source.revisionId -cne [string]$previous.version.revision -or
            $source.coherenceStatus -cne 'VERIFIED') { return ,$cache }
        $base = "https://ddragon.leagueoflegends.com/cdn/$Version"
        foreach ($kind in @(@('champions','champion'),@('traits','trait'),@('items','item'),@('augments','augments'))) {
            $group, $fileName = $kind
            $url = "$base/data/ja_JP/tft-$fileName.json"
            $oldSource = @($source.sources | Where-Object sourceUrl -CEQ $url)
            $observed = $CurrentSources[$url]
            if ($oldSource.Count -ne 1 -or $oldSource[0].verdict -cne 'VERIFIED' -or $oldSource[0].hashBasis -cne 'source-response' -or
                -not $observed -or $oldSource[0].responseHash -cnotmatch '^[a-f0-9]{64}$' -or
                $observed.sha256OfUtf8Text -cnotmatch '^[a-f0-9]{64}$') { continue }
            $changed = $oldSource[0].responseHash -cne $observed.sha256OfUtf8Text
            if ($changed -and (-not $IndependentRoster -or -not $CurrentGroups)) { continue }
            $imageIds = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
            $current = [Collections.Generic.Dictionary[string,object]]::new([StringComparer]::Ordinal)
            if ($changed) { foreach ($row in $CurrentGroups[$group]) { $current.Add($row.id,$row) } }
            foreach ($record in $previous.catalog.$group) {
                if ($changed -and (-not $current.ContainsKey($record.id) -or $current[$record.id].image -cne $record.image -or
                    $current[$record.id].nameJa -cne $record.nameJa -or $current[$record.id].nameEn -cne $record.nameEn)) { continue }
                [void]$imageIds.Add([string]$record.image)
            }
            foreach ($entry in $manifest.files) {
                if ($entry.path -cnotmatch '^tft/images/[a-f0-9]{64}\.png$' -or -not $imageIds.Contains($entry.path) -or
                    $entry.sha256 -cnotmatch '^[a-f0-9]{64}$' -or $entry.url -cne "../../blobs/$($entry.sha256).png" -or
                    $entry.bytes -lt 8 -or $entry.bytes -gt 4000000) { continue }
                $cache[$entry.path] = [pscustomobject]@{
                    path=(Join-Path $site "blobs/$($entry.sha256).png"); sha256=$entry.sha256; bytes=$entry.bytes
                }
            }
        }
    } catch {
        # A malformed cache is discarded; source generation never uses it as
        # evidence that the current patch is available or that an image exists.
        $cache.Clear()
        Write-Warning 'Previous Riot image cache unavailable; fetch current assets from Riot.'
    }
    return ,$cache
}
