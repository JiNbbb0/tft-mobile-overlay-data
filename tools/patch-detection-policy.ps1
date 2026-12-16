Set-StrictMode -Version Latest

function Get-TftPatchCandidates {
    param([Parameter(Mandatory = $true)][string]$Document)

    $patterns = @(
        'teamfight-tactics-patch[-\s]+(?<major>[0-9]+)[.-](?<minor>[0-9]+)',
        'Teamfight\s+Tactics\s+patch\s+(?<major>[0-9]+)\.(?<minor>[0-9]+)',
        'パッチ\s*(?<major>[0-9]+)\.(?<minor>[0-9]+)'
    )
    $found = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($pattern in $patterns) {
        foreach ($match in [regex]::Matches($Document, $pattern, [Text.RegularExpressions.RegexOptions]::IgnoreCase)) {
            $major = [int]$match.Groups['major'].Value
            $minor = [int]$match.Groups['minor'].Value
            if ($major -le 0 -or $minor -lt 0) { continue }
            $value = "$major.$minor"
            if (-not $found.ContainsKey($value)) {
                $found[$value] = [pscustomobject][ordered]@{ value = $value; major = $major; minor = $minor }
            }
        }
    }
    return @($found.Values)
}

function Resolve-LatestTftPatch {
    param([Parameter(Mandatory = $true)][AllowEmptyCollection()][string[]]$Documents)

    $candidates = @($Documents | ForEach-Object { Get-TftPatchCandidates -Document $_ })
    if ($candidates.Count -eq 0) { throw 'No TFT patch identifier was found in the official patch-note documents.' }
    return [string]($candidates | Sort-Object major, minor -Descending | Select-Object -First 1).value
}

function Assert-TftSetPatchAlignment {
    param([Parameter(Mandatory)][string]$SetId, [Parameter(Mandatory)][string]$Patch)

    # The current TFT patch scheme uses the set number as its major version.
    # Historical League-of-Legends patch numbers must remain readable as LKG.
    if ($SetId -notmatch '^TFTSet(?<set>[0-9]+)$') { throw "INVALID_TFT_SET: $SetId" }
    $setNumber = [int]$Matches.set
    if ($Patch -notmatch '^(?<major>[0-9]+)\.[0-9]+(?:[a-z]|\.[0-9]+)?$') { throw "INVALID_TFT_PATCH: $Patch" }
    $patchMajor = [int]$Matches.major
    if (($setNumber -ge 18 -or $patchMajor -ge 18) -and $patchMajor -ne $setNumber) {
        throw "SET_PATCH_MISMATCH: detected $SetId but Riot reports $Patch. Preserve the previous publication."
    }
}

# Same ordering as the Android client. Trust only parsed release identifiers.
function Compare-TftReleaseChronology([string]$LeftSet, [string]$LeftPatch, [string]$RightSet, [string]$RightPatch) {
    Assert-TftSetPatchAlignment $LeftSet $LeftPatch
    Assert-TftSetPatchAlignment $RightSet $RightPatch
    $setOrder = ([int]$LeftSet.Substring(6)).CompareTo([int]$RightSet.Substring(6))
    if ($setOrder -ne 0) { return $setOrder }
    $pattern = '^(?<major>[0-9]+)\.(?<minor>[0-9]+)(?:\.(?<build>[0-9]+)|(?<suffix>[a-z]))?$'
    $left = [regex]::Match($LeftPatch,$pattern,[Text.RegularExpressions.RegexOptions]::IgnoreCase)
    $right = [regex]::Match($RightPatch,$pattern,[Text.RegularExpressions.RegexOptions]::IgnoreCase)
    if (-not $left.Success -or -not $right.Success) { throw 'INVALID_TFT_RELEASE_ORDER' }
    foreach ($part in @('major','minor','build')) {
        $partOrder = ([int]$left.Groups[$part].Value).CompareTo([int]$right.Groups[$part].Value)
        if ($partOrder -ne 0) { return $partOrder }
    }
    return [string]::CompareOrdinal($left.Groups['suffix'].Value.ToLowerInvariant(),$right.Groups['suffix'].Value.ToLowerInvariant())
}

function Get-TftRiotLegacyPins([string]$SetId, [string]$Patch) {
    # Riot documents the first Unreal export under 16.23.1; the Dec 8
    # 16.24.1 export independently reports Standard19. Keep the older pin
    # readable for rollback. Do not infer other League-to-TFT aliases.
    if ($SetId -ceq 'TFTSet19' -and $Patch -ceq '19.1') { '16.24.1'; '16.23.1' }
}

function Test-TftRiotDataDragonPin([string]$SetId, [string]$Patch, [string]$Pin) {
    Assert-TftSetPatchAlignment -SetId $SetId -Patch $Patch
    return ($Pin -match ('^' + [regex]::Escape($Patch) + '\.[0-9]+$') -or
        $Pin -cin @(Get-TftRiotLegacyPins -SetId $SetId -Patch $Patch))
}

