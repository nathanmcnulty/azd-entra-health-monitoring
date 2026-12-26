#Requires -Version 7.6
# Private helpers for Test-SubscriptionShutdown.ps1. No provider or CLI calls.

function Get-ShutdownUtc {
    (Get-Date -AsUTC).ToString('o', [cultureinfo]::InvariantCulture)
}

function ConvertTo-ShutdownUtc($Value) {
    if ($Value -isnot [string] -or $Value -cnotmatch '\A[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(?:\.[0-9]{1,7})?(?:Z|\+00:00)\z') {
        throw 'Invalid UTC instant.'
    }
    [datetimeoffset]::Parse($Value, [cultureinfo]::InvariantCulture).UtcDateTime.ToString('o', [cultureinfo]::InvariantCulture)
}

function Assert-ShutdownGuid($Value) {
    if (-not (Test-HealthGuidString $Value) -or $Value.Length -ne 36) { throw 'Invalid evidence identifier.' }
}

function Read-ShutdownJson([byte[]] $Bytes) {
    $text = [Text.UTF8Encoding]::new($false, $true).GetString($Bytes)
    $document = [Text.Json.JsonDocument]::Parse($text)
    try {
        if ($document.RootElement.ValueKind -ne 'Object') { throw 'Expected an object.' }
        Assert-UniqueShutdownJsonProperties $document.RootElement
        ConvertFrom-Json -InputObject $text -AsHashtable -NoEnumerate -DateKind String
    } finally { $document.Dispose() }
}

function Get-ShutdownReader([string] $Token, [switch] $Graph) {
    # Advisory metadata from the same cached token subsequently used for GETs.
    # Reject duplicate claims before conversion can collapse them.
    $parts = $Token.Split('.')
    if ($parts.Count -ne 3 -or $parts[1] -cnotmatch '\A[A-Za-z0-9_-]{1,65536}\z') {
        throw 'Missing reader metadata.'
    }
    $payload = $parts[1].Replace('-', '+').Replace('_', '/')
    $payload += '=' * ((4 - $payload.Length % 4) % 4)
    $claims = Read-ShutdownJson ([Convert]::FromBase64String($payload))
    foreach ($key in $claims.psbase.Keys) {
        if ($key -iin 'oid','tid','ver','appid','azp','aud','scp','wids','idtyp' -and $key -cne $key.ToLowerInvariant()) {
            throw 'Ambiguous reader metadata.'
        }
    }
    Assert-ShutdownGuid $claims['tid']
    Assert-ShutdownGuid $claims['oid']
    if ($claims['tid'] -ine $TenantId.ToString() -or $claims['ver'] -isnot [string] -or
        $claims['ver'].Length -ne 3 -or
        $claims['ver'] -cnotin '1.0','2.0' -or $claims['aud'] -isnot [string] -or
        $claims['aud'] -cmatch '[^!-~]' -or ($claims.Contains('appid') -and $claims.Contains('azp'))) {
        throw 'Ambiguous reader binding.'
    }
    $clientClaim = if ($claims['ver'] -ceq '2.0') { 'azp' } else { 'appid' }
    Assert-ShutdownGuid $claims[$clientClaim]
    if ($Graph) {
        if (-not (Test-HealthShutdownGraphClaims -Claims $claims -TenantId $TenantId) -or
            $claims['scp'] -cmatch '[^ -~]' -or
            ($claims.Contains('idtyp') -and ($claims['idtyp'] -isnot [string] -or $claims['idtyp'] -cne 'user'))) {
            throw 'Ineligible inventory reader.'
        }
        foreach ($role in $claims['wids']) { Assert-ShutdownGuid $role }
    } elseif ($claims['aud'] -cnotin 'https://management.azure.com/', 'https://management.azure.com',
            'https://management.core.windows.net/', 'https://management.core.windows.net', '797f4846-ba00-4fd7-ba43-dac1f8f63013') {
        throw 'Wrong ARM audience.'
    }
    @{ Operator = $claims['oid'].ToLowerInvariant(); Client = $claims[$clientClaim].ToLowerInvariant() }
}

