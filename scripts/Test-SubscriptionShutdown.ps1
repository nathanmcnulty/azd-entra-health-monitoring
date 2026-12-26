#Requires -Version 7.6
[CmdletBinding(DefaultParameterSetName = 'Point')]
param(
    [Parameter(Mandatory)][guid] $TenantId,
    [Parameter(Mandatory)][guid] $SubscriptionId,
    [Parameter(Mandatory)][ValidatePattern('^[A-Za-z0-9_().-]{1,90}(?<!\.)$')][string] $ResourceGroup,
    [Parameter(Mandatory)][ValidatePattern('^[A-Za-z0-9_-]{1,64}$')][string] $EnvironmentName,
    [Parameter(Mandatory)][guid] $LifecyclePrincipalId,
    [Parameter(Mandatory)][guid] $GraphSubscriptionId,
    [Parameter(Mandatory, ParameterSetName = 'Qualify')][switch] $Qualify,
    [Parameter(Mandatory, ParameterSetName = 'Confirm')][switch] $Confirm,
    [Parameter(Mandatory, ParameterSetName = 'Confirm')][string] $QualificationReference,
    [Parameter(Mandatory, ParameterSetName = 'Confirm')][switch] $TrustedQualification,
    [Parameter(Mandatory, ParameterSetName = 'Qualify')]
    [Parameter(Mandatory, ParameterSetName = 'Confirm')][guid] $ShutdownId,
    [Parameter(Mandatory, ParameterSetName = 'Qualify')]
    [Parameter(Mandatory, ParameterSetName = 'Confirm')][switch] $VerifiedShutdownRecord,
    [Parameter(Mandatory, ParameterSetName = 'Qualify')]
    [Parameter(Mandatory, ParameterSetName = 'Confirm')][string] $EvidenceDirectory
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'Health.Administrator.psm1')

. (Join-Path $PSScriptRoot 'Health.ShutdownEvidence.ps1')
$paired = $PSCmdlet.ParameterSetName -ne 'Point'

function Get-ShutdownToken([string] $Resource) {
    $token = & az account get-access-token --subscription $SubscriptionId --resource $Resource --query accessToken --output tsv --only-show-errors 2>$null
    if ($LASTEXITCODE -ne 0 -or $token -isnot [string] -or [string]::IsNullOrWhiteSpace($token)) {
        throw 'The existing Azure CLI session did not return a token for the selected context.'
    }
    $token
}

function Assert-UniqueShutdownJsonProperties([Text.Json.JsonElement] $Element) {
    if ($Element.ValueKind -eq [Text.Json.JsonValueKind]::Object) {
        $names = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
        foreach ($property in $Element.EnumerateObject()) {
            if (-not $names.Add($property.Name)) { throw 'A provider JSON object contains duplicate property names.' }
            Assert-UniqueShutdownJsonProperties $property.Value
        }
    } elseif ($Element.ValueKind -eq [Text.Json.JsonValueKind]::Array) {
        foreach ($item in $Element.EnumerateArray()) { Assert-UniqueShutdownJsonProperties $item }
    }
}