function Get-TftRiotCatalogPins([string]$SetId, [string]$Patch, [string[]]$Versions) {
    Assert-TftSetPatchAlignment -SetId $SetId -Patch $Patch
    $native = @($Versions | Where-Object { $_ -match ('^' + [regex]::Escape($Patch) + '\.[0-9]+$') } |
        Sort-Object { [version]$_ } -Descending -Unique)
    return $native + @(Get-TftRiotLegacyPins -SetId $SetId -Patch $Patch)
}

function Get-TftOfficialJpRealmPin([object]$Realm) {
    if ($null -eq $Realm -or @(@('l','cdn','v','dd') | Where-Object { -not $Realm.PSObject.Properties[$_] }).Count -or
        [string]$Realm.l -cne 'ja_JP' -or [string]$Realm.cdn -cne 'https://ddragon.leagueoflegends.com/cdn' -or
        [string]$Realm.v -cnotmatch '^[0-9]+\.[0-9]+\.[0-9]+$' -or [string]$Realm.v -cne [string]$Realm.dd) {
        throw 'RIOT_CATALOG_FIRST_REALM_UNVERIFIED'
    }
    return [string]$Realm.v
}

function Get-TftVerifiedRosterPin([object]$Realm, [string[]]$Versions) {
    # Identifies the current JP export only, never the TFT statistics patch.
    $pin = Get-TftOfficialJpRealmPin $Realm
    if ($pin -cnotin $Versions) { throw 'RIOT_CATALOG_FIRST_REALM_UNLISTED' }
    return $pin
}

function Get-TftRiotCatalogOnlySet([string]$RiotPatch, [string]$VerifiedClusterSet) {
    if ($RiotPatch -cnotmatch '^(?<major>[0-9]+)\.[0-9]+$') { return '' }
    $officialNumber = [int]$Matches.major
    if ($officialNumber -lt 19) { return '' }
    if ($VerifiedClusterSet) {
        if ($VerifiedClusterSet -cnotmatch '^TFTSet(?<number>[0-9]+)$') { throw 'INVALID_TFT_SET' }
        if ([int]$Matches.number -ge $officialNumber) { return '' }
    }
    return "TFTSet$officialNumber"
}

function Assert-TftLookupIsNotPreview {
    param([Parameter(Mandatory)][object]$Lookup)

    $metadata = $Lookup.PSObject.Properties['_metadata']
    if (-not $metadata -or -not $metadata.Value) { throw 'LOOKUP_IDENTITY_MISSING' }
    foreach ($name in @('patch', 'release', 'channel')) {
        $field = $metadata.Value.PSObject.Properties[$name]
        if ($field -and [string]$field.Value -match '(?i)(^|[^a-z])(?:PBE|PREVIEW)([^a-z]|$)') {
            throw "PBE_LOOKUP_REJECTED: response metadata $name identifies a preview export."
        }
    }
}

function Assert-TftLookupMatchesRelease {
    param([Parameter(Mandatory)][object]$Lookup, [Parameter(Mandatory)][string]$SetId, [Parameter(Mandatory)][string]$Patch)
    Assert-TftSetPatchAlignment -SetId $SetId -Patch $Patch
    Assert-TftLookupIsNotPreview -Lookup $Lookup
    $metadata = $Lookup._metadata
    if (-not $metadata.PSObject.Properties['set'] -or [string]$metadata.set -cne $SetId) {
        throw "LOOKUP_SET_MISMATCH: expected $SetId"
    }
    if ([int]$SetId.Substring(6) -lt 19) { return }

    # Unreal lookups include a release pin. For example, a 19.1.0
    # pin can confirm the 19.1 family, not a particular letter hotfix.
    $basePatch = [regex]::Match($Patch, '^\d+\.\d+').Value
    $claims = @()
    $hasLiveChannel = $false
    foreach ($fieldName in @('patch','release','channel')) {
        $field = $metadata.PSObject.Properties[$fieldName]
        if (-not $field) { continue }
        $value = [string]$field.Value
        if ($value -match '(?i)(?:^|[.\-])live(?:$|[.\-])') { $hasLiveChannel = $true }
        if ($fieldName -eq 'patch' -and $value -match '^\d+\.\d+[a-z]?(?:\.\d+)?$') {
            $claims += [regex]::Match($value, '^\d+\.\d+').Value
            if ($value -match '[a-z]$' -and $Patch -match '[a-z]$' -and $value -ne $Patch) {
                throw "LOOKUP_PATCH_MISMATCH: $SetId lookup reports $value, expected $Patch"
            }
        }
        if ($fieldName -eq 'release' -and $value -match '(?i)^rls-(?<base>\d+\.\d+)\.\d+(?:[.\-]|$)') { $claims += $Matches.base }
    }
    if (-not $hasLiveChannel -or -not $claims.Count) { throw "LOOKUP_LIVE_RELEASE_UNVERIFIED: $SetId/$Patch" }
    if (@($claims | Where-Object { $_ -cne $basePatch }).Count) { throw "LOOKUP_PATCH_MISMATCH: $SetId lookup release differs from $Patch" }
}
