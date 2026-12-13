$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

# Fault-inject curl's documented retry behavior: stdout cannot be rewound,
# whereas --output replaces the partial response before a successful retry.
$testRoot = Join-Path ([IO.Path]::GetTempPath()) ('tft-source-isolation-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $testRoot | Out-Null
$observationRoot = Join-Path $testRoot 'observations'
$userAgent = 'isolated-test'
$script:responseBody = '{"name":"魔女","value":7}'
$script:transportFails = $false
$script:downloadPath = ''
$previousExitCode = if (Test-Path Variable:\global:LASTEXITCODE) { $global:LASTEXITCODE } else { 0 }
function curl.exe {
    $outputIndex = [Array]::IndexOf($args, '--output')
    $global:LASTEXITCODE = if ($script:transportFails) { 28 } else { 0 }
    if ($outputIndex -lt 0) {
        # Partial first transfer followed by the complete successful retry.
        '{"name":"partial'
        $script:responseBody
    } else {
        $script:downloadPath = [string]$args[$outputIndex + 1]
        [IO.File]::WriteAllText($script:downloadPath, '{"name":"partial', [Text.UTF8Encoding]::new($false))
        if (-not $script:transportFails) {
            [IO.File]::WriteAllText($script:downloadPath, $script:responseBody, [Text.UTF8Encoding]::new($false))
        }
    }
}
try {
    foreach ($scriptName in @('refresh-live-data.ps1', 'refresh-live-data-gated.ps1')) {
        $tokens = $null; $errors = $null
        $ast = [Management.Automation.Language.Parser]::ParseFile((Join-Path $PSScriptRoot $scriptName), [ref]$tokens, [ref]$errors)
        $fn = $ast.Find({ param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Get-WebText' }, $true)
        if (-not $fn -or $errors.Count) { throw "Cannot extract $scriptName transport" }
        Invoke-Expression $fn.Extent.Text
        $script:transportFails = $false
        $script:downloadPath = ''
        $body = Get-WebText 'https://example.test/catalog.json'
        if ($body -cne $script:responseBody -or ($body | ConvertFrom-Json).name -cne '魔女') { throw "$scriptName mixed or altered response bytes" }
        if (-not $script:downloadPath -or (Test-Path -LiteralPath $script:downloadPath)) { throw "$scriptName leaked successful download" }
        if ($scriptName -eq 'refresh-live-data.ps1') {
            $proof = Get-ChildItem -LiteralPath $observationRoot -Filter '*.json' | Select-Object -First 1 | Get-Content -Raw | ConvertFrom-Json
            $expectedHash = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($body))).ToLowerInvariant()
            if ($proof.responseHash -ne $expectedHash -or $proof.bytes -ne [Text.Encoding]::UTF8.GetByteCount($body)) { throw 'Source evidence hash differs from successful response' }
        }
        $proofCount = @(Get-ChildItem -LiteralPath $observationRoot -Filter '*.json').Count
        $script:transportFails = $true
        $failed = $false
        try { Get-WebText 'https://example.test/failure.json' | Out-Null } catch { $failed = $true }
        if (-not $failed -or (Test-Path -LiteralPath $script:downloadPath)) { throw "$scriptName accepted failed transfer or leaked partial file" }
        if (@(Get-ChildItem -LiteralPath $observationRoot -Filter '*.json').Count -ne $proofCount) { throw 'Failed transfer wrote trusted source evidence' }
    }
    $tokens = $null; $errors = $null
    $ast = [Management.Automation.Language.Parser]::ParseFile((Join-Path $PSScriptRoot 'refresh-static-meta.ps1'), [ref]$tokens, [ref]$errors)
    $fn = $ast.Find({ param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Get-OptionalCompositionAugmentResults' }, $true)
    if (-not $fn -or $errors.Count) { throw 'Cannot extract optional composition augment transport' }
    Invoke-Expression $fn.Extent.Text
    $script:optionalCalls = 0
    $script:optionalFailure = ''
    function Get-Json {
        param([string]$Url)
        $script:optionalCalls++
        if ($script:optionalFailure) { throw $script:optionalFailure }
        return [pscustomobject]@{ results=[pscustomobject]@{
            comp=[pscustomobject]@{ augments=@([pscustomobject]@{ id='test-augment'; tier='S' }, [pscustomobject]@{ id='unverified-tier' }) }
            corrupt=[pscustomobject]@{ changedField=@() }
        } }
    }
    $optionalUrl = 'https://example.test/comp_augment_tiers?cluster_id=999'
    $optionalCache = @{}
    $skipped = Get-OptionalCompositionAugmentResults $optionalUrl $false $optionalCache
    if ($skipped.PSObject.Properties['comp'] -or $script:optionalCalls -ne 0) { throw 'Riot-only catalog must not request recommendations without verified rarity' }
    $script:optionalFailure = "Request failed after 3 attempts (28): $optionalUrl"
    foreach ($rank in 1..7) {
        $empty = Get-OptionalCompositionAugmentResults $optionalUrl $true $optionalCache
        if ($empty.PSObject.Properties['comp']) { throw 'Transient failure supplied recommendations' }
    }
    if ($script:optionalCalls -ne 1) { throw 'Optional failure was not shared across rank profiles' }
    $script:optionalFailure = ''
    $healthy = Get-OptionalCompositionAugmentResults $optionalUrl $true @{}
    if ($script:optionalCalls -ne 2 -or $healthy.comp.augments.Count -ne 1 -or $healthy.comp.augments[0].id -cne 'test-augment' -or
        $healthy.PSObject.Properties['corrupt']) { throw 'Next refresh did not regain safe recommendations only' }
    $script:optionalFailure = 'UNEXPECTED_LOCAL_ERROR'
    try {
        Get-OptionalCompositionAugmentResults $optionalUrl $true @{} | Out-Null
        throw 'Unexpected local failure was swallowed.'
    } catch {
        if ($_.Exception.Message -cne 'UNEXPECTED_LOCAL_ERROR') { throw }
    }
    Write-Output 'Source response isolation PASS: retry and hash, optional augment failure shared across seven ranks, next refresh recovers.'
} finally {
    Remove-Item Function:\curl.exe
    # The injected failure must not become the enclosing pwsh job's exit code.
    $global:LASTEXITCODE = $previousExitCode
    # Only the GUID-named fixture directory created above is disposable.
    if ([IO.Path]::GetFullPath($testRoot).StartsWith([IO.Path]::GetFullPath([IO.Path]::GetTempPath()), [StringComparison]::OrdinalIgnoreCase)) {
        Remove-Item -LiteralPath $testRoot -Recurse -Force
    }
}
