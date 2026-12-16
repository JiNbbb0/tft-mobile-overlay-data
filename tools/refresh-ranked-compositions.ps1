param(
    [string]$OutputPath = 'source/current/tft_static_snapshot.json',
    [string]$CatalogPath = 'source/current/tft/tft_catalog.json',
    [string]$RiotCatalogCandidateDirectory,
    [switch]$ForCatalogFirstRehearsal,
    [switch]$AllowPartial
)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
. (Join-Path $PSScriptRoot 'composition-rank-contract.ps1')
. (Join-Path $PSScriptRoot 'riot-catalog-rank-proof.ps1')
$root = Split-Path -Parent $PSScriptRoot
function Resolve-Input([string]$Path) {
    if ([IO.Path]::IsPathRooted($Path)) { return [IO.Path]::GetFullPath($Path) }
    return [IO.Path]::GetFullPath((Join-Path $root $Path))
}
$output = Resolve-Input $OutputPath
$catalogFile = Resolve-Input $CatalogPath
$riotCandidate = -not [string]::IsNullOrWhiteSpace($RiotCatalogCandidateDirectory)
if ($ForCatalogFirstRehearsal -and -not $riotCandidate) { throw 'Rank rehearsal needs a current official catalog.' }
if ($riotCandidate) {
    $candidateDirectory = (Get-Item -LiteralPath $RiotCatalogCandidateDirectory).FullName
    $candidateRoot = (Join-Path $root 'build/riot-catalog-candidates') + [IO.Path]::DirectorySeparatorChar
    if (-not $candidateDirectory.StartsWith($candidateRoot, [StringComparison]::OrdinalIgnoreCase) -or
        -not $output.StartsWith($candidateDirectory + [IO.Path]::DirectorySeparatorChar, [StringComparison]::OrdinalIgnoreCase)) {
        throw 'Official-base rank candidate must stay in its isolated directory.'
    }
    & (Join-Path $PSScriptRoot 'test-riot-catalog-candidate.ps1') -CandidateDirectory $candidateDirectory
    $catalogFile = Join-Path $candidateDirectory 'tft/tft_catalog.json'
}
$catalog = Get-Content -Raw -LiteralPath $catalogFile | ConvertFrom-Json
$registry = Get-Content -Raw -LiteralPath (Join-Path $root 'config/composition-ranks.json') | ConvertFrom-Json
# One batch owns this cache; no prior-run statistics or failures can be reused.
$responses = @{}
$workspace = if ($riotCandidate) { Join-Path $candidateDirectory ('ranks-' + [guid]::NewGuid().ToString('N')) }
    else { Join-Path $root ('build/ranked-compositions-' + [guid]::NewGuid().ToString('N')) }
New-Item -ItemType Directory -Path $workspace -Force | Out-Null
$snapshots = @{}
$rankProofs = @()
foreach ($rank in @($registry.ranks | Sort-Object @{Expression={ if ($_.id -eq $registry.defaultRankId) { 0 } else { 1 } }})) {
    $path = Join-Path $workspace ("$($rank.id.ToLowerInvariant()).json")
    # A sparse high-rank population is valid partial data, never a different rank.
    $partial = $AllowPartial -or [string]$rank.id -ne [string]$registry.defaultRankId
    & (Join-Path $PSScriptRoot 'refresh-static-meta.ps1') -OutputPath $path -RankId ([string]$rank.id) -ResponseCache $responses -AllowPartial:$partial -RiotCatalogCandidateDirectory $RiotCatalogCandidateDirectory -ForCatalogFirstRehearsal:$ForCatalogFirstRehearsal
    & (Join-Path $PSScriptRoot 'validate-static-meta.ps1') -SnapshotPath $path -CatalogPath $catalogFile -RankId ([string]$rank.id) -AllowRiotCatalogCandidate:$riotCandidate
    $snapshot = Get-Content -Raw -LiteralPath $path | ConvertFrom-Json
    if ([string]$snapshot.setId -cne [string]$catalog.set.id) { throw 'Rank generation/catalog set mismatch' }
    $snapshots[[string]$rank.id] = $snapshot
    if ($ForCatalogFirstRehearsal) { $rankProofs += New-TftRiotRankProof -Snapshot $snapshot -RankId $rank.id -ResponseCache $responses -Patch $catalog.set.tftPatch }
}
$base = $snapshots[[string]$registry.defaultRankId]
$envelope = [ordered]@{
    schemaVersion = 1
    setId = [string]$base.setId
    patch = [string]$catalog.set.tftPatch
    revision = [string]$base.clusterId
    defaultRankId = [string]$registry.defaultRankId
    options = @($registry.ranks | ForEach-Object { [ordered]@{ id=[string]$_.id; label=[string]$_.label } })
    datasets = @($registry.ranks | Where-Object id -NE $registry.defaultRankId | ForEach-Object {
        [ordered]@{ rankId=[string]$_.id; snapshot=$snapshots[[string]$_.id] }
    })
}
if ($ForCatalogFirstRehearsal) { $envelope['statisticsPatch'] = [string]$rankProofs[0].resolvedPatch }
$base | Add-Member -NotePropertyName compositionRanks -NotePropertyValue ([pscustomobject]$envelope)
Assert-CompositionRanks -Snapshot $base -Patch ([string]$catalog.set.tftPatch)
if ($ForCatalogFirstRehearsal) { Assert-TftRiotRankProofs -Snapshot $base -Patch $catalog.set.tftPatch -Proofs $rankProofs -RequireNativePatch }
$json = ($base | ConvertTo-Json -Depth 40 -Compress) + "`n"
if ([Text.Encoding]::UTF8.GetByteCount($json) -gt 30MB) { throw 'Rank snapshot exceeds 30 MiB limit' }
# Old source survives until ALL ranks validate. Pipeline backup/index gates remain unchanged.
New-Item -ItemType Directory -Path (Split-Path -Parent $output) -Force | Out-Null
$temporary = "$output.pending"
[IO.File]::WriteAllText($temporary, $json, [Text.UTF8Encoding]::new($false))
[IO.File]::Move($temporary, $output, $true)
if ($ForCatalogFirstRehearsal) {
    $evidence = [ordered]@{ snapshotSha256=(Get-FileHash -LiteralPath $output).Hash.ToLowerInvariant(); ranks=$rankProofs }
    $lookupUrl = "https://data.metatft.com/lookups/$($catalog.set.id)_latest_ja_jp.json"
    if ($responses.ContainsKey($lookupUrl)) {
        [IO.File]::WriteAllText("$output.tooltip-source.json", [string]$responses[$lookupUrl])
        $evidence['tooltipSha256'] = (Get-FileHash -LiteralPath "$output.tooltip-source.json").Hash.ToLowerInvariant()
    }
    [IO.File]::WriteAllText("$output.rank-evidence.json", ($evidence | ConvertTo-Json -Depth 10 -Compress))
}
Write-Output "Rank generation PASS: Ranks=$($registry.ranks.Count) UniqueRequests=$($responses.Count) Bytes=$([Text.Encoding]::UTF8.GetByteCount($json))"
