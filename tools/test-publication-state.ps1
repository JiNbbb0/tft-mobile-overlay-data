$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
. (Join-Path $PSScriptRoot 'publication-reconcile-policy.ps1')
. (Join-Path $PSScriptRoot 'patch-detection-policy.ps1')
. (Join-Path $PSScriptRoot 'automation-health-policy.ps1')

function Assert-Equal($Expected, $Actual, [string]$Message) {
    if ($Expected -ne $Actual) { throw "$Message Expected=$Expected Actual=$Actual" }
}

function Assert-Rejected([scriptblock]$Operation, [string]$ExpectedError) {
    try { & $Operation | Out-Null } catch {
        if ($_.Exception.Message -clike $ExpectedError) { return }
        throw
    }
    throw "The invalid publication was accepted: $ExpectedError"
}

$id = 'tftset17-17.9-r409-m1234567890'
$sha = 'a' * 64
$otherSha = 'b' * 64

$inSync = Resolve-PublicationRequirement -LocalVersionId $id -LocalManifestSha256 $sha -RemoteReachable $true -RemoteVersionId $id -RemoteManifestSha256 $sha
Assert-Equal $false $inSync.publishRequired 'Matching public data must not redeploy.'
Assert-Equal 'IN_SYNC' $inSync.state 'Matching state mismatch.'

$oldPublic = Resolve-PublicationRequirement -LocalVersionId $id -LocalManifestSha256 $sha -RemoteReachable $true -RemoteVersionId 'tftset17-17.9-r409-m0000000000' -RemoteManifestSha256 $otherSha
Assert-Equal $true $oldPublic.publishRequired 'An old public version must redeploy.'
Assert-Equal 'VERSION_MISMATCH' $oldPublic.state 'Old public state mismatch.'

$sameIdWrongContent = Resolve-PublicationRequirement -LocalVersionId $id -LocalManifestSha256 $sha -RemoteReachable $true -RemoteVersionId $id -RemoteManifestSha256 $otherSha
Assert-Equal $true $sameIdWrongContent.publishRequired 'A same-ID manifest mismatch must redeploy.'
Assert-Equal 'MANIFEST_MISMATCH' $sameIdWrongContent.state 'Manifest mismatch state mismatch.'

$identityMissing = Resolve-PublicationRequirement -LocalVersionId $id -LocalManifestSha256 $sha -RemoteReachable $true -RemoteVersionId $id -RemoteManifestSha256 ''
Assert-Equal $true $identityMissing.publishRequired 'A missing public manifest identity must redeploy.'
Assert-Equal 'REMOTE_IDENTITY_MISSING' $identityMissing.state 'Missing identity state mismatch.'

$unavailable = Resolve-PublicationRequirement -LocalVersionId $id -LocalManifestSha256 $sha -RemoteReachable $false -RemoteFailure 'HTTP 404'
Assert-Equal $true $unavailable.publishRequired 'An unavailable public site must redeploy.'
Assert-Equal 'REMOTE_UNAVAILABLE' $unavailable.state 'Unavailable state mismatch.'

$previewId = 'tftset19-19.1-r430-m1234567890'
$stableId = 'tftset18-18.7-r426-m1234567890'
$oldStableId = 'tftset18-18.7-r426-m0000000000'
$paired = @{
    LocalVersionId = $previewId; LocalManifestSha256 = $sha; RemoteReachable = $true
    RemoteVersionId = $previewId; RemoteManifestSha256 = $sha
    LocalStableVersionId = $stableId; LocalStableManifestSha256 = $otherSha
}
$oldStable = Resolve-PublicationRequirement @paired -RemoteStableVersionId $oldStableId -RemoteStableManifestSha256 $otherSha
Assert-Equal $true $oldStable.publishRequired 'A matching preview cannot hide a stale stable pointer.'
Assert-Equal 'STABLE_VERSION_MISMATCH' $oldStable.state 'Stable pointer mismatch state.'
$wrongStableHash = Resolve-PublicationRequirement @paired -RemoteStableVersionId $stableId -RemoteStableManifestSha256 $sha
Assert-Equal $true $wrongStableHash.publishRequired 'The claimed rollback version must use the verified content.'
Assert-Equal 'STABLE_MANIFEST_MISMATCH' $wrongStableHash.state 'Stable manifest mismatch state.'
$samePair = Resolve-PublicationRequirement @paired -RemoteStableVersionId $stableId -RemoteStableManifestSha256 $otherSha
Assert-Equal $false $samePair.publishRequired 'The identical pair should not redeploy.'
Assert-Equal 'IN_SYNC' $samePair.state 'Identical pair state.'

