#Requires -Version 7.6
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'Health.Administrator.psm1')

function Invoke-HealthBootstrapStep {
    param([string] $Phase, [string] $Guidance, [scriptblock] $Action)

    try { & $Action }
    catch {
        $responseProperty = $_.Exception.PSObject.Properties['Response']
        $status = if ($responseProperty -and $responseProperty.Value) { $responseProperty.Value.StatusCode -as [int] }
        $signal = if ($status -ge 100 -and $status -le 599) { " (HTTP $status)" } else { '' }
        throw "Health postprovision: $Phase failed$signal. $Guidance"
    }
}

function Get-ManagedIdentityGraphAssignments {
    param([string] $PrincipalId, [hashtable] $Headers)

    $response = Invoke-RestMethod -Method Get -Uri "https://graph.microsoft.com/v1.0/servicePrincipals/$PrincipalId/appRoleAssignments?`$top=999" -Headers $Headers
    if ($response.value -isnot [System.Collections.IList] -or $response.'@odata.nextLink') {
        throw 'Microsoft Graph returned an incomplete role assignment inventory.'
    }
    $assignmentIds = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    $assignmentBindings = @{}
    foreach ($row in $response.value) {
        if ($row.id -isnot [string] -or [string]::IsNullOrWhiteSpace($row.id) -or -not (Test-HealthGuidString $row.principalId) -or
            -not (Test-HealthGuidString $row.resourceId) -or -not (Test-HealthGuidString $row.appRoleId -AllowEmpty) -or
            $row.principalId -ne $PrincipalId) {
            throw 'Microsoft Graph returned malformed role assignment identifiers.'
        }
        $binding = "$($row.resourceId)/$($row.appRoleId)"
        if (-not $assignmentIds.Add($row.id) -or $assignmentBindings.ContainsKey($binding)) {
            throw 'Microsoft Graph returned duplicate role assignments for this identity.'
        }
        $assignmentBindings[$binding] = $true
    }
    return $response
}

function Import-AzdEnvironment {
    $values = azd env get-values
    foreach ($line in $values) {
        if ([string]::IsNullOrWhiteSpace($line) -or -not $line.Contains('=')) {
            continue
        }

        $parts = $line.Split('=', 2)
        if ($parts[0] -eq 'GRAPH_NOTIFICATION_URL') { continue }
        $name = $parts[0]
        $value = $parts[1].Trim('"')
        Set-Item -Path "env:$name" -Value $value
    }
}

function Get-ManagementToken {
    if ([string]::IsNullOrWhiteSpace($env:AZURE_SUBSCRIPTION_ID)) {
        throw 'AZURE_SUBSCRIPTION_ID is required to acquire an Azure Resource Manager token.'
    }

    $token = az account get-access-token --subscription $env:AZURE_SUBSCRIPTION_ID --resource https://management.azure.com/ --query accessToken -o tsv
    if ([string]::IsNullOrWhiteSpace($token)) {
        throw 'Unable to acquire an Azure Resource Manager token from Azure CLI.'
    }

    return $token
}

function Invoke-AzureManagementJson {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Method,
        [Parameter(Mandatory = $true)]
        [string]$Uri,
        [Parameter(Mandatory = $false)]
        [object]$Body
    )

    $headers = @{ Authorization = "Bearer $(Get-ManagementToken)" }
    $debugRequests = $env:AZD_POSTPROVISION_DEBUG -eq '1'
    if ($PSBoundParameters.ContainsKey('Body')) {
        $jsonBody = $Body | ConvertTo-Json -Depth 20
        if ($debugRequests) {
            Write-Host "ARM $Method $Uri"
            Write-Host $jsonBody
        }
        return Invoke-RestMethod -Method $Method -Uri $Uri -Headers $headers -Body $jsonBody -ContentType 'application/json'
    }

    if ($debugRequests) {
        Write-Host "ARM $Method $Uri"
    }

    return Invoke-RestMethod -Method $Method -Uri $Uri -Headers $headers
}

function Get-DeploymentLocation {
    if (-not [string]::IsNullOrWhiteSpace($env:AZURE_LOCATION)) {
        return $env:AZURE_LOCATION
    }

    $subscriptionId = $env:AZURE_SUBSCRIPTION_ID
    $resourceGroupName = $env:AZURE_RESOURCE_GROUP
    $uri = "https://management.azure.com/subscriptions/$subscriptionId/resourcegroups/${resourceGroupName}?api-version=2021-04-01"
    $resourceGroup = Invoke-AzureManagementJson -Method Get -Uri $uri
    if ([string]::IsNullOrWhiteSpace($resourceGroup.location)) {
        throw 'Unable to resolve the Azure location for the current resource group.'
    }

    return $resourceGroup.location
}

