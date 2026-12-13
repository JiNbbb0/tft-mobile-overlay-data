Set-StrictMode -Version Latest

function Get-TftPublicationVersionPair([object]$Index) {
    $legacy = [string]$Index.latestVersionId
    $available = if ($Index.PSObject.Properties['latestAvailableVersionId']) { [string]$Index.latestAvailableVersionId } else { $legacy }
    $stable = if ($Index.PSObject.Properties['latestStableVersionId']) { [string]$Index.latestStableVersionId } else { $legacy }
    if ($legacy -cne $stable) { throw 'Legacy latest pointer does not match the stable pointer.' }
    $found = [ordered]@{}
    foreach ($entry in @(@('available',$available),@('stable',$stable))) {
        $name,$id = $entry
        if ($id -cnotmatch '^[a-z0-9][a-z0-9._-]{0,120}$' -or $id.Contains('..')) { throw "Unsafe $name version ID." }
        $records = @($Index.versions | Where-Object id -CEQ $id)
        if ($records.Count -ne 1 -or $records[0].manifestUrl -cne "bundles/$id/manifest.json") { throw "Invalid $name manifest reference." }
        $found[$name] = $records[0]
    }
    if ($found.stable.PSObject.Properties['releaseState'] -and $found.stable.releaseState -cne 'STABLE') {
        throw 'The stable pointer cannot refer to a partial release.'
    }
    [pscustomobject]$found
}

function Read-TftPublicationManifest([object]$Version, [byte[]]$Bytes) {
    $sha = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($Bytes)).ToLowerInvariant()
    if ($Version.PSObject.Properties['manifestSha256'] -and [string]$Version.manifestSha256 -and
        $Version.manifestSha256 -cne $sha) { throw 'Index manifest SHA-256 does not match the manifest.' }
    $manifest = [Text.Encoding]::UTF8.GetString($Bytes) | ConvertFrom-Json
    foreach ($field in @('id','setId','patch','revision')) {
        if ([string]$manifest.$field -cne [string]$Version.$field) { throw "Index and manifest $field differ." }
    }
    [pscustomobject]@{ sha256=$sha; manifest=$manifest }
}

function Get-TftVerifiedPublicationBundles {
    param(
        [uri]$IndexUri, [object]$VersionPair, [scriptblock]$ReadBytes,
        [int64]$MaximumIndexBytes, [int64]$MaximumFileBytes, [switch]$Full
    )

    $versions = @($VersionPair.available)
    if ($VersionPair.stable.id -cne $VersionPair.available.id) { $versions += $VersionPair.stable }
    $jsonTypes = @('application/json','text/json','text/plain','application/octet-stream')
    foreach ($version in $versions) {
        Assert-TftSetPatchAlignment ([string]$version.setId) ([string]$version.patch)
        $manifestUri = [uri]::new($IndexUri,[string]$version.manifestUrl)
        [byte[]]$manifestBytes = & $ReadBytes $manifestUri $MaximumIndexBytes $jsonTypes
        $manifest = (Read-TftPublicationManifest $version $manifestBytes).manifest
        if ($version.PSObject.Properties['sourceQueryHash'] -and [string]$version.sourceQueryHash -ne [string]$manifest.sourceQueryHash) { throw 'Source query identity mismatch' }
        $fileCount = @($manifest.files).Count
        if ($fileCount -lt 1 -or $fileCount -gt 1500) { throw 'Manifest file count is invalid' }
        $checks = @(foreach ($key in @('tft/tft_catalog.json','tft_static_snapshot.json')) {
            $required = @($manifest.files | Where-Object path -CEQ $key)
            if ($required.Count -ne 1) { throw "Manifest must have exactly one payload: $key" }
            $required[0]
        })
        $image = $manifest.files | Where-Object path -CLike 'tft/images/*' | Select-Object -First 1
        if ($image) { $checks += $image }
        if ($Full) { $checks = @($manifest.files) }
        foreach ($entry in $checks) {
            if ([int64]$entry.bytes -lt 1 -or [int64]$entry.bytes -gt $MaximumFileBytes) { throw "Manifest size exceeds limit: $($entry.path)" }
            $path = [string]$entry.url
            if ($path -cnotmatch '^\.\./\.\./blobs/[a-f0-9]{64}\.(png|jpg|jpeg|webp)$' -and
                ($path -cnotmatch '^files/[A-Za-z0-9._/-]+$' -or @($path.Split('/') | Where-Object { $_ -in @('','.','..') }).Count)) {
                throw "Unsafe payload URL: $($entry.path)"
            }
            $fileUri = [uri]::new($manifestUri,$path)
            $allowed = if ([string]$entry.path -match '\.json$') { $jsonTypes } elseif ([string]$entry.path -match '\.(png|jpg|jpeg|webp)$') { @('image/png','image/jpeg','image/webp','application/octet-stream') } else { @('text/plain','text/markdown','application/octet-stream') }
            [byte[]]$bytes = & $ReadBytes $fileUri ([int64]$entry.bytes) $allowed
            if ($bytes.LongLength -ne [int64]$entry.bytes) { throw "Downloaded size mismatch: $($entry.path)" }
            $actualSha = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($bytes)).ToLowerInvariant()
            if ($actualSha -cne [string]$entry.sha256) { throw "SHA-256 mismatch: $($version.id)/$($entry.path)" }
        }
        [pscustomobject]@{ id=$version.id; fileCount=$fileCount; checkedCount=$checks.Count }
    }
}

