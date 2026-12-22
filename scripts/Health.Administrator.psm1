#Requires -Version 7.6
Set-StrictMode -Version Latest

function Test-HealthGuidString {
    param([AllowNull()][object] $Value, [switch] $AllowEmpty)
    $parsed = [guid]::Empty
    return $Value -is [string] -and [guid]::TryParseExact($Value, 'D', [ref] $parsed) -and
        ($AllowEmpty -or $parsed -ne [guid]::Empty)
}

function Assert-HealthBindingClaimShapes([System.Collections.IDictionary] $Claims, [string] $AudienceName) {
    foreach ($name in @('tid', 'oid', 'azp', 'appid')) {
        if ($Claims.Contains($name) -and -not (Test-HealthGuidString $Claims[$name])) {
            throw "The cached $AudienceName token contains malformed binding metadata."
        }
    }
    foreach ($name in @('aud', 'scp')) {
        if ($Claims.Contains($name) -and $Claims[$name] -isnot [string]) {
            throw "The cached $AudienceName token contains malformed binding metadata."
        }
    }
}

function Resolve-HealthTeamsChannel {
    param(
        [Parameter(Mandatory)][string] $Link,
        [Parameter(Mandatory)][guid] $TenantId
    )

    $uri = $null
    if (-not [uri]::TryCreate($Link, [UriKind]::Absolute, [ref] $uri) -or
        $uri.Scheme -ne 'https' -or $uri.Host -notin @('teams.microsoft.com', 'teams.cloud.microsoft') -or
        -not $uri.IsDefaultPort -or $uri.UserInfo) {
        throw 'Provide an HTTPS channel link copied from Microsoft Teams in AzureCloud.'
    }

    $segments = $uri.AbsolutePath.Trim('/').Split('/')
    if ($segments.Count -lt 4 -or $segments[0] -ne 'l' -or $segments[1] -ne 'channel' -or
        [string]::IsNullOrWhiteSpace($segments[2]) -or [string]::IsNullOrWhiteSpace($segments[3])) {
        throw 'The Teams link must identify a channel. Copy the channel link from Teams.'
    }

    $query = [System.Web.HttpUtility]::ParseQueryString($uri.Query)
    $team = [guid]::Empty
    $linkTenant = [guid]::Empty
    if (@($query.GetValues('groupId')).Count -ne 1 -or
        -not [guid]::TryParse($query['groupId'], [ref] $team) -or $team -eq [guid]::Empty -or
        @($query.GetValues('tenantId')).Count -ne 1 -or
        -not [guid]::TryParse($query['tenantId'], [ref] $linkTenant) -or $linkTenant -eq [guid]::Empty) {
        throw 'The Teams channel link must contain one valid team ID and one valid tenant ID.'
    }
    if ($linkTenant -ne $TenantId) {
        throw 'The Teams channel tenant does not match the selected Azure tenant.'
    }

    @{
        TeamId = $team.ToString()
        TenantId = $linkTenant.ToString()
        ChannelId = [uri]::UnescapeDataString($segments[2])
        ChannelDisplayName = [uri]::UnescapeDataString($segments[3])
    }
}

function Get-HealthPreflightToken([guid] $SubscriptionId, [string] $Resource) {
    $token = & az account get-access-token --subscription $SubscriptionId --resource $Resource --query accessToken --output tsv --only-show-errors 2>$null
    if ($LASTEXITCODE -eq 0 -and $token -is [string] -and $token) { $token }
}

function Read-HealthTokenClaims([string] $Token) {
    if (-not $Token) { return }
    $segments = $Token.Split('.')
    if ($segments.Count -ne 3 -or $segments[1] -notmatch '^[A-Za-z0-9_-]+$') { return }
    try {
        $payload = $segments[1].Replace('-', '+').Replace('_', '/')
        $payload += '=' * ((4 - ($payload.Length % 4)) % 4)
        $claims = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($payload)) | ConvertFrom-Json -AsHashtable -NoEnumerate
        if ($claims -is [System.Collections.IDictionary]) { $claims }
    }
    catch { return }
}

