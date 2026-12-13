param(
    [switch]$Force,
    [string]$SiteDirectory = "site",
    [switch]$StageCatalogFirstFallback,
    [string]$CatalogFirstRehearsalBaselineSite,
    [string]$ReuseRiotCandidateDirectory
)

$ErrorActionPreference = "Stop"
Set-StrictMode -Version Latest

$userAgent = "TFT-Mobile-Overlay-Data/1.0 source-readiness-gate"
$root = Split-Path -Parent $PSScriptRoot
. (Join-Path $PSScriptRoot 'patch-detection-policy.ps1')
. (Join-Path $PSScriptRoot 'published-data-contract.ps1')
. (Join-Path $PSScriptRoot 'catalog-first-handoff.ps1')
if ($StageCatalogFirstFallback -and $CatalogFirstRehearsalBaselineSite) { throw 'Choose staging or rehearsal, not both.' }
if ($ReuseRiotCandidateDirectory -and -not $CatalogFirstRehearsalBaselineSite) {
    throw 'Riot candidate reuse is only available in isolated rehearsal mode.'
}

function Set-ActionOutput([string]$Name, [string]$Value) {
    if ($env:GITHUB_OUTPUT) { Add-Content -LiteralPath $env:GITHUB_OUTPUT -Value "$Name=$Value" -Encoding UTF8 }
}

function Get-WebText([string]$Url) {
    # Native file output is rewound between curl retries; piped stdout is not.
    $responsePath = [IO.Path]::GetTempFileName()
    try {
        & curl.exe -L --fail --silent --show-error --retry 2 --retry-delay 5 --retry-all-errors --max-time 120 -A $userAgent --output $responsePath $Url
        if ($LASTEXITCODE -ne 0) { throw "Request failed ($LASTEXITCODE): $Url" }
        return [IO.File]::ReadAllText($responsePath, [Text.Encoding]::UTF8)
    } finally {
        Remove-Item -LiteralPath $responsePath -Force -ErrorAction SilentlyContinue
    }
}

function Get-ObjectPropertyValue {
    param(
        [AllowNull()][object]$Object,
        [Parameter(Mandatory = $true)][string]$Name
    )
    if ($null -eq $Object) { return $null }
    $property = $Object.PSObject.Properties[$Name]
    if ($property) { return $property.Value }
    return $null
}

function Get-CollectionCount {
    param(
        [AllowNull()][object]$Object,
        [Parameter(Mandatory = $true)][string]$Name
    )
    return @((Get-ObjectPropertyValue -Object $Object -Name $Name)).Count
}

