param(
    [Parameter(Mandatory)][string]$SetId,
    [Parameter(Mandatory)][string]$Patch,
    [Parameter(Mandatory)][string]$DataDragonVersion,
    [Parameter(Mandatory)][string]$SetNameJa,
    [Parameter(Mandatory)][string]$SetNameEn,
    [string]$ResumeCandidateDirectory,
    [string]$ReuseVerifiedImagesFrom,
    [string]$ReuseVerifiedSiteImagesFrom,
    [ValidateRange(1,6)][int]$ImageParallelism = 4,
    [switch]$IndependentRoster,
    [switch]$DownloadImages
)

# Build a local, non-promotable catalog-only candidate. Never writes source/current or site.
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
. (Join-Path $PSScriptRoot 'patch-detection-policy.ps1')
. (Join-Path $PSScriptRoot 'reference-table-contract.ps1')
. (Join-Path $PSScriptRoot 'riot-opening-encounter-reference.ps1')
. (Join-Path $PSScriptRoot 'published-data-contract.ps1')
. (Join-Path $PSScriptRoot 'riot-published-image-reuse.ps1')
Assert-TftSetPatchAlignment -SetId $SetId -Patch $Patch
$setNumber = [int]($SetId -replace '^TFTSet', '')
if ($setNumber -lt 19 -or $DataDragonVersion -notmatch '^\d+\.\d+\.\d+$') { throw 'Unsupported Riot export contract' }
if (-not $IndependentRoster -and -not (Test-TftRiotDataDragonPin -SetId $SetId -Patch $Patch -Pin $DataDragonVersion)) {
    throw 'Data Dragon does not identify the selected TFT patch; no unproven fallback is allowed.'
}
if ($ReuseVerifiedSiteImagesFrom -and (-not $DownloadImages -or $ResumeCandidateDirectory -or $ReuseVerifiedImagesFrom)) {
    throw 'Site image reuse requires a new candidate and cannot be combined with candidate reuse.'
}

$root = Split-Path -Parent $PSScriptRoot
$base = "https://ddragon.leagueoflegends.com/cdn/$DataDragonVersion"
$patchUrl = "https://teamfighttactics.leagueoflegends.com/ja-jp/news/game-updates/teamfight-tactics-patch-$($Patch.Replace('.', '-'))/"
$policyUrl = 'https://developer.riotgames.com/docs/tft'
$seenSources = [ordered]@{}
$images = [ordered]@{}

function Get-TftRiotSource([string]$Url) {
    $response = Invoke-WebRequest -Uri $Url -UseBasicParsing -TimeoutSec 25
    $text = [string]$response.Content
    if (-not $text -or $text.Length -gt 8000000) { throw "Unexpected source content: $Url" }
    $hash = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($text))).ToLowerInvariant()
    $updatedAt = ''
    if ($response.Headers['Last-Modified']) {
        $updatedAt = [DateTimeOffset]::Parse([string]@($response.Headers['Last-Modified'])[0], [Globalization.CultureInfo]::InvariantCulture).UtcDateTime.ToString('o')
    }
    $seenSources[$Url] = [ordered]@{ sha256OfUtf8Text=$hash; fetchedAtUtc=[DateTime]::UtcNow.ToString('o'); sourceUpdatedAt=$updatedAt }
    return $text
}

if ($IndependentRoster) {
    $realmUrl = 'https://ddragon.leagueoflegends.com/realms/jp.json'
    $versionsUrl = 'https://ddragon.leagueoflegends.com/api/versions.json'
    $realm = (Get-TftRiotSource $realmUrl) | ConvertFrom-Json
    $versions = (Get-TftRiotSource $versionsUrl) | ConvertFrom-Json
    if ((Get-TftVerifiedRosterPin $realm $versions) -cne $DataDragonVersion) { throw 'RIOT_ROSTER_PIN_CHANGED' }
    $seenSources[$realmUrl]['nativeClaims'] = @{ v=$realm.v; dd=$realm.dd; l=$realm.l; cdn=$realm.cdn }
    $seenSources[$versionsUrl]['nativeClaims'] = @{ listedVersion=$DataDragonVersion }
}
$patchDocument = Get-TftRiotSource $patchUrl
if ($patchDocument -notmatch ('teamfight-tactics-patch-' + [regex]::Escape($Patch.Replace('.', '-')))) { throw 'Official patch evidence missing' }
$modes = (Get-TftRiotSource "$base/data/ja_JP/tft-stage-round-data.json") | ConvertFrom-Json -AsHashtable
if ($modes.version -cne $DataDragonVersion -or -not $modes.data.Contains("Standard$setNumber")) {
    throw 'Official release does not contain the current standard set.'
}
$documents = @{}
foreach ($kind in @('champion','trait','item','augments','unlockable')) {
    $pair = @{}
    foreach ($lang in @('ja_JP','en_US')) {
        $data = (Get-TftRiotSource "$base/data/$lang/tft-$kind.json") | ConvertFrom-Json -AsHashtable
        if ($data.version -cne $DataDragonVersion -or -not $data.data -or -not $data.data.Count) { throw "Invalid official $kind/$lang export" }
        $pair[$lang] = $data.data
    }
    if (@(Compare-Object @($pair.ja_JP.Keys) @($pair.en_US.Keys) -CaseSensitive).Count) {
        throw "Riot localized identities do not match: $kind"
    }
    $documents[$kind] = $pair
}