function Get-TeamsConnectionStatus {
    param(
        [Parameter(Mandatory = $true)]
        [string]$ConnectionName
    )

    $subscriptionId = $env:AZURE_SUBSCRIPTION_ID
    $resourceGroupName = $env:AZURE_RESOURCE_GROUP
    $uri = "https://management.azure.com/subscriptions/$subscriptionId/resourceGroups/$resourceGroupName/providers/Microsoft.Web/connections/${ConnectionName}?api-version=2016-06-01"
    $connection = Invoke-AzureManagementJson -Method Get -Uri $uri
    return ($connection.properties.statuses | Select-Object -First 1).status
}

function Test-TeamsConnectionReady {
    param(
        [Parameter(Mandatory = $false)]
        [string]$ConnectionName,
        [Parameter(Mandatory = $false)]
        [string]$Status
    )

    $readyStatuses = @('Authenticated', 'Connected', 'Ready')
    if (-not $PSBoundParameters.ContainsKey('Status')) {
        $status = Get-TeamsConnectionStatus -ConnectionName $ConnectionName
    }

    return $status -in $readyStatuses
}

function Wait-ForTeamsConnectionAuthorization {
    param(
        [Parameter(Mandatory = $true)]
        [string]$ConnectionName,
        [Parameter(Mandatory = $true)]
        [string]$ConsentUrl
    )

    Write-Warning 'Follow this link to complete the Teams connection setup for the Logic App.'
    Write-Warning 'Use the account that should appear as the sender for messages posted to the Teams channel.'
    Write-Host ''
    Write-Host $ConsentUrl
    Write-Host ''

    while ($true) {
        $response = Read-Host 'Press Enter after completing the browser consent flow, or type skip to exit'
        if ($response.Trim().ToLowerInvariant() -eq 'skip') {
            return $false
        }

        $status = Get-TeamsConnectionStatus -ConnectionName $ConnectionName
        if (Test-TeamsConnectionReady -Status $status) {
            return $true
        }

        $displayStatus = if ([string]::IsNullOrWhiteSpace($status)) { '<unknown>' } else { $status }
        Write-Warning "Teams connection status is '$displayStatus'. Finish the browser consent flow from the link above, then press Enter to check again."
    }
}

function Write-DeploymentSummary {
    param(
        [Parameter(Mandatory = $true)]
        [string]$ConnectionStatus
    )

    Write-Host 'Deployment summary:'
    Write-Host "  Alert Logic App: $($env:LOGIC_APP_NAME)"
    Write-Host "  Lifecycle Logic App: $($env:LIFECYCLE_LOGIC_APP_NAME)"
    Write-Host "  Resource Group: $($env:AZURE_RESOURCE_GROUP)"
    Write-Host "  Teams Connection: $($env:TEAMS_CONNECTION_NAME)"
    Write-Host "  Teams Connection Status: $ConnectionStatus"
}

function Ensure-TeamsConnection {
    param(
        [Parameter(Mandatory = $true)]
        [string]$ConnectionName
    )

    $subscriptionId = $env:AZURE_SUBSCRIPTION_ID
    $resourceGroupName = $env:AZURE_RESOURCE_GROUP
    $location = Get-DeploymentLocation
    $uri = "https://management.azure.com/subscriptions/$subscriptionId/resourceGroups/$resourceGroupName/providers/Microsoft.Web/connections/${ConnectionName}?api-version=2016-06-01"
    $body = @{
        location   = $location
        kind       = 'V1'
        properties = @{
            displayName           = 'Microsoft Teams'
            customParameterValues = @{}
            api                   = @{
                id = "/subscriptions/$subscriptionId/providers/Microsoft.Web/locations/$location/managedApis/teams"
            }
        }
    }

    Invoke-AzureManagementJson -Method Put -Uri $uri -Body $body | Out-Null
}

function Get-TeamsConsentLink {
    param(
        [Parameter(Mandatory = $true)]
        [string]$ConnectionName
    )

    $subscriptionId = $env:AZURE_SUBSCRIPTION_ID
    $resourceGroupName = $env:AZURE_RESOURCE_GROUP
    $location = Get-DeploymentLocation
    $tenantId = $env:TARGET_TENANT_ID
    if ([string]::IsNullOrWhiteSpace($tenantId)) {
        throw 'TARGET_TENANT_ID is required to resolve the signed-in Azure CLI user.'
    }

    $token = az account get-access-token --tenant $tenantId --resource-type ms-graph --query accessToken -o tsv
    if ([string]::IsNullOrWhiteSpace($token)) {
        throw "Unable to acquire a Microsoft Graph token for tenant '$tenantId'."
    }

    $signedInUser = Invoke-RestMethod -Method Get -Uri 'https://graph.microsoft.com/v1.0/me?$select=id' -Headers @{ Authorization = "Bearer $token" }
    if (-not (Test-HealthGuidString $signedInUser.id)) {
        throw 'Unable to resolve the signed-in Azure CLI user object ID.'
    }

    $uri = "https://management.azure.com/subscriptions/$subscriptionId/resourceGroups/$resourceGroupName/providers/Microsoft.Web/connections/${ConnectionName}/listConsentLinks?api-version=2016-06-01"
    $body = @{
        parameters = @(
            @{
                parameterName = 'token'
                redirectUrl   = 'https://portal.azure.com'
                objectId      = $signedInUser.id
                tenantId      = $tenantId
            }
        )
    }

    $response = Invoke-AzureManagementJson -Method Post -Uri $uri -Body $body
    return $response.value | Select-Object -First 1
}