function Get-ShutdownPhase($Definition) {
    if ($Definition -isnot [Collections.IDictionary] -or $Definition['actions'] -isnot [Collections.IDictionary]) {
        return 'Unresolved'
    }
    $actions = $Definition['actions']
    if ($actions.Contains('Await_identity_binding')) {
        $placeholder = $actions['Await_identity_binding']
        if ($actions.psbase.Count -eq 1 -and $placeholder -is [Collections.IDictionary] -and
            $placeholder['type'] -is [string] -and $placeholder['type'] -ceq 'Terminate' -and
            $placeholder['inputs'] -is [Collections.IDictionary] -and
            $placeholder['inputs']['runStatus'] -is [string] -and $placeholder['inputs']['runStatus'] -ceq 'Cancelled') {
            return 'BootstrapInterrupted'
        }
        return 'Unresolved'
    }

    # Exact structural match (object property order is insignificant). Do not
    # classify an arbitrary Disabled definition from a tag or action name.
    $version = if ($actions.Contains('Lifecycle_context')) { 'v3' } else { 'v2' }
    $path = Join-Path $PSScriptRoot "../infra/lifecycle-workflow-definition.$version.json"
    if (-not [IO.File]::Exists($path)) { return 'Unresolved' }
    # Only reviewed versions may establish a phase, even in a newer checkout.
    $hashes = @{
        v2 = '7296ef606f00e1b63e6d37e745f47c8f1c8a453b59902c2c7980460fec46cd3e'
        v3 = 'b57c9aae93717cdd3934811c31ddf10f641151a67f5aae8035089cd65abddd12'
    }
    $source = [IO.File]::ReadAllText($path).Replace("`r`n", "`n")
    if ((Get-ShutdownDigest ([Text.Encoding]::UTF8.GetBytes($source))) -cne $hashes[$version]) { return 'Unresolved' }
    $known = [Text.Json.Nodes.JsonNode]::Parse($source)
    $actual = [Text.Json.Nodes.JsonNode]::Parse((ConvertTo-Json -InputObject $Definition -Depth 100 -Compress))
    if (-not [Text.Json.Nodes.JsonNode]::DeepEquals($actual, $known)) { return 'Unresolved' }
    "Operational-$version"
}

function Assert-ShutdownSubscription($Item, [switch] $Detail) {
    foreach ($key in $Item.psbase.Keys) {
        if ($key -iin 'changeType','expirationDateTime' -and $key -cnotin 'changeType','expirationDateTime') {
            throw 'Ambiguous subscription metadata.'
        }
        if ($Detail -and $key -iin 'value','nextLink','@odata.nextLink') { throw 'Unexpected collection.' }
    }
    Assert-ShutdownGuid $Item['id']
    Assert-ShutdownGuid $Item['creatorId']
    if ($Item['id'] -ine $GraphSubscriptionId.ToString() -or $Item['creatorId'] -ine $LifecyclePrincipalId.ToString() -or
        $Item['resource'] -isnot [string] -or $Item['resource'] -inotmatch '\A/?reports/healthmonitoring/alerts\z' -or
        (($Detail -or $Item.Contains('changeType')) -and
            ($Item['changeType'] -isnot [string] -or -not $Item['changeType'].Equals('created')))) {
        throw 'Subscription detail does not match the recorded Health target.'
    }
}