function Stop-AsSourceNotReady {
    param(
        [Parameter(Mandatory = $true)][string]$SetId,
        [Parameter(Mandatory = $true)][string]$Revision,
        [Parameter(Mandatory = $true)][string]$Reason,
        [switch]$RiotOnlyCatalog
    )
    Set-ActionOutput "changed" "false"
    Set-ActionOutput "published" "false"
    Set-ActionOutput "result" "SOURCE_NOT_READY"
    Set-ActionOutput "detected_set" $SetId
    Set-ActionOutput "detected_revision" $Revision
    if ($CatalogFirstRehearsalBaselineSite) {
        Write-Output "Primary source not ready: $Reason. Trying the isolated official catalog and live rank lane."
        & (Join-Path $PSScriptRoot 'rehearse-guarded-catalog-refresh.ps1') -SetId $SetId -Revision $Revision `
            -VerifiedBaselineSite $CatalogFirstRehearsalBaselineSite -ReuseCandidateDirectory $ReuseRiotCandidateDirectory -RiotOnlyCatalog:$RiotOnlyCatalog
        Set-ActionOutput "result" "CATALOG_FIRST_REHEARSED"
        exit 0
    }
    if ($StageCatalogFirstFallback -and $SetId -cmatch '^TFTSet[0-9]+$' -and [int]$SetId.Substring(6) -ge 19) {
        $baseline = if ([IO.Path]::IsPathRooted($SiteDirectory)) { $SiteDirectory } else { Join-Path $root $SiteDirectory }
        $baseline = (Get-Item -LiteralPath $baseline).FullName
        $stable = Get-TftPublishedDataInputs $baseline -Pointer Stable
        Assert-TftSetPatchAlignment $stable.version.setId $stable.version.patch
        if ([int]$stable.version.setNumber -le [int]$SetId.Substring(6)) {
            Write-Output "Primary source not ready: $Reason. Staging a separate official catalog and live ranks."
            $build = @(& (Join-Path $PSScriptRoot 'rehearse-guarded-catalog-refresh.ps1') -SetId $SetId -Revision $Revision `
                -VerifiedBaselineSite $baseline -ReadWorkspaceSite -RiotOnlyCatalog:$RiotOnlyCatalog)
            $build | Write-Output
            $state = @($build | Where-Object { $_ -clike 'CATALOG_FIRST_REHEARSAL_RESULT=*' })
            $site = @($build | Where-Object { $_ -clike 'CATALOG_FIRST_REHEARSAL_SITE=*' })
            if ($state.Count -ne 1 -or $site.Count -ne 1) { throw 'CATALOG_FIRST_HANDOFF_OUTPUT_MISSING' }
            if ($state[0] -cin @('CATALOG_FIRST_REHEARSAL_RESULT=KEEP_STABLE','CATALOG_FIRST_REHEARSAL_RESULT=KEEP_RANKED','CATALOG_FIRST_REHEARSAL_RESULT=KEEP_VERIFIED')) {
                # Preserve the current publication, but do not claim that the
                # complete sources (or the retained ranked preview) were refreshed.
                exit 0
            }
            if ($state[0] -ceq 'CATALOG_FIRST_REHEARSAL_RESULT=NO_CHANGE') {
                $prior = Get-TftPublishedDataInputs $baseline
                if ($site[0].Substring('CATALOG_FIRST_REHEARSAL_SITE='.Length) -ine $baseline -or
                    $prior.version.setId -cne $SetId -or [string]$prior.version.revision -cne $Revision -or
                    $prior.version.releaseState -cne 'PARTIAL' -or $prior.version.validationStatus -cne 'PARTIAL_PASS' -or
                    $prior.snapshot.sourceProfile -cne 'RIOT_DATA_DRAGON_CATALOG_FIRST_V1') { throw 'CATALOG_FIRST_NO_CHANGE_IDENTITY' }
                Set-ActionOutput "detected_version" $prior.version.id
                Set-ActionOutput "detected_patch" $prior.version.patch
                Set-ActionOutput "detected_kind" $prior.version.updateKind
                Set-ActionOutput "result" "CATALOG_FIRST_NO_CHANGE"
                exit 0
            }
            if ($state[0] -cne 'CATALOG_FIRST_REHEARSAL_RESULT=STAGED') { throw 'CATALOG_FIRST_HANDOFF_UNEXPECTED_RESULT' }
            $verified = Get-TftCatalogFirstHandoff -RepositoryRoot $root -SiteDirectory $site[0].Substring('CATALOG_FIRST_REHEARSAL_SITE='.Length) `
                -BaselineSite $baseline -ExpectedSetId $SetId -ExpectedRevision $Revision
            Set-ActionOutput "catalog_first_site" $verified.site
            Set-ActionOutput "catalog_first_source" $verified.source
            Set-ActionOutput "detected_version" $verified.versionId
            Set-ActionOutput "detected_patch" $verified.patch
            Set-ActionOutput "detected_kind" $verified.updateKind
            Set-ActionOutput "result" "CATALOG_FIRST_STAGED"
            Write-Output "Verified staged candidate $($verified.versionId); production files are unchanged."
            exit 0
        }
    }
    Write-Warning "Source not ready for $SetId ($Revision): $Reason. Keeping the last-known-good publication; the next scheduled run will retry."
    exit 0
}

$cluster = $null
try {
    $clusterResponse = Get-WebText 'https://api-hc.metatft.com/tft-comps-api/latest_cluster_info' | ConvertFrom-Json
    $cluster = Get-ObjectPropertyValue $clusterResponse 'cluster_info'
} catch {
    if (-not ($StageCatalogFirstFallback -or $CatalogFirstRehearsalBaselineSite)) { throw }
    Write-Warning 'MetaTFT cluster lookup was unavailable; only independently verified Riot data may be considered.'
}
$reportedSet = [string](Get-ObjectPropertyValue $cluster 'tft_set')
$reportedRevision = [string](Get-ObjectPropertyValue $cluster 'cluster_id')
$clusterReady = $reportedRevision -cmatch '^[1-9][0-9]*$' -and $reportedSet -cmatch '^TFTSet[0-9]+$' -and
    [string](Get-ObjectPropertyValue $cluster 'state') -ceq 'published' -and
    (Get-ObjectPropertyValue $cluster 'is_failed') -is [bool] -and -not (Get-ObjectPropertyValue $cluster 'is_failed') -and
    (Get-ObjectPropertyValue $cluster 'is_deleted') -is [bool] -and -not (Get-ObjectPropertyValue $cluster 'is_deleted')
if ($StageCatalogFirstFallback -or $CatalogFirstRehearsalBaselineSite) {
    $officialPatch = ''
    try {
        $officialPatch = Resolve-LatestTftPatch -Documents @((Get-WebText 'https://teamfighttactics.leagueoflegends.com/ja-jp/news/tags/patch-notes/'))
    } catch {
        if (-not $clusterReady) { throw 'No verified MetaTFT cluster or Riot patch authority. Keeping the existing release.' }
        Write-Warning 'Early Riot patch check was unavailable; the normal pipeline still performs its own identity checks.'
    }
    $officialSet = Get-TftRiotCatalogOnlySet $officialPatch $(if ($clusterReady) { $reportedSet } else { '' })
    if ($officialSet) {
        Stop-AsSourceNotReady -SetId $officialSet -Revision '0' -Reason 'a current published MetaTFT cluster is not yet available' -RiotOnlyCatalog
    }
}
if (-not $clusterReady) { throw 'Published cluster metadata is incomplete or unsafe' }
$setId = $reportedSet
$revision = $reportedRevision

try {
    $ja = Get-WebText 'https://raw.communitydragon.org/latest/cdragon/tft/ja_jp.json' | ConvertFrom-Json
    $en = Get-WebText 'https://raw.communitydragon.org/latest/cdragon/tft/en_us.json' | ConvertFrom-Json
} catch {
    if (-not ($StageCatalogFirstFallback -or $CatalogFirstRehearsalBaselineSite)) { throw }
    Stop-AsSourceNotReady -SetId $setId -Revision $revision -Reason 'localized CommunityDragon source could not be read'
}
$setJa = @($ja.setData | Where-Object { [string]$_.mutator -eq $setId }) | Select-Object -First 1
$setEn = @($en.setData | Where-Object { [string]$_.mutator -eq $setId }) | Select-Object -First 1
if (-not $setJa -or -not $setEn) {
    Stop-AsSourceNotReady -SetId $setId -Revision $revision -Reason 'localized CommunityDragon set data is not present yet'
}

$setNumberValue = Get-ObjectPropertyValue -Object $setJa -Name 'number'
$setNumber = if ($setNumberValue) { [int]$setNumberValue } else { [int]($setId -replace '\D','') }
# This early readiness probe is a conservative floor, not the playable roster.
# Actual higher-cost membership is checked with the live shop lookup in the generator.
$derivedPlayable = @(
    @((Get-ObjectPropertyValue -Object $setJa -Name 'champions')) | Where-Object {
        $cost = Get-ObjectPropertyValue -Object $_ -Name 'cost'
        $name = Get-ObjectPropertyValue -Object $_ -Name 'name'
        $traits = Get-ObjectPropertyValue -Object $_ -Name 'traits'
        $null -ne $cost -and [int]$cost -ge 1 -and [int]$cost -le 5 -and $name -and @($traits | Where-Object { $_ }).Count -gt 0
    }
)
$jaTraitCount = Get-CollectionCount -Object $setJa -Name 'traits'
$enTraitCount = Get-CollectionCount -Object $setEn -Name 'traits'
$jaItemCount = Get-CollectionCount -Object $setJa -Name 'items'
$jaAugmentCount = Get-CollectionCount -Object $setJa -Name 'augments'

if ($jaTraitCount -lt 20 -or $enTraitCount -lt 20) {
    Stop-AsSourceNotReady -SetId $setId -Revision $revision -Reason "trait catalog is still partial (ja=$jaTraitCount, en=$enTraitCount)"
}
if ($jaItemCount -lt 10) {
    Stop-AsSourceNotReady -SetId $setId -Revision $revision -Reason "set item catalog is still partial (count=$jaItemCount)"
}
if ($jaAugmentCount -lt 20) {
    Stop-AsSourceNotReady -SetId $setId -Revision $revision -Reason "augment catalog is still partial (count=$jaAugmentCount)"
}

if ($derivedPlayable.Count -lt 40) {
    Write-Warning "Derived CommunityDragon champion block is incomplete for $setId ($($derivedPlayable.Count) playable). The catalog generator will use its source-backed raw LIVE fallback."
} else {
    Write-Output "CommunityDragon source readiness passed: Set=$setId Champions=$($derivedPlayable.Count) Traits=$jaTraitCount/$enTraitCount Items=$jaItemCount Augments=$jaAugmentCount"
}

$arguments = @{ SiteDirectory = $SiteDirectory }
if ($CatalogFirstRehearsalBaselineSite) {
    Write-Output 'CATALOG_FIRST_REHEARSAL_RESULT=PRIMARY_SOURCE_READY'
    return
}
if ($Force) { $arguments.Force = $true }
try {
    & (Join-Path $PSScriptRoot 'refresh-live-data.ps1') @arguments
} catch {
    # These lookups are rejected at resolve-set, before the standard path
    # can publish. Never catch/replace validation or publication failures.
    if (-not $StageCatalogFirstFallback -or
        $_.Exception.Message -cnotmatch '^(PBE_LOOKUP_REJECTED|LOOKUP_(IDENTITY_MISSING|SET_MISMATCH|LIVE_RELEASE_UNVERIFIED|PATCH_MISMATCH))(?::|$)') { throw }
    Stop-AsSourceNotReady -SetId $setId -Revision $revision -Reason 'the localized MetaTFT lookup did not prove a current LIVE release'
}