function Ensure-ManagedIdentityGraphRoles {
    param(
        [Parameter(Mandatory = $true)]
        [string]$PrincipalId,
        [Parameter(Mandatory = $true)]
        [string[]]$RoleValues
    )

    $tenantId = $env:TARGET_TENANT_ID
    if ([string]::IsNullOrWhiteSpace($tenantId)) {
        throw 'TARGET_TENANT_ID is required to assign Microsoft Graph roles.'
    }

    $token = az account get-access-token --tenant $tenantId --resource-type ms-graph --query accessToken -o tsv
    if ([string]::IsNullOrWhiteSpace($token)) {
        throw 'Unable to acquire the delegated Microsoft Graph token from Azure CLI for role assignment. Check the selected CLI session and tenant, then run Test-AdministratorPreflight.ps1.'
    }

    $headers = @{ Authorization = "Bearer $token" }

    if (-not (Test-HealthGuidString $PrincipalId)) {
        throw 'Health postprovision: the deployment did not report a valid managed identity principal ID.'
    }

    $graphSp, $principal = Invoke-HealthBootstrapStep -Phase 'Graph service-principal discovery' `
        -Guidance 'Confirm the Azure CLI tenant and delegated application read scope, then verify the exact deployed identity.' -Action {
        $graphAppId = '00000003-0000-0000-c000-000000000000'
        $graph = Invoke-RestMethod -Method Get -Uri "https://graph.microsoft.com/v1.0/servicePrincipals?`$filter=appId eq '$graphAppId'" -Headers $headers
        $workload = Invoke-RestMethod -Method Get -Uri "https://graph.microsoft.com/v1.0/servicePrincipals?`$filter=id eq '$PrincipalId'" -Headers $headers
        if ($graph.value -isnot [System.Collections.IList] -or $graph.value.Count -ne 1 -or $graph.'@odata.nextLink' -or
            -not (Test-HealthGuidString $graph.value[0].appId) -or $graph.value[0].appId -ne $graphAppId -or
            -not (Test-HealthGuidString $graph.value[0].id) -or
            $workload.value -isnot [System.Collections.IList] -or $workload.value.Count -ne 1 -or $workload.'@odata.nextLink' -or
            -not (Test-HealthGuidString $workload.value[0].id) -or $workload.value[0].id -ne $PrincipalId) {
            throw 'Exact Graph and managed identity service principals were not returned.'
        }
        $graph.value[0]
        $workload.value[0]
    }

    $existing = Invoke-HealthBootstrapStep -Phase 'Graph role assignment read' `
        -Guidance 'Confirm the delegated app-role inventory read permission before attempting assignment.' -Action {
        Get-ManagedIdentityGraphAssignments -PrincipalId $principal.id -Headers $headers
    }

    if ($graphSp.appRoles -isnot [System.Collections.IList]) {
        throw 'Health postprovision: Microsoft Graph did not return an application role inventory.'
    }
    foreach ($definition in $graphSp.appRoles) {
        if ($definition.value -isnot [string] -or -not (Test-HealthGuidString $definition.id) -or
            $definition.allowedMemberTypes -isnot [System.Collections.IList] -or
            @($definition.allowedMemberTypes | Where-Object { $_ -isnot [string] }).Count) {
            throw 'Health postprovision: Microsoft Graph returned malformed application role definitions.'
        }
    }
    $plan = foreach ($roleValue in $RoleValues) {
        $roles = @($graphSp.appRoles | Where-Object {
            $_.value -ceq $roleValue -and 'Application' -cin $_.allowedMemberTypes
        })
        if ($roles.Count -ne 1) {
            throw "Health postprovision: Graph role definition is unavailable or ambiguous for $roleValue. Check Microsoft Graph in the selected tenant."
        }
        [pscustomobject] @{ Name = $roleValue; Id = $roles[0].id }
    }

    $submitted = @{}
    foreach ($role in $plan) {
        $roleValue = $role.Name
        $assignment = @($existing.value | Where-Object {
            $_.principalId -eq $principal.id -and $_.resourceId -eq $graphSp.id -and $_.appRoleId -eq $role.id
        })
        if ($assignment.Count -eq 1) {
            Write-Host "Managed identity $PrincipalId already has $roleValue."
            continue
        }

        $jsonBody = @{
            principalId = $principal.id
            resourceId  = $graphSp.id
            appRoleId   = $role.id
        } | ConvertTo-Json -Depth 20

        Invoke-HealthBootstrapStep -Phase "Graph application role assignment ($roleValue)" `
            -Guidance 'Verify Azure CLI delegated Application.Read.All and AppRoleAssignment.ReadWrite.All and effective Privileged Role Administrator or Global Administrator authority. Reconcile the exact role before rerunning an uncertain write.' -Action {
            Invoke-RestMethod -Method Post -Uri "https://graph.microsoft.com/v1.0/servicePrincipals/$($principal.id)/appRoleAssignments" -Headers $headers -Body $jsonBody -ContentType 'application/json' | Out-Null
        }
        $submitted[$roleValue] = $role.id
    }

    if ($submitted.Count) {
        try { $confirmed = Get-ManagedIdentityGraphAssignments -PrincipalId $principal.id -Headers $headers }
        catch {
            Write-Warning 'Graph accepted assignment submission, but readback is unavailable. Verify the exact workload role before relying on it. No write was retried.'
            return
        }
        foreach ($roleValue in $submitted.Keys) {
            $assigned = @($confirmed.value | Where-Object {
                $_.principalId -eq $principal.id -and $_.resourceId -eq $graphSp.id -and $_.appRoleId -eq $submitted[$roleValue]
            })
            if ($assigned.Count -eq 1) {
                Write-Host "Verified $roleValue on managed identity $PrincipalId."
            }
            else {
                Write-Warning "Graph did not confirm exactly one $roleValue assignment after submission. Verify the exact role and allow for propagation before relying on it. No write was retried."
            }
        }
    }
}