function Assert-ShutdownAbsenceError {
    param([Text.Json.JsonElement] $Node, [string] $ExpectedCode, [switch] $Inner)

    # The exact-ID endpoint may conceal a denial behind HTTP 404. Human-readable
    # messages never establish absence. Require ordinal codes throughout the tree.
    if ($Node.ValueKind -ne [Text.Json.JsonValueKind]::Object -or @($Node.EnumerateObject()).Count -eq 0) {
        throw 'Invalid Graph error object.'
    }
    $code = [Text.Json.JsonElement]::new()
    $message = [Text.Json.JsonElement]::new()
    $hasCode = $Node.TryGetProperty('code', [ref]$code)
    $hasMessage = $Node.TryGetProperty('message', [ref]$message)
    if (-not $Inner -and (-not $hasCode -or -not $hasMessage)) {
        throw 'Incomplete Graph error.'
    }
    if ($hasMessage -and (-not $hasCode -or $message.ValueKind -ne [Text.Json.JsonValueKind]::String)) {
        throw 'Ambiguous Graph error message.'
    }
    if ($hasCode) {
        if ($code.ValueKind -ne [Text.Json.JsonValueKind]::String) { throw 'Invalid Graph error code.' }
        $value = $code.GetString()
        if (-not ($value.Equals('ResourceNotFound') -or $value.Equals('itemNotFound')) -or
            ($ExpectedCode -and -not $value.Equals($ExpectedCode))) {
            throw 'Unrecognized or conflicting Graph absence code.'
        }
        $ExpectedCode = $value
    }

    # Permit diagnostic metadata only as strings. Do not ignore arbitrary
    # extension objects, alternate status fields or a second error channel.
    foreach ($property in $Node.EnumerateObject()) {
        $name = $property.Name
        $child = $property.Value
        if ($name.Equals('code') -or $name.Equals('message')) { continue }
        if ($name.Equals('innerError') -or $name.Equals('innererror')) {
            Assert-ShutdownAbsenceError $child $ExpectedCode -Inner
        } elseif ($name.Equals('details')) {
            if ($child.ValueKind -ne [Text.Json.JsonValueKind]::Array) { throw 'Invalid Graph error details.' }
            foreach ($detail in $child.EnumerateArray()) {
                Assert-ShutdownAbsenceError $detail $ExpectedCode
            }
        } elseif ($name.Equals('target') -or ($Inner -and
                ($name.Equals('date') -or $name.Equals('request-id') -or $name.Equals('client-request-id')))) {
            if ($child.ValueKind -ne [Text.Json.JsonValueKind]::String) { throw 'Invalid Graph error metadata.' }
        } else {
            throw 'Unexpected Graph error field.'
        }
    }
}

