param(
    [Parameter(Mandatory = $true)][ValidatePattern('^https://')][string]$DataIndexUrl,
    [int64]$MaximumIndexBytes = 1048576,
    [int64]$MaximumFileBytes = 31457280,
    [switch]$Full
)

$ErrorActionPreference = "Stop"
Set-StrictMode -Version Latest
. (Join-Path $PSScriptRoot 'publication-reconcile-policy.ps1')
. (Join-Path $PSScriptRoot 'patch-detection-policy.ps1')
Add-Type -AssemblyName System.Net.Http
$client = [Net.Http.HttpClient]::new()
$client.Timeout = [TimeSpan]::FromSeconds(60)
$client.DefaultRequestHeaders.UserAgent.ParseAdd("TFT-Mobile-Overlay-Data/1.0 remote-validator")

function Get-RemoteBytes([uri]$Uri, [int64]$Limit, [string[]]$AllowedContentTypes) {
    if ($Uri.Scheme -ne "https") { throw "Non-HTTPS URL refused: $Uri" }
    $response = $null
    for ($attempt = 1; $attempt -le 3; $attempt++) {
        $response = $client.GetAsync($Uri, [Net.Http.HttpCompletionOption]::ResponseHeadersRead).GetAwaiter().GetResult()
        if ($response.IsSuccessStatusCode) { break }
        $statusCode = [int]$response.StatusCode
        $transient = $statusCode -in @(429, 500, 502, 503, 504)
        $response.Dispose()
        $response = $null
        if (-not $transient -or $attempt -eq 3) { throw "HTTP $statusCode after $attempt attempt(s): $Uri" }
        Start-Sleep -Milliseconds (500 * $attempt)
    }
    try {
        if ($null -eq $response) { throw "No HTTP response: $Uri" }
        if ($response.RequestMessage.RequestUri.Scheme -ne "https" -or $response.RequestMessage.RequestUri.Authority -ine $Uri.Authority) {
            throw "Response left the configured HTTPS host: $Uri"
        }
        $length = $response.Content.Headers.ContentLength
        if ($length -and $length -gt $Limit) { throw "Content-Length exceeds limit: $Uri" }
        $contentType = [string]$response.Content.Headers.ContentType.MediaType
        if ($AllowedContentTypes.Count -gt 0 -and $contentType -notin $AllowedContentTypes) { throw "Unexpected Content-Type '$contentType': $Uri" }
        $bytes = $response.Content.ReadAsByteArrayAsync().GetAwaiter().GetResult()
        if ($bytes.LongLength -gt $Limit) { throw "Downloaded content exceeds limit: $Uri" }
        return ,$bytes
    } finally {
        if ($null -ne $response) { $response.Dispose() }
    }
}

function Get-Json([uri]$Uri, [int64]$Limit) {
    $bytes = Get-RemoteBytes $Uri $Limit @('application/json','text/json','text/plain','application/octet-stream')
    try { return [Text.Encoding]::UTF8.GetString($bytes) | ConvertFrom-Json } catch { throw "Invalid JSON: $Uri" }
}

try {
    $indexUri = [uri]$DataIndexUrl
    if (-not $indexUri.AbsolutePath.EndsWith('/data-index.json', [StringComparison]::Ordinal)) { throw "URL must end with data-index.json" }
    $index = Get-Json $indexUri $MaximumIndexBytes
    if ([int]$index.schemaVersion -ne 1 -or -not $index.latestVersionId -or @($index.versions).Count -lt 1 -or @($index.versions).Count -gt 100) { throw "Invalid data-index structure" }
    $pair = Get-TftPublicationVersionPair $index
    $verified = Get-TftVerifiedPublicationBundles -IndexUri $indexUri -VersionPair $pair -ReadBytes ${function:Get-RemoteBytes} `
        -MaximumIndexBytes $MaximumIndexBytes -MaximumFileBytes $MaximumFileBytes -Full:$Full
    foreach ($proof in $verified) {
        Write-Output "Remote bundle verified: $($proof.id) Files=$($proof.fileCount) Checked=$($proof.checkedCount)"
    }
    Write-Output "Remote validation passed: Available=$($pair.available.id) Stable=$($pair.stable.id)"
} finally {
    $client.Dispose()
}