function Get-ShutdownRecordPath([string] $Kind) {
    if (-not [IO.Path]::IsPathFullyQualified($EvidenceDirectory)) { throw 'Expected a private absolute directory.' }
    $root = [IO.DirectoryInfo]::new($EvidenceDirectory)
    for ($parent = $root; $null -ne $parent; $parent = $parent.Parent) {
        if (-not $parent.Exists -or ($parent.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
            throw 'Missing or redirected evidence directory.'
        }
    }
    if (-not $IsWindows -and ([int]$root.UnixFileMode -band 0x3f)) { throw 'Private directory required.' }
    [IO.Path]::Combine($root.FullName, "health-$ShutdownId-$Kind.json")
}

function Get-ShutdownDigest([byte[]] $Bytes) {
    [Convert]::ToHexStringLower([Security.Cryptography.SHA256]::HashData($Bytes))
}

function Save-ShutdownRecord($Record, [string] $Path) {
    $bytes = [Text.Encoding]::UTF8.GetBytes((ConvertTo-Json -InputObject $Record -Compress))
    $options = [IO.FileStreamOptions]::new()
    $options.Mode = [IO.FileMode]::CreateNew
    $options.Access = [IO.FileAccess]::Write
    $options.Share = [IO.FileShare]::None
    if (-not $IsWindows) { $options.UnixCreateMode = 'UserRead,UserWrite' }
    $stream = [IO.File]::Open($Path, $options)
    try { $stream.Write($bytes); $stream.Flush($true) } finally { $stream.Dispose() }
    Get-ShutdownDigest $bytes
}

function Read-ShutdownQualification {
    $file = [IO.FileInfo]::new((Get-ShutdownRecordPath 'qualify'))
    if (-not $file.Exists -or ($file.Attributes -band [IO.FileAttributes]::ReparsePoint) -or
        $file.Length -gt 8192 -or (-not $IsWindows -and ([int]$file.UnixFileMode -band 0x3f))) {
        throw 'Invalid private qualification file.'
    }
    $bytes = [IO.File]::ReadAllBytes($file.FullName)
    if ((Get-ShutdownDigest $bytes) -cne $QualificationReference) { throw 'Qualification reference mismatch.' }
    Read-ShutdownJson $bytes
}

function Assert-ShutdownWindow($Record, [switch] $AfterExpiry) {
    foreach ($field in 'changedUtc','startedUtc','listedUtc','detailUtc','completedUtc','expiryUtc') {
        if ((ConvertTo-ShutdownUtc $Record[$field]) -cne $Record[$field]) { throw 'Noncanonical evidence time.' }
    }
    $start = [datetimeoffset]$Record['startedUtc']
    $list = [datetimeoffset]$Record['listedUtc']
    $detail = [datetimeoffset]$Record['detailUtc']
    $end = [datetimeoffset]$Record['completedUtc']
    $expiry = [datetimeoffset]$Record['expiryUtc']
    if ([datetimeoffset]$Record['changedUtc'] -gt $start -or $start -gt $list -or $list -gt $detail -or
        $detail -gt $end -or ($end - $start).TotalMinutes -gt 5 -or
        ($AfterExpiry -and $start -le $expiry) -or (-not $AfterExpiry -and $end -ge $expiry)) {
        throw 'Invalid shutdown observation interval.'
    }
}

function Assert-ShutdownQualification($Prior, $Binding) {
    # Validate exact names and scalar types. ARM readers may rotate. Graph
    # observers, target and disabled deployment must be the same.
    $fixed = $Binding + @{
        result = 'VisibilityQualified'
        listMatches = 1L
        detailStatus = 200L
    }
    $variable = @('armOperator','armClient','terminalRunCount','startedUtc','listedUtc','detailUtc','completedUtc','expiryUtc')
    if ($Prior.psbase.Count -ne ($fixed.psbase.Count + $variable.Count)) { throw 'Unexpected qualification fields.' }
    foreach ($key in $fixed.psbase.Keys) {
        if (-not $fixed[$key].Equals($Prior[$key])) { throw 'Qualification binding mismatch.' }
    }
    Assert-ShutdownGuid $Prior['armOperator']
    Assert-ShutdownGuid $Prior['armClient']
    if ($Prior['terminalRunCount'] -isnot [long] -or $Prior['terminalRunCount'] -lt 0 -or
        $Prior['terminalRunCount'] -gt [int]::MaxValue) { throw 'Invalid run count.' }
    Assert-ShutdownWindow $Prior
}