function Get-TftRiotImage($Image, [string]$Group, [string]$Field) {
    if ($Image.group -cne $Group -or [string]$Image[$Field] -notmatch '^[a-zA-Z0-9_.()+-]+\.png$') {
        throw "Invalid declared official asset: $Group/$($Image[$Field])"
    }
    $url = "$base/img/$Group/$([Uri]::EscapeDataString([string]$Image[$Field]))"
    $key = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($url))).ToLowerInvariant()
    $relative = "tft/images/$key.png"
    $images[$relative] = $url
    return $relative
}

function Get-OfficialDescription($Value) {
    $value = [string]$Value -replace '(?i)<br\s*/?>', "`n" -replace '<[^>]+>', ''
    if ($value -match '@[^@]+@|%i:|\{\{|\bNaN\b|\bInfinity\b|\uFFFD') { return '' }
    return [Net.WebUtility]::HtmlDecode($value).Trim()
}

$ids = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
$catalogGroups = [ordered]@{}
foreach ($mapping in @(@('champion','champions','tft-champion','icon'), @('trait','traits','tft-trait','full'),
                      @('item','items','tft-item','full'), @('augments','augments','tft-augment','full'))) {
    $kind, $group, $assetGroup, $imageField = $mapping
    $pair = $documents[$kind]
    $rows = foreach ($id in $pair.ja_JP.Keys) {
        $ja = $pair.ja_JP[$id]; $en = $pair.en_US[$id]
        if ($id -cne $ja.id -or $id -cne $en.id -or -not $ja.name -or -not $en.name -or -not $ids.Add($id)) {
            throw "Invalid or duplicate official ID: $id"
        }
        $row = [ordered]@{ id=$id; nameJa=$ja.name; nameEn=$en.name; searchKeywords="$($ja.name) $($en.name) $id"
            image=(Get-TftRiotImage $ja.image $assetGroup $imageField) }
        switch ($kind) {
            'champion' {
                if ([int]$ja.cost -lt 1 -or [int]$ja.cost -ne [int]$en.cost) { throw "Invalid cost: $id" }
                $row.cost = [int]$ja.cost; $row.traits = @(); $row.stats = [ordered]@{}; $row.mana = [ordered]@{}
                $row.ability = [ordered]@{ descriptionJa=''; icon='' }
                if ($documents.unlockable.ja_JP.Contains($id)) { $row.unlockCondition = $documents.unlockable.ja_JP[$id] }
            }
            'trait' { $row.descriptionJa = ''; $row.activationLevels = @(); $row.championIds = @() }
            'item' {
                $row.descriptionJa = ''; $row.recipe = @(); $row.stats = [ordered]@{}
                $row.restrictions = [ordered]@{ composition=@(); incompatibleTraits=@() }
            }
            'augments' {
                $row.descriptionJa = Get-OfficialDescription $ja.description
                foreach ($field in @('associatedTraits','associatedChampionIds','associatedItemIds')) { $row[$field] = @() }
            }
        }
        [pscustomobject]$row
    }
    $catalogGroups[$group] = @($rows)
}
if (@($documents.unlockable.ja_JP.Keys | Where-Object { -not $documents.champion.ja_JP.Contains($_) }).Count) {
    throw 'Official unlock condition has no matching unit ID.'
}