$previewRecord = [pscustomobject]@{ id=$previewId; setId='TFTSet19'; patch='19.1'; revision='430'; releaseState='PARTIAL'; manifestUrl="bundles/$previewId/manifest.json"; manifestSha256='' }
$stableRecord = [pscustomobject]@{ id=$stableId; setId='TFTSet18'; patch='18.7'; revision='426'; releaseState='STABLE'; manifestUrl="bundles/$stableId/manifest.json"; manifestSha256='' }
$index = [pscustomobject]@{
    latestVersionId=$stableId; latestStableVersionId=$stableId; latestAvailableVersionId=$previewId
    versions=@($previewRecord,$stableRecord)
}
$pair = Get-TftPublicationVersionPair $index
Assert-Equal $previewId $pair.available.id 'The preview pointer does not serve the rollback version.'
Assert-Equal $stableId $pair.stable.id 'The stable pointer must continue to serve rollback.'
$legacyIndex = [pscustomobject]@{ latestVersionId=$stableId; versions=@($stableRecord) }
$legacyPair = Get-TftPublicationVersionPair $legacyIndex
Assert-Equal $stableId $legacyPair.available.id 'Legacy index must still use its only version.'
Assert-Equal $stableId $legacyPair.stable.id 'Legacy rollback identity must be preserved.'

$index.latestVersionId = $previewId
Assert-Rejected { Get-TftPublicationVersionPair $index } 'Legacy latest pointer does not match the stable pointer.'
$index.latestStableVersionId = $previewId
Assert-Rejected { Get-TftPublicationVersionPair $index } 'The stable pointer cannot refer to a partial release.'
$index.latestVersionId = $stableId
$index.latestStableVersionId = $stableId
$index.versions += $stableRecord
Assert-Rejected { Get-TftPublicationVersionPair $index } 'Invalid stable manifest reference.'
$index.versions = @($previewRecord,$stableRecord)
$stableRecord.manifestUrl = '../other/manifest.json'
Assert-Rejected { Get-TftPublicationVersionPair $index } 'Invalid stable manifest reference.'
$stableRecord.manifestUrl = "bundles/$stableId/manifest.json"

$stableManifest = [ordered]@{ id=$stableId; setId='TFTSet18'; patch='18.7'; revision='426' }
$stableBytes = [Text.Encoding]::UTF8.GetBytes(($stableManifest | ConvertTo-Json -Compress))
$stableRecord.manifestSha256 = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($stableBytes)).ToLowerInvariant()
Assert-Equal $stableRecord.manifestSha256 (Read-TftPublicationManifest $stableRecord $stableBytes).sha256 'A verified stable manifest must keep its exact hash.'
$stableManifest.patch = '19.1'
$wrongBytes = [Text.Encoding]::UTF8.GetBytes(($stableManifest | ConvertTo-Json -Compress))
Assert-Rejected { Read-TftPublicationManifest $stableRecord $wrongBytes } 'Index manifest SHA-256 does not match the manifest.'
$stableRecord.manifestSha256 = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($wrongBytes)).ToLowerInvariant()
Assert-Rejected { Read-TftPublicationManifest $stableRecord $wrongBytes } 'Index and manifest patch differ.'