Import-AzdEnvironment

if ([string]::IsNullOrWhiteSpace($env:LOGIC_APP_NAME)) {
    throw 'LOGIC_APP_NAME was not found in the azd environment. Run azd provision first.'
}

Invoke-HealthBootstrapStep -Phase 'Azure Teams connection setup' `
    -Guidance 'Check Azure RBAC and the exact subscription, resource group and connection.' -Action {
    Ensure-TeamsConnection -ConnectionName $env:TEAMS_CONNECTION_NAME
}
$consentLink = Invoke-HealthBootstrapStep -Phase 'Teams consent-link request' `
    -Guidance 'Verify the signed-in Azure CLI user can resolve Graph /me in the selected tenant and request a consent link for the exact connection through ARM.' -Action {
    Get-TeamsConsentLink -ConnectionName $env:TEAMS_CONNECTION_NAME
}

if ($null -ne $consentLink -and $consentLink.status -ne 'Authenticated' -and -not [string]::IsNullOrWhiteSpace($consentLink.link)) {
    $authorized = Invoke-HealthBootstrapStep -Phase 'Teams browser authorization status' `
        -Guidance 'Check the exact Teams API connection in Azure and complete its supported authorization as the designated sender.' -Action {
        Wait-ForTeamsConnectionAuthorization -ConnectionName $env:TEAMS_CONNECTION_NAME -ConsentUrl $consentLink.link
    }
    if (-not $authorized) {
        Write-Warning 'Teams connection authorization was skipped. Rerun: azd hooks run postprovision'
        return
    }
}

Ensure-ManagedIdentityGraphRoles -PrincipalId $env:LOGIC_APP_PRINCIPAL_ID -RoleValues @('HealthMonitoringAlert.Read.All')
Ensure-ManagedIdentityGraphRoles -PrincipalId $env:LIFECYCLE_LOGIC_APP_PRINCIPAL_ID -RoleValues @('HealthMonitoringAlertConfig.ReadWrite.All')

try { $connectionStatus = Get-TeamsConnectionStatus -ConnectionName $env:TEAMS_CONNECTION_NAME }
catch { $connectionStatus = $null }
if ([string]::IsNullOrWhiteSpace($connectionStatus)) { $connectionStatus = 'Unknown' }
Write-DeploymentSummary -ConnectionStatus $connectionStatus

if (-not (Test-TeamsConnectionReady -Status $connectionStatus)) {
    Write-Warning 'Teams connection readiness is incomplete. Check entitlement, channel access and supported browser authorization for the designated sender on the exact connection. Do not infer readiness from this run.'
}
Write-Host 'Graph subscription creation and renewal are handled by the lifecycle workflow managed identity. Verify its Graph readback and recipient receipt separately.'