$unlockUrl = "$base/data/ja_JP/tft-unlockable.json"
$unlockRows = @(
    foreach ($unit in @($catalogGroups.champions | Sort-Object cost, nameJa, id)) {
        if (-not $documents.unlockable.ja_JP.Contains($unit.id)) { continue }
        $unlock = $documents.unlockable.ja_JP[$unit.id]
        $conditions = @($unlock.conditions | ForEach-Object { Get-OfficialDescription $_.description })
        if (-not $conditions.Count -or $conditions -contains '') { throw "Unresolved official unlock condition: $($unit.id)" }
        $level = if ([int]$unlock.requiredPlayerLevel -gt 0) { [string]$unlock.requiredPlayerLevel } else { '指定なし' }
        # Preserve the source order of conditions; do not infer OR/AND or a sibling unit.
        [ordered]@{ id=$unit.id; cells=@("$($unit.nameJa)（$($unit.cost)コスト）", $level, ($conditions -join "`n")) }
    }
)
$referenceTables = @(
    if ($unlockRows.Count -and $seenSources[$unlockUrl].sourceUpdatedAt) {
        [ordered]@{ id='riot-unit-unlocks'; title='ユニット解除条件'; setId=$SetId; patch=$Patch; state='READY'
            columns=@('ユニット','必要Lv','解除条件'); rows=$unlockRows; sourceName='Riot Data Dragon'
            sourceUpdatedAt=$seenSources[$unlockUrl].sourceUpdatedAt; note='必要Lvは公式データに指定がある場合のみ表示します。' }
    }
    Get-RiotOpeningEncounterReference -RepositoryRoot $root -SetId $SetId -Patch $Patch -Version $DataDragonVersion -GetOfficialSource { param($Url) Get-TftRiotSource $Url }
)