function Read-ShutdownResponse([uri] $Uri, [string] $Token, [string] $Operation, [switch] $AllowNotFound) {
    try {
        $response = Invoke-WebRequest -Method Get -Uri $Uri -Headers @{ Authorization = "Bearer $Token" } `
            -MaximumRedirection 0 -ConnectionTimeoutSeconds 10 -OperationTimeoutSeconds 30 -SkipHttpErrorCheck -Verbose:$false -Debug:$false
    }
    catch { throw "$Operation could not be completed." }

    $notFound = $AllowNotFound -and $response.StatusCode -eq 404
    if ($response.StatusCode -ne 200 -and -not $notFound) { throw "$Operation returned HTTP $($response.StatusCode)." }
    try {
        $document = [Text.Json.JsonDocument]::Parse([string] $response.Content)
        try {
            $root = $document.RootElement
            if ($root.ValueKind -ne [Text.Json.JsonValueKind]::Object) { throw "$Operation returned an invalid response shape." }
            Assert-UniqueShutdownJsonProperties $root
            if ($notFound) {
                $graphError = [Text.Json.JsonElement]::new()
                if (@($root.EnumerateObject()).Count -ne 1 -or -not $root.TryGetProperty('error', [ref]$graphError)) {
                    throw 'Invalid Graph error envelope.'
                }
                Assert-ShutdownAbsenceError $graphError
                return $null
            }
            foreach ($property in $root.EnumerateObject()) {
                if ($property.Name -ieq 'error') { throw "$Operation returned an error envelope." }
            }
            $response.Content | ConvertFrom-Json -AsHashtable -NoEnumerate -DateKind String
        }
        finally { $document.Dispose() }
    }
    catch {
        if ($notFound) { throw "$Operation returned HTTP 404 without an unambiguous Graph absence code and envelope." }
        throw "$Operation returned invalid or ambiguous JSON."
    }
}

function Test-ShutdownContinuationQuery([uri] $Uri, [string] $NextLinkProperty) {
    $query = [Web.HttpUtility]::ParseQueryString($Uri.Query)
    $tokens = @($query.GetValues('$skiptoken'))
    $offsets = @($query.GetValues('$skip'))
    if ($NextLinkProperty -ceq 'nextLink') {
        $versions = @($query.GetValues('api-version'))
        return $query.Count -eq 2 -and $versions.Count -eq 1 -and $versions[0] -ceq '2019-05-01' -and
            $tokens.Count -eq 1 -and -not [string]::IsNullOrWhiteSpace($tokens[0])
    }
    return $query.Count -eq 1 -and (
        ($tokens.Count -eq 1 -and -not [string]::IsNullOrWhiteSpace($tokens[0])) -or
        ($offsets.Count -eq 1 -and $offsets[0] -cmatch '^[1-9][0-9]*$')
    )
}

function Read-ShutdownCollection([uri] $First, [string] $Token, [string] $Operation, [string] $NextLinkProperty) {
    $uri = $First
    $visited = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    for ($page = 0; $page -lt 20; $page++) {
        if (-not $visited.Add($uri.AbsoluteUri)) { throw "$Operation returned a repeating continuation." }
        $result = Read-ShutdownResponse $uri $Token $Operation
        if ($result['value'] -isnot [array]) { throw "$Operation returned an invalid collection." }
        foreach ($item in $result['value']) {
            if ($item -isnot [System.Collections.IDictionary]) { throw "$Operation returned an invalid collection member." }
            $item
        }

        # A JSON member called Keys can shadow the dictionary's adapted property.
        $continuationKeys = @($result.psbase.Keys | Where-Object {
            [StringComparer]::OrdinalIgnoreCase.Equals($_, 'nextLink') -or
                [StringComparer]::OrdinalIgnoreCase.Equals($_, '@odata.nextLink')
        })
        if ($continuationKeys.Count -eq 0) { return }
        if ($continuationKeys.Count -ne 1 -or -not [StringComparer]::Ordinal.Equals($continuationKeys[0], $NextLinkProperty)) {
            throw "$Operation returned an ambiguous continuation."
        }
        $next = $result[$NextLinkProperty]
        $uri = $null
        if ($next -isnot [string] -or -not [uri]::TryCreate($next, [UriKind]::Absolute, [ref] $uri) -or
            $uri.Scheme -cne 'https' -or $uri.Authority -ine $First.Authority -or $uri.UserInfo -or $uri.Fragment -or
            $uri.AbsolutePath -cne $First.AbsolutePath -or -not $uri.Query -or
            -not (Test-ShutdownContinuationQuery $uri $NextLinkProperty)) {
            throw "$Operation returned an out-of-scope continuation."
        }
    }
    throw "$Operation exceeded the bounded page limit."
}

function Read-DisabledLifecycle {
    $workflow = Read-ShutdownResponse $lifecycleUri $armToken 'Lifecycle workflow read'
    $identity = $workflow['identity']
    $properties = $workflow['properties']
    $tags = $workflow['tags']
    if ($workflow['id'] -isnot [string] -or $workflow['id'] -ine $lifecycleId -or
        $tags -isnot [System.Collections.IDictionary] -or $tags['entra-health-env'] -isnot [string] -or
        $tags['entra-health-env'] -cne $EnvironmentName -or $identity -isnot [System.Collections.IDictionary] -or
        $identity['type'] -isnot [string] -or $identity['type'] -cne 'SystemAssigned' -or
        -not (Test-HealthGuidString $identity['principalId']) -or $identity['principalId'] -ine $LifecyclePrincipalId.ToString() -or
        -not (Test-HealthGuidString $identity['tenantId']) -or $identity['tenantId'] -ine $TenantId.ToString()) {
        throw 'ARM did not confirm the selected Health lifecycle workflow and its original system-assigned owner.'
    }
    if ($properties -isnot [System.Collections.IDictionary] -or $properties['state'] -isnot [string] -or
        $properties['state'] -cne 'Disabled' -or $properties['version'] -isnot [string] -or
        [string]::IsNullOrWhiteSpace($properties['version']) -or $properties['changedTime'] -isnot [string] -or
        [string]::IsNullOrWhiteSpace($properties['changedTime'])) {
        throw 'Disable the exact lifecycle workflow and verify its state before continuing.'
    }
    $phase = Get-ShutdownPhase $properties['definition']
    if ($paired -and $phase -ne 'BootstrapInterrupted') {
        if ($workflow['type'] -isnot [string] -or $workflow['type'] -ine 'Microsoft.Logic/workflows' -or
            $phase -cnotin 'Operational-v2','Operational-v3' -or $properties['version'] -cnotmatch '\A[0-9]{1,64}\z') {
            throw 'Unresolved operational workflow.'
        }
        if ($phase -ceq 'Operational-v3') {
            $expected = @{
                LifecycleResourceId = $lifecycleId
                LifecycleTenantId = $TenantId.ToString()
                LifecyclePrincipalId = $LifecyclePrincipalId.ToString()
            }
            foreach ($name in $expected.Keys) {
                $value = $properties['parameters'][$name]['value']
                if ($value -isnot [string] -or -not [StringComparer]::OrdinalIgnoreCase.Equals($value, $expected[$name])) {
                    throw 'Unresolved deployment binding.'
                }
            }
        }
    }
    @{ Version = $properties['version']; ChangedTime = $properties['changedTime']; Phase = $phase }
}

function Read-DrainedLifecycleRuns {
    $terminal = @('Succeeded', 'Skipped', 'Cancelled', 'Failed', 'Faulted', 'TimedOut', 'Aborted', 'Ignored')
    $runPrefix = "$lifecycleId/runs/"
    $runs = [Collections.Generic.Dictionary[string, string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($run in (Read-ShutdownCollection $runsUri $armToken 'Lifecycle run listing' 'nextLink')) {
        $properties = $run['properties']
        if ($run['id'] -isnot [string] -or -not $run['id'].StartsWith($runPrefix, [StringComparison]::OrdinalIgnoreCase) -or
            $run['id'].Substring($runPrefix.Length) -cnotmatch '^[A-Za-z0-9._~-]{1,128}$') {
            throw 'ARM returned a run outside the selected lifecycle workflow.'
        }
        if ($properties -isnot [System.Collections.IDictionary] -or $properties['status'] -isnot [string] -or
            $properties['status'] -cnotin $terminal) {
            throw 'Lifecycle runs have not drained. Keep the workflow disabled and reconcile pending or unknown runs.'
        }
        if (-not $runs.TryAdd($run['id'], $properties['status'])) {
            throw 'ARM returned a duplicate lifecycle run.'
        }
    }
    return ,$runs
}

function Invoke-ShutdownObservation {
    if ($paired) {
        if (-not $VerifiedShutdownRecord -or $ShutdownId -eq [guid]::Empty -or (-not $Qualify -and -not $Confirm)) {
            throw 'An intentional shutdown and verified ownership record is required.'
        }
        $kind = if ($Confirm) { 'confirm' } else { 'qualify' }
        $destination = Get-ShutdownRecordPath $kind
        if ([IO.File]::Exists($destination)) { throw 'Evidence already exists.' }
        if ($Confirm) {
            if (-not $TrustedQualification -or $QualificationReference -cnotmatch '\A[0-9a-f]{64}\z') {
                throw 'Trusted qualification required.'
            }
            $prior = Read-ShutdownQualification
        }
        $started = Get-ShutdownUtc
    }
    if ([guid]::Empty -in @($TenantId, $SubscriptionId, $LifecyclePrincipalId, $GraphSubscriptionId)) {
        throw 'Provide nonempty GUIDs for the selected tenant, Azure subscription, original owner and Graph subscription.'
    }
    $accountJson = & az account show --subscription $SubscriptionId --output json --only-show-errors 2>$null
    if ($LASTEXITCODE -ne 0 -or -not $accountJson) { throw 'The selected subscription is unavailable in the existing Azure CLI session.' }
    try { $account = ($accountJson | Out-String) | ConvertFrom-Json -AsHashtable -NoEnumerate }
    catch { throw 'Azure CLI returned invalid account data.' }
    if ($account -isnot [System.Collections.IDictionary] -or
        -not (Test-HealthGuidString $account['id']) -or $account['id'] -ine $SubscriptionId.ToString() -or
        -not (Test-HealthGuidString $account['tenantId']) -or $account['tenantId'] -ine $TenantId.ToString() -or
        $account['state'] -isnot [string] -or $account['state'] -cne 'Enabled' -or
        $account['environmentName'] -isnot [string] -or $account['environmentName'] -cne 'AzureCloud') {
        throw 'Azure CLI did not confirm the exact selected Enabled AzureCloud subscription and tenant.'
    }

    $armToken = Get-ShutdownToken 'https://management.azure.com/'
    $armBase = 'https://management.azure.com'
    $subscription = Read-ShutdownResponse "$armBase/subscriptions/${SubscriptionId}?api-version=2022-12-01" $armToken 'Azure subscription read'
    if (-not (Test-HealthGuidString $subscription['subscriptionId']) -or $subscription['subscriptionId'] -ine $SubscriptionId.ToString() -or
        -not (Test-HealthGuidString $subscription['tenantId']) -or $subscription['tenantId'] -ine $TenantId.ToString() -or
        $subscription['state'] -isnot [string] -or $subscription['state'] -cne 'Enabled') {
        throw 'ARM did not confirm the exact selected Enabled subscription and tenant.'
    }

    $lifecycleId = "/subscriptions/$SubscriptionId/resourceGroups/$ResourceGroup/providers/Microsoft.Logic/workflows/la-graph-subscription-management"
    $lifecycleUri = "$armBase${lifecycleId}?api-version=2019-05-01"
    $runsUri = "$armBase$lifecycleId/runs?api-version=2019-05-01"
    $initialState = Read-DisabledLifecycle
    if ($initialState.Phase -ceq 'BootstrapInterrupted') {
        return [pscustomobject]@{ Result = 'BootstrapInterrupted' }
    }
    $initialRuns = Read-DrainedLifecycleRuns

    $graphBase = 'https://graph.microsoft.com'
    $graphToken = Get-ShutdownToken "$graphBase/"
    if ($paired) {
        $armReader = Get-ShutdownReader $armToken
        $observer = Get-ShutdownReader $graphToken -Graph
        $binding = [ordered]@{
            schema = 'health.shutdown.v1'
            shutdownId = $ShutdownId.ToString()
            tenant = $TenantId.ToString()
            azureSubscription = $SubscriptionId.ToString()
            environment = $EnvironmentName
            workflow = $lifecycleId
            identity = 'SystemAssigned'
            principal = $LifecyclePrincipalId.ToString()
            version = $initialState.Version
            changedUtc = ConvertTo-ShutdownUtc $initialState.ChangedTime
            phase = $initialState.Phase
            state = 'Disabled'
            stableTerminalRuns = $true
            graphSubscription = $GraphSubscriptionId.ToString()
            graphOperator = $observer.Operator
            graphClient = $observer.Client
            graphAudience = 'MicrosoftGraph'
        }
        if ($Confirm) {
            Assert-ShutdownQualification $prior $binding
            $expiry = $prior['expiryUtc']
            if ([datetimeoffset]$started -le [datetimeoffset]$expiry) { throw 'Wait until after observed expiry.' }
        }
    } elseif (-not (Test-HealthShutdownGraphClaims -Claims (Read-HealthTokenClaims $graphToken) -TenantId $TenantId)) {
        throw 'The cached Graph context does not show the tenant, Global Administrator role, delegated Subscription.Read.All and Health subscription read scope needed for cross-application inventory.'
    }
    $listed = $null
    $graphListUri = "$graphBase/beta/subscriptions"
    foreach ($candidate in (Read-ShutdownCollection $graphListUri $graphToken 'Graph subscription listing' '@odata.nextLink')) {
        if (-not (Test-HealthGuidString $candidate['id']) -or $candidate['resource'] -isnot [string] -or
            [string]::IsNullOrWhiteSpace($candidate['resource'])) {
            throw 'Graph returned a subscription without a valid ID or resource.'
        }
        if ($paired) {
            Assert-ShutdownGuid $candidate['id']
            if ($candidate['resource'] -cmatch '[\x00-\x20\x7f]') { throw 'Ambiguous resource.' }
        }
        if ($candidate['id'] -ieq $GraphSubscriptionId.ToString()) {
            if ($Qualify) {
                if ($null -ne $listed) { throw 'Duplicate listing.' }
                Assert-ShutdownSubscription $candidate
                $listed = $candidate
                continue
            }
            throw 'The exact recorded Graph subscription is still listed. Keep the lifecycle owner and receiver available.'
        }
        if ($candidate['resource'] -iin @('reports/healthmonitoring/alerts', '/reports/healthmonitoring/alerts') -or
            ($paired -and $candidate['resource'].Trim('/') -ieq 'reports/healthmonitoring/alerts')) {
            if (-not (Test-HealthGuidString $candidate['creatorId'])) {
                throw 'Graph returned a health subscription without a verifiable creating principal.'
            }
            if ($candidate['creatorId'] -ieq $LifecyclePrincipalId.ToString()) {
                throw 'Graph still lists a health subscription created by the selected lifecycle owner.'
            }
        }
    }
    if ($paired) { $listedUtc = Get-ShutdownUtc }
    if ($Qualify) {
        if ($null -eq $listed) { throw 'Missing positive list observation.' }
        $detail = Read-ShutdownResponse "$graphListUri/$GraphSubscriptionId" $graphToken 'Exact Graph subscription read'
        Assert-ShutdownSubscription $detail -Detail
        $expiry = ConvertTo-ShutdownUtc $detail['expirationDateTime']
        if ($listed.Contains('expirationDateTime') -and (ConvertTo-ShutdownUtc $listed['expirationDateTime']) -cne $expiry) {
            throw 'Conflicting list and detail expiration.'
        }
    } elseif ($null -ne (Read-ShutdownResponse "$graphListUri/$GraphSubscriptionId" $graphToken 'Exact Graph subscription read' -AllowNotFound)) {
        throw 'Graph still returns the recorded subscription by ID.'
    }

    if ($paired) { $detailUtc = Get-ShutdownUtc }
    $finalRuns = Read-DrainedLifecycleRuns
    if ($finalRuns.Count -ne $initialRuns.Count) {
        throw 'The lifecycle run inventory changed during verification.'
    }
    foreach ($id in $initialRuns.Keys) {
        if (-not $finalRuns.ContainsKey($id) -or $finalRuns[$id] -cne $initialRuns[$id]) {
            throw 'The lifecycle run inventory changed during verification.'
        }
    }
    $finalState = Read-DisabledLifecycle
    if ($finalState.Phase -cne $initialState.Phase -or
        -not $finalState.Version.Equals($initialState.Version) -or -not $finalState.ChangedTime.Equals($initialState.ChangedTime)) {
        throw 'The lifecycle workflow changed during verification. Reconcile its state before repeating the check.'
    }

    if ($paired) {
        $record = $binding + [ordered]@{
            armOperator = $armReader.Operator
            armClient = $armReader.Client
            terminalRunCount = $initialRuns.Count
            startedUtc = $started
            listedUtc = $listedUtc
            detailUtc = $detailUtc
            completedUtc = Get-ShutdownUtc
            expiryUtc = $expiry
        }
        if ($Qualify) {
            $record.result = 'VisibilityQualified'
            $record.listMatches = 1
            $record.detailStatus = 200
        } else {
            $record.result = 'QualifiedAbsenceObservedAfterExpiry'
            $record.listMatches = 0
            $record.detailStatus = 404
            $record.qualificationReference = $QualificationReference
            $record.cause = 'Unknown'
        }
        Assert-ShutdownWindow $record -AfterExpiry:$Confirm
        $reference = Save-ShutdownRecord $record $destination
        return [pscustomobject]@{ Result = $record.result; Reference = $reference }
    }

    [pscustomobject] @{
        Qualification        = 'Unqualified'
        Result               = 'OwnerBoundAbsenceObserved'
        ObservedAtUtc        = [DateTimeOffset]::UtcNow
        TenantId             = $TenantId
        AzureSubscriptionId  = $SubscriptionId
        EnvironmentName      = $EnvironmentName
        LifecycleWorkflowId  = $lifecycleId
        LifecyclePrincipalId = $LifecyclePrincipalId
        GraphSubscriptionId  = $GraphSubscriptionId
    }
}

try {
    Invoke-ShutdownObservation
} catch {
    if (-not $paired) { throw }
    throw 'Shutdown evidence is inconclusive. Keep the receiver and lifecycle identity available and reconcile the private record and authorized reads.'
}
