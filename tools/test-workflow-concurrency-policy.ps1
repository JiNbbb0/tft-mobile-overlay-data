$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$repositoryRoot = [IO.Path]::GetFullPath((Split-Path -Parent $PSScriptRoot))
$refreshPath = Join-Path $repositoryRoot '.github/workflows/refresh-tft-data.yml'
$watchdogPath = Join-Path $repositoryRoot '.github/workflows/automation-watchdog.yml'
$validationPath = Join-Path $repositoryRoot '.github/workflows/validate-ranked-compositions.yml'
$contractRunnerPath = Join-Path $repositoryRoot 'tools/test-refresh-contracts.ps1'

foreach ($path in @($refreshPath, $watchdogPath, $validationPath, $contractRunnerPath)) {
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
        throw "Workflow concurrency fixture is missing: $path"
    }
}

$refresh = Get-Content -Raw -Encoding UTF8 -LiteralPath $refreshPath
$watchdog = Get-Content -Raw -Encoding UTF8 -LiteralPath $watchdogPath
$validation = Get-Content -Raw -Encoding UTF8 -LiteralPath $validationPath
$contractRunner = Get-Content -Raw -Encoding UTF8 -LiteralPath $contractRunnerPath

if ($refresh -notmatch '(?m)^\s{2}group:\s+tft-data-publication\s*$') {
    throw 'The refresh workflow must retain the publication lock.'
}
if ($watchdog -notmatch '(?m)^\s{2}group:\s+tft-data-watchdog\s*$') {
    throw 'The watchdog inspection workflow must use an independent concurrency group.'
}
if ($watchdog -notmatch '(?ms)^\s{2}repair-publication:.*?^\s{4}concurrency:\s*\r?\n\s{6}group:\s+tft-data-publication\s*$') {
    throw 'The watchdog repair deployment must acquire the publication lock.'
}
if ($refresh -match 'test-new-set-readiness\.ps1' -or $refresh -match 'test-refresh-contracts\.ps1') {
    throw 'Synthetic contract fixtures must not delay every scheduled live refresh.'
}
if ($validation -notmatch '(?ms)^\s{2}push:\s*\r?\n\s{4}branches:\s*\r?\n\s{6}- main' -or
    $validation -notmatch 'run: ./tools/test-refresh-contracts\.ps1' -or
    $contractRunner -notmatch "'test-new-set-readiness\.ps1'") {
    throw 'Code changes must retain the full new-set regression gate on PRs and main pushes.'
}
if ($watchdog -notmatch "(?m)^\s{4}if: github.event_name != 'workflow_run' \|\| github.event.workflow_run.conclusion != 'success'" -or
    $watchdog -notmatch "needs.inspect.outputs.publish_required == 'true' && needs.repair-publication.result == 'success'" -or
    $watchdog -notmatch "\(needs.inspect.outputs.publish_required == 'true' && needs.verify-repair.result != 'success'\)") {
    throw 'Successful refreshes and no-op watchdog checks must not launch redundant verification jobs.'
}

$previousOffset = -1
foreach ($phase in @('id: refresh','id: activate_catalog_first','id: compatibility','name: Validate complete site',
        'name: Commit validated history only when changed','name: Verify publication matches the committed checkout',
        'id: reconcile','name: Upload Pages artifact')) {
    $phaseOffset = $refresh.IndexOf($phase, [StringComparison]::Ordinal)
    if ($phaseOffset -le $previousOffset) { throw "Catalog-first activation bypassed a workflow gate: $phase" }
    $previousOffset = $phaseOffset
}
if ($refresh -match 'write-data-quality-status\.ps1' -or
    $refresh -notmatch "Test-Path -LiteralPath 'site/data-quality\.json' -PathType Leaf" -or
    $refresh -notmatch 'git status --porcelain=v1 --untracked-files=all -- site source/current') {
    throw 'A no-change run must keep bundle quality unchanged and reject uncommitted publication or source files.'
}
if ($refresh -notmatch "(?m)^\s{8}if: success\(\) && steps\.refresh\.outputs\.result == 'CATALOG_FIRST_STAGED'" -or
    $refresh -notmatch "(?m)^\s{8}if: success\(\) && \(steps\.refresh\.outputs\.changed == 'true' \|\| steps\.activate_catalog_first\.outputs\.changed == 'true'\)" -or
    $refresh -match "(?m)^\s{8}if: .*outputs\.result == 'SOURCE_NOT_READY'") {
    throw 'Only a prepared, validated checkout may commit; a source-not-ready run is not verified.'
}

Write-Output 'Workflow concurrency/preflight policy passed: publication lock, change-time fixture tests, bounded watchdog jobs.'