function Resolve-PublicationRequirement {
    param(
        [Parameter(Mandatory = $true)][string]$LocalVersionId,
        [Parameter(Mandatory = $true)][string]$LocalManifestSha256,
        [Parameter(Mandatory = $true)][bool]$RemoteReachable,
        [AllowEmptyString()][string]$RemoteVersionId = '',
        [AllowEmptyString()][string]$RemoteManifestSha256 = '',
        [AllowEmptyString()][string]$RemoteFailure = '',
        [string]$LocalStableVersionId = '',
        [string]$LocalStableManifestSha256 = '',
        [string]$RemoteStableVersionId = '',
        [string]$RemoteStableManifestSha256 = ''
    )

    if ($LocalVersionId -notmatch '^[a-z0-9._-]+$') {
        throw "Unsafe local version ID: $LocalVersionId"
    }
    if ($LocalManifestSha256 -notmatch '^[0-9a-f]{64}$') {
        throw 'Local manifest SHA-256 is invalid.'
    }

    if (-not $RemoteReachable) {
        return [pscustomobject][ordered]@{
            publishRequired = $true
            state = 'REMOTE_UNAVAILABLE'
            reason = $(if ($RemoteFailure) { $RemoteFailure } else { 'The public index could not be verified.' })
        }
    }
    if ($RemoteVersionId -ne $LocalVersionId) {
        return [pscustomobject][ordered]@{
            publishRequired = $true
            state = 'VERSION_MISMATCH'
            reason = "Public latest '$RemoteVersionId' does not match tracked latest '$LocalVersionId'."
        }
    }
    if ($RemoteManifestSha256 -notmatch '^[0-9a-f]{64}$') {
        return [pscustomobject][ordered]@{
            publishRequired = $true
            state = 'REMOTE_IDENTITY_MISSING'
            reason = 'The public manifest identity is missing or invalid.'
        }
    }
    if ($RemoteManifestSha256 -ne $LocalManifestSha256) {
        return [pscustomobject][ordered]@{
            publishRequired = $true
            state = 'MANIFEST_MISMATCH'
            reason = 'The public manifest SHA-256 does not match the tracked site.'
        }
    }
    if ($LocalStableVersionId) {
        if ($LocalStableManifestSha256 -cnotmatch '^[0-9a-f]{64}$') { throw 'Local stable manifest SHA-256 is invalid.' }
        if ($RemoteStableVersionId -cne $LocalStableVersionId) {
            return [pscustomobject][ordered]@{
                publishRequired = $true
                state = 'STABLE_VERSION_MISMATCH'
                reason = 'Public stable version differs from the tracked rollback version.'
            }
        }
        if ($RemoteStableManifestSha256 -cne $LocalStableManifestSha256) {
            return [pscustomobject][ordered]@{
                publishRequired = $true
                state = 'STABLE_MANIFEST_MISMATCH'
                reason = 'Public stable manifest SHA-256 differs from the tracked rollback version.'
            }
        }
    }

    return [pscustomobject][ordered]@{
        publishRequired = $false
        state = 'IN_SYNC'
        reason = 'The public version pointers and manifest identities match the tracked site.'
    }
}