$utc = [DateTime]::UtcNow
$candidateRoot = Join-Path $root 'build/riot-catalog-candidates'
$prefix = $SetId.ToLowerInvariant() + '-' + $Patch + '-'
$output = Join-Path $candidateRoot ($prefix + $utc.ToString('yyyyMMddTHHmmssfffZ'))
if ($ResumeCandidateDirectory) {
    $resume = Get-Item -LiteralPath $ResumeCandidateDirectory
    if (-not $DownloadImages -or -not $resume.PSIsContainer -or
        $resume.Parent.FullName -cne [IO.Path]::GetFullPath($candidateRoot) -or
        -not $resume.Name.StartsWith($prefix, [StringComparison]::Ordinal) -or
        (Test-Path -LiteralPath (Join-Path $resume.FullName 'candidate-report.json'))) {
        throw 'Resume requires an unfinished candidate for the same set and patch.'
    }
    $output = $resume.FullName
}
$assetRoot = Join-Path $output 'tft/images'
if ($ReuseVerifiedImagesFrom) {
    if (-not $DownloadImages -or $ResumeCandidateDirectory) { throw 'Reuse requires a new candidate with image verification enabled.' }
    $reuseSource = (Get-Item -LiteralPath $ReuseVerifiedImagesFrom).FullName
    if (-not $reuseSource.StartsWith($candidateRoot + [IO.Path]::DirectorySeparatorChar, [StringComparison]::OrdinalIgnoreCase)) {
        throw 'Image reuse requires a verified candidate inside the isolated build area.'
    }
    & (Join-Path $PSScriptRoot 'test-riot-catalog-candidate.ps1') -CandidateDirectory $reuseSource
    $reuseReport = Get-Content -Raw -LiteralPath (Join-Path $reuseSource 'candidate-report.json') | ConvertFrom-Json
    if ($reuseReport.setId -cne $SetId -or $reuseReport.patch -cne $Patch -or $reuseReport.dataDragonVersion -cne $DataDragonVersion) {
        throw 'Image reuse must match the same official export identity.'
    }
}
New-Item -ItemType Directory -Path $assetRoot -Force | Out-Null
if ($ReuseVerifiedImagesFrom) {
    foreach ($entry in $reuseReport.imageDownloads) {
        if ($images.Contains($entry.path) -and $images[$entry.path] -ceq $entry.source) {
            Copy-Item -LiteralPath (Join-Path $reuseSource $entry.path) -Destination (Join-Path $output $entry.path)
        }
    }
}
$siteImageCache = if ($ReuseVerifiedSiteImagesFrom) {
    Get-TftPublishedRiotImageCache -SiteDirectory $ReuseVerifiedSiteImagesFrom -SetId $SetId -Patch $Patch `
        -Version $DataDragonVersion -CurrentSources $seenSources -IndependentRoster:$IndependentRoster -CurrentGroups $catalogGroups
} else { [Collections.Generic.Dictionary[string,object]]::new([StringComparer]::Ordinal) }
if ($ReuseVerifiedSiteImagesFrom) { Write-Output "Riot image cache: $($siteImageCache.Count) verified paths for $($images.Count) images" }
$files = if ($DownloadImages) {
    @($images.GetEnumerator() | ForEach-Object -ThrottleLimit $ImageParallelism -Parallel {
        $request = $_
        $dst = Join-Path $using:output ([string]$request.Key)
        $origin = 'RIOT_CDN'
        $data = $null
        if (Test-Path -LiteralPath $dst -PathType Leaf) {
            $data = [IO.File]::ReadAllBytes($dst)
            $origin = 'LOCAL_CANDIDATE'
        } elseif (($using:siteImageCache).ContainsKey([string]$request.Key)) {
            $blob = ($using:siteImageCache)[[string]$request.Key]
            try {
                $asset = Get-Item -LiteralPath $blob.path -ErrorAction Stop
                if (-not $asset.PSIsContainer -and -not $asset.Attributes.HasFlag([IO.FileAttributes]::ReparsePoint) -and $asset.Length -eq $blob.bytes) {
                    $cached = [IO.File]::ReadAllBytes($asset.FullName)
                    if ($cached.Length -eq $blob.bytes -and
                        [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($cached)).ToLowerInvariant() -ceq $blob.sha256 -and
                        [Convert]::ToHexString($cached[0..7]) -ceq '89504E470D0A1A0A') {
                        $data = $cached
                        $origin = 'VERIFIED_SITE_BLOB'
                    }
                }
            } catch { } # Missing or unreadable cache entry; use current official source below.
        }
        if ($null -eq $data) {
            try {
                $response = Invoke-WebRequest -Uri ([string]$request.Value) -UseBasicParsing -TimeoutSec 30
            } catch {
                $httpResponse = $_.Exception.Response
                if ($httpResponse -and [int]$httpResponse.StatusCode -notin @(502,503,504)) { throw }
                Start-Sleep -Milliseconds 400
                $response = Invoke-WebRequest -Uri ([string]$request.Value) -UseBasicParsing -TimeoutSec 30
            }
            $data = [byte[]]$response.Content
        }
        if ($data.Length -lt 8 -or $data.Length -gt 4000000 -or [Convert]::ToHexString($data[0..7]) -cne '89504E470D0A1A0A') {
            throw "Not a valid Riot PNG: $($request.Value)"
        }
        if ($origin -cne 'LOCAL_CANDIDATE') { [IO.File]::WriteAllBytes($dst, $data) }
        [pscustomobject]@{ path=$request.Key; source=$request.Value; size=$data.Length; origin=$origin
            sha256=[Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($data)).ToLowerInvariant() }
    })
} else { @() }
if ($DownloadImages -and $files.Count -ne $images.Count) { throw 'Not every official image was downloaded.' }

$schema = [ordered]@{
    schemaVersion=1; fetchedAtUtc=$utc.ToString('o')
    set=[ordered]@{ id=$SetId; number=$setNumber; nameJa=$SetNameJa; nameEn=$SetNameEn; tftPatch=$Patch; dataDragonVersion=$DataDragonVersion }
    sources=[ordered]@{ riotPatch=$patchUrl; riotTftPolicy=$policyUrl; riotDataDragonJa="$base/data/ja_JP/"; riotDataDragonEn="$base/data/en_US/"
        communityDragonJa=''; communityDragonEn='' }
    sourceUniverse=[ordered]@{ evidenceKind='RIOT_DATA_DRAGON_CURRENT_SET'; setId=$SetId
        championIds=@($catalogGroups.champions.id); traitIds=@($catalogGroups.traits.id)
        itemIds=@($catalogGroups.items.id); augmentIds=@($catalogGroups.augments.id) }
    champions=$catalogGroups.champions; traits=$catalogGroups.traits; items=$catalogGroups.items; augments=$catalogGroups.augments
    systemData=[ordered]@{ referenceTables=$referenceTables }
}
$report = [ordered]@{
    publishable=$false; state='RIOT_BASE_CATALOG_CANDIDATE'; setId=$SetId; patch=$Patch
    dataDragonVersion=$DataDragonVersion; verifiedMode="Standard$setNumber"; sources=$seenSources
    detailsMissing=@('champion-abilities-stats-and-traits','trait-effects','item-effects-and-recipes','augment-rarity','compositions')
    counts=[ordered]@{ champions=$schema.champions.Count; traits=$schema.traits.Count; items=$schema.items.Count
        augments=$schema.augments.Count; unlockables=$documents.unlockable.ja_JP.Count; images=@($files).Count }
    imageTransfers=[ordered]@{
        downloaded=@($files | Where-Object origin -CEQ 'RIOT_CDN').Count
        reusedFromSite=@($files | Where-Object origin -CEQ 'VERIFIED_SITE_BLOB').Count
        reusedFromCandidate=@($files | Where-Object origin -CEQ 'LOCAL_CANDIDATE').Count
    }
    imageDownloads=@($files)
}
[IO.File]::WriteAllText((Join-Path $output 'tft/tft_catalog.json'), ($schema | ConvertTo-Json -Depth 26 -Compress))
[IO.File]::WriteAllText((Join-Path $output 'candidate-report.json'), ($report | ConvertTo-Json -Depth 8))
Write-Output "Riot images: downloaded=$($report.imageTransfers.downloaded) reused-site=$($report.imageTransfers.reusedFromSite) reused-candidate=$($report.imageTransfers.reusedFromCandidate)"
Write-Output $output