function Test-HealthShutdownGraphClaims {
    param([AllowNull()][System.Collections.IDictionary] $Claims, [guid] $TenantId)

    if (-not $Claims -or -not (Test-HealthGuidString $Claims['tid']) -or $Claims['tid'] -ine $TenantId.ToString() -or
        $Claims['aud'] -isnot [string] -or $Claims['aud'] -notin @('https://graph.microsoft.com', 'https://graph.microsoft.com/', '00000003-0000-0000-c000-000000000000') -or
        $Claims['scp'] -isnot [string] -or $Claims['wids'] -isnot [array] -or
        $Claims['wids'] -inotcontains '62e90394-69f5-4237-9190-012177145e10') {
        return $false
    }
    $scopes = $Claims['scp'].Split(' ')
    return 'Subscription.Read.All' -cin $scopes -and
        ('HealthMonitoringAlertConfig.Read.All' -cin $scopes -or 'HealthMonitoringAlertConfig.ReadWrite.All' -cin $scopes)
}

function New-HealthAdministratorCheck([string] $Check, [string] $Status, [string] $Guidance) {
    [pscustomobject] @{ Check = $Check; Status = $Status; Guidance = $Guidance }
}

function Test-HealthAdministratorContext {
    param(
        [Parameter(Mandatory)][guid] $SubscriptionId,
        [Parameter(Mandatory)][guid] $TenantId,
        [Parameter(Mandatory)][string] $TeamsChannelLink
    )

    if ($SubscriptionId -eq [guid]::Empty -or $TenantId -eq [guid]::Empty) {
        throw 'SubscriptionId and TenantId must be nonempty GUIDs.'
    }
    $null = Resolve-HealthTeamsChannel -Link $TeamsChannelLink -TenantId $TenantId
    New-HealthAdministratorCheck TeamsChannelLink Passed 'The Teams channel link matches the selected tenant. Sender entitlement and channel access are not established by the link.'

    $accountJson = & az account show --subscription $SubscriptionId --output json --only-show-errors 2>$null
    if ($LASTEXITCODE -ne 0 -or -not $accountJson) {
        throw 'The selected subscription is not available in the current Azure CLI session. Check the existing session or use the approved browser sign-in before rerunning.'
    }
    try { $account = ($accountJson | Out-String) | ConvertFrom-Json -AsHashtable -ErrorAction Stop }
    catch { throw 'Azure CLI did not return valid account data for the selected subscription.' }
    if ($account -isnot [System.Collections.IDictionary] -or
        -not (Test-HealthGuidString $account['id']) -or -not (Test-HealthGuidString $account['tenantId']) -or
        $account['environmentName'] -isnot [string] -or $account['state'] -isnot [string] -or
        $account['id'] -ne $SubscriptionId.ToString() -or $account['tenantId'] -ne $TenantId.ToString() -or
        $account['environmentName'] -cne 'AzureCloud' -or $account['state'] -cne 'Enabled') {
        throw 'The selected Azure CLI subscription must be Enabled and match the exact AzureCloud tenant and subscription.'
    }

    $armToken = Get-HealthPreflightToken -SubscriptionId $SubscriptionId -Resource 'https://management.azure.com/'
    if (-not $armToken) { throw 'The existing Azure CLI session could not obtain an ARM token for the selected subscription.' }
    $armClaims = Read-HealthTokenClaims $armToken
    if ($armClaims) { Assert-HealthBindingClaimShapes $armClaims 'ARM' }
    if ($armClaims -and ($armClaims['tid'] -ne $TenantId.ToString() -or
        $armClaims['aud'] -notin @('https://management.azure.com/', 'https://management.azure.com', 'https://management.core.windows.net/'))) {
        throw 'The cached ARM token does not match the selected tenant and Azure Resource Manager audience.'
    }

    $uri = "https://management.azure.com/subscriptions/${SubscriptionId}?api-version=2022-12-01"
    try {
        $subscription = Invoke-RestMethod -Method Get -Uri $uri -Headers @{ Authorization = "Bearer $armToken" } `
            -MaximumRedirection 0 -ConnectionTimeoutSeconds 10 -OperationTimeoutSeconds 30 -ErrorAction Stop
    }
    catch { throw 'The read-only ARM subscription check failed. Verify access to the selected subscription and Azure availability before deploying.' }
    finally { $armToken = $null }
    if (-not $subscription -or -not (Test-HealthGuidString $subscription.PSObject.Properties['subscriptionId']?.Value) -or
        -not (Test-HealthGuidString $subscription.PSObject.Properties['tenantId']?.Value) -or
        $subscription.PSObject.Properties['state']?.Value -isnot [string] -or
        $subscription.subscriptionId -ine $SubscriptionId.ToString() -or
        $subscription.tenantId -ine $TenantId.ToString() -or $subscription.state -cne 'Enabled') {
        throw 'ARM did not confirm the exact selected Enabled tenant and subscription.'
    }
    New-HealthAdministratorCheck AzureSubscription Passed 'The exact AzureCloud subscription and tenant were read from ARM and are enabled.'

    $graphToken = Get-HealthPreflightToken -SubscriptionId $SubscriptionId -Resource 'https://graph.microsoft.com/'
    $graphClaims = Read-HealthTokenClaims $graphToken
    $graphToken = $null
    if (-not $graphClaims) {
        New-HealthAdministratorCheck GraphDelegatedScopes Unknown 'The existing Azure CLI Graph token could not be inspected. Verify the delegated assignment context separately before provisioning.'
    }
    else {
        Assert-HealthBindingClaimShapes $graphClaims 'Graph'
        if ($graphClaims['tid'] -ne $TenantId.ToString() -or
            $graphClaims['aud'] -notin @('https://graph.microsoft.com', 'https://graph.microsoft.com/', '00000003-0000-0000-c000-000000000000') -or
            ($armClaims -and $armClaims['oid'] -and $graphClaims['oid'] -and $armClaims['oid'] -ne $graphClaims['oid'])) {
            throw 'The cached Graph token does not match the selected tenant, Graph audience or Azure operator.'
        }
        $armClient = if ($armClaims) { $armClaims['azp'] ?? $armClaims['appid'] }
        $graphClient = $graphClaims['azp'] ?? $graphClaims['appid']
        if ($armClient -and $graphClient -and $armClient -ne $graphClient) {
            throw 'The cached Graph token uses a different client than the selected Azure CLI ARM context.'
        }

        $scopes = ([string] $graphClaims['scp']) -split ' '
        $canReadApplications = 'Application.Read.All' -cin $scopes -or 'Directory.Read.All' -cin $scopes -or 'Application.ReadWrite.All' -cin $scopes
        if (-not $armClient -or -not $graphClient -or -not $armClaims['oid'] -or -not $graphClaims['oid'] -or -not $graphClaims['scp']) {
            New-HealthAdministratorCheck GraphDelegatedScopes Unknown 'The token metadata does not establish a delegated scope and shared Azure CLI client/operator context. Confirm the delegated setup separately.'
        }
        elseif ($canReadApplications -and 'AppRoleAssignment.ReadWrite.All' -cin $scopes) {
            New-HealthAdministratorCheck GraphDelegatedScopes Passed 'The existing delegated token declares app-role assignment and application read access. Verify effective Entra admin authority separately.'
        }
        else {
            New-HealthAdministratorCheck GraphDelegatedScopes Missing 'The current session lacks the documented delegated scope combination for assignment. Confirm the authorized grant operator and client, or verify pre-staged roles with an existing read-capable context. Do not grant additional consent from this check.'
        }
    }

    if (-not $graphClaims) {
        New-HealthAdministratorCheck GraphShutdownInventory Unknown 'The cached Graph token was not inspectable. Before shutdown, verify an already authorized cross-application Graph inventory context separately.'
    }
    elseif (Test-HealthShutdownGraphClaims -Claims $graphClaims -TenantId $TenantId) {
        New-HealthAdministratorCheck GraphShutdownInventory Passed 'The cached Graph token declares the shutdown inventory role and scopes. This check made no Graph request. Verify the client can list subscriptions and read the exact owned subscription while it is present.'
    }
    else {
        New-HealthAdministratorCheck GraphShutdownInventory Missing 'The cached Graph token lacks the shutdown inventory role or scopes. Assignment readiness does not establish shutdown access. Use an already authorized inventory context or keep teardown on hold.'
    }

    New-HealthAdministratorCheck AzureDeploymentAccess Unknown 'An ARM subscription read does not prove Azure deployment or Key Vault permissions. Verify effective access on the intended resource group and vault.'
    New-HealthAdministratorCheck GraphAdministrator Unknown 'Verify active Privileged Role Administrator or Global Administrator authority for any Graph application-role writes. Token scope and Azure RBAC do not establish that authority.'
    New-HealthAdministratorCheck TeamsConnector Unknown 'Verify the designated sender has Teams entitlement and can post to the exact channel. Inspect connection readiness after the separate browser flow.'
    New-HealthAdministratorCheck ManagedIdentities Deferred 'After provisioning, verify HealthMonitoringAlert.Read.All on the alert identity and HealthMonitoringAlertConfig.ReadWrite.All on the lifecycle identity.'
}

Export-ModuleMember -Function Resolve-HealthTeamsChannel, Test-HealthAdministratorContext, Test-HealthGuidString, Read-HealthTokenClaims, Test-HealthShutdownGraphClaims