# Run the same post-deploy payload checks as the HTTPS script, without a network dependency.
$remoteFiles = @{}
foreach ($record in @($previewRecord,$stableRecord)) {
    $files = @(foreach ($path in @('tft/tft_catalog.json','tft_static_snapshot.json')) {
        $payload = [Text.Encoding]::UTF8.GetBytes((@{ setId=$record.setId; path=$path } | ConvertTo-Json -Compress))
        $remoteFiles["/site/bundles/$($record.id)/files/$path"] = $payload
        @{ path=$path; url="files/$path"; bytes=$payload.Length; sha256=[Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($payload)).ToLowerInvariant() }
    })
    $manifestBytes = [Text.Encoding]::UTF8.GetBytes((@{
        id=$record.id; setId=$record.setId; patch=$record.patch; revision=$record.revision; files=$files
    } | ConvertTo-Json -Depth 6 -Compress))
    $remoteFiles["/site/$($record.manifestUrl)"] = $manifestBytes
    $record.manifestSha256 = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($manifestBytes)).ToLowerInvariant()
}
$verifyRequest = @{
    IndexUri='https://fixture.invalid/site/data-index.json'; VersionPair=$pair
    MaximumIndexBytes=1MB; MaximumFileBytes=1MB
    ReadBytes={ param($Uri,$Limit,$Types); return ,($remoteFiles[$Uri.AbsolutePath]) }
}
$proof = @(Get-TftVerifiedPublicationBundles @verifyRequest -Full)
Assert-Equal 2 $proof.Count 'Delivery checks both pointers.'
Assert-Equal 2 $proof[1].checkedCount 'Delivery checks the stable catalog and composition snapshot.'
$stablePayload = $remoteFiles["/site/bundles/$stableId/files/tft_static_snapshot.json"]
$originalByte = $stablePayload[0]
$stablePayload[0] = 32 # Corrupt only the stable snapshot, preserving byte length.
Assert-Rejected { Get-TftVerifiedPublicationBundles @verifyRequest } "SHA-256 mismatch: $stableId/tft_static_snapshot.json"
$stablePayload[0] = $originalByte
$verifyRequest.VersionPair = $legacyPair
$singleProof = @(Get-TftVerifiedPublicationBundles @verifyRequest)
Assert-Equal 1 $singleProof.Count 'Do not read or validate a shared pointer twice.'

$now = [DateTimeOffset]::Parse('2026-08-17T12:00:00Z')
$failures = @(1..4 | ForEach-Object { [pscustomobject]@{ conclusion = 'failure' } })
$failed = Resolve-AutomationHealth -CompletedRuns $failures -LastSuccessfulAt $now.AddHours(-1) -Now $now
Assert-Equal $true $failed.requiresAttention 'Four consecutive failures must require attention.'
Assert-Equal 4 $failed.consecutiveFailures 'Consecutive failure count mismatch.'

$healthy = Resolve-AutomationHealth -CompletedRuns @([pscustomobject]@{ conclusion = 'success' }) -LastSuccessfulAt $now.AddMinutes(-20) -Now $now
Assert-Equal $false $healthy.requiresAttention 'A recent success must be healthy.'

$stale = Resolve-AutomationHealth -CompletedRuns @([pscustomobject]@{ conclusion = 'success' }) -LastSuccessfulAt $now.AddHours(-7) -Now $now
Assert-Equal $true $stale.requiresAttention 'A success older than the SLA must require attention.'
Assert-Equal 'SUCCESS_STALE' $stale.reason 'Stale reason mismatch.'

$neverSuccessful = Resolve-AutomationHealth -CompletedRuns @() -LastSuccessfulAt $null -Now $now
Assert-Equal $true $neverSuccessful.requiresAttention 'Missing success history must require attention.'

$publicBroken = Resolve-AutomationHealth -CompletedRuns @([pscustomobject]@{ conclusion = 'success' }) -LastSuccessfulAt $now.AddMinutes(-5) -Now $now -PublicOutOfSync $true
Assert-Equal $true $publicBroken.requiresAttention 'A remaining public mismatch must require attention.'
Assert-Equal 'PUBLIC_OUT_OF_SYNC' $publicBroken.reason 'Public mismatch reason mismatch.'

$issueTitle = '[automation-health] TFT data publication requires attention'
Assert-Equal $null (Select-AutomationHealthIssue -Issues @() -Title $issueTitle) 'An empty issue response must be safe.'
Assert-Equal $null (Select-AutomationHealthIssue -Issues @($null, [pscustomobject]@{ number = 1 }) -Title $issueTitle) 'Malformed issue entries must be ignored.'
$matchingIssue = [pscustomobject]@{ number = 7; title = $issueTitle }
Assert-Equal 7 (Select-AutomationHealthIssue -Issues @([pscustomobject]@{ number = 2; title = 'other' }, $matchingIssue) -Title $issueTitle).number 'The matching health issue must be selected.'

Write-Output 'Publication reconciliation and automation health policy tests passed.'
