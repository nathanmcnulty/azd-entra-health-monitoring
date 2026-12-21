BeforeAll {
    $script:postprovision = Join-Path (Split-Path $PSScriptRoot -Parent) 'scripts/postprovision.ps1'
    function global:az {
        if ($args[0] -ne 'account' -or $args[1] -ne 'get-access-token') { throw 'Unexpected Azure CLI command.' }
        'synthetic-token'
    }
    function global:azd {
        if ($args[0] -ne 'env' -or $args[1] -ne 'get-values') { throw 'Unexpected azd command.' }
        foreach ($key in $global:HealthPostprovisionFixtureInputs.Keys) { "$key=$($global:HealthPostprovisionFixtureInputs[$key])" }
    }
}

AfterAll {
    Remove-Item Function:global:az, Function:global:azd -ErrorAction SilentlyContinue
    Remove-Variable -Name HealthPostprovisionFixtureInputs -Scope Global -ErrorAction SilentlyContinue
}

Describe 'Health diagnostics through maintained postprovision' {
    BeforeEach {
        $script:inputs = @{
            AZURE_SUBSCRIPTION_ID = '22222222-2222-4222-8222-222222222222'
            AZURE_RESOURCE_GROUP = 'rg-fixture'
            AZURE_LOCATION = 'eastus2'
            AZD_POSTPROVISION_DEBUG = '0'
            TEAMS_CONNECTION_NAME = 'teams-fixture'
            TARGET_TENANT_ID = '11111111-1111-4111-8111-111111111111'
            LOGIC_APP_NAME = 'la-alert-fixture'
            LIFECYCLE_LOGIC_APP_NAME = 'la-lifecycle-fixture'
            LOGIC_APP_PRINCIPAL_ID = '33333333-3333-4333-8333-333333333333'
            LIFECYCLE_LOGIC_APP_PRINCIPAL_ID = '44444444-4444-4444-8444-444444444444'
        }
        $global:HealthPostprovisionFixtureInputs = $script:inputs
        $script:oldEnv = @{}
        foreach ($key in $script:inputs.Keys) { $script:oldEnv[$key] = [Environment]::GetEnvironmentVariable($key) }
        $script:graphSpId = '55555555-5555-4555-8555-555555555555'
        $script:roleMap = @{ 'HealthMonitoringAlert.Read.All' = '77777777-7777-4777-8777-777777777777'; 'HealthMonitoringAlertConfig.ReadWrite.All' = '88888888-8888-4888-8888-888888888888' }
        $script:consent = [pscustomobject] @{ status = 'Unavailable'; link = $null }
        $script:connectionState = 'Error'

        Mock Write-Host {}
        Mock Read-Host { 'skip' }
        $global:HealthPostFixture = @{
            Inputs = $script:inputs; GraphSpId = $script:graphSpId; Assignments = @{}; RoleMap = $script:roleMap
            Consent = $script:consent; ConnectionState = $script:connectionState; DenyAssignment = $false
            Paginate = $false; Lag = $false; ArrayDiscoveryId = $false; ArrayRoleId = $false; Calls = [Collections.Generic.List[object]]::new()
        }
        function global:Invoke-RestMethod {
            param($Method, $Uri, $Headers, $Body, $ContentType)
            $fixture = $global:HealthPostFixture
            $fixture.Calls.Add(@{ Method = $Method; Uri = $Uri })
            $Headers.Authorization | Should -Be 'Bearer synthetic-token'
            $http = [uri] $Uri
            $verb = $Method.ToString()
            if ($http.Host -eq 'management.azure.com') {
                $http.AbsolutePath | Should -BeLike "*/subscriptions/$($fixture.inputs.AZURE_SUBSCRIPTION_ID)/resourceGroups/$($fixture.inputs.AZURE_RESOURCE_GROUP)/providers/Microsoft.Web/connections/$($fixture.inputs.TEAMS_CONNECTION_NAME)*"
                if ($verb -eq 'Put') { return }
                if ($verb -eq 'Post' -and $http.AbsolutePath.EndsWith('/listConsentLinks')) {
                    return [pscustomobject] @{ value = @($fixture.consent) }
                }
                if ($verb -eq 'Get') {
                    return [pscustomobject] @{ properties = [pscustomobject] @{ statuses = @([pscustomobject] @{ status = $fixture.connectionState }) } }
                }
            }
            if ($http.Host -eq 'graph.microsoft.com') {
                if ($verb -eq 'Get' -and $http.AbsolutePath -eq '/v1.0/me') {
                    return [pscustomobject] @{ id = '66666666-6666-4666-8666-666666666666' }
                }
                if ($verb -eq 'Get' -and $http.AbsolutePath -eq '/v1.0/servicePrincipals') {
                    $query = [Uri]::UnescapeDataString($http.Query)
                    if ($query -match "appId eq '([^']+)'") {
                        return [pscustomobject] @{ value = @([pscustomobject] @{
                            appId = $Matches[1]; id = if ($fixture.ArrayDiscoveryId) { ,@($fixture.GraphSpId) } else { $fixture.GraphSpId }
                            appRoles = @($fixture.roleMap.GetEnumerator() | ForEach-Object {
                                [pscustomobject] @{ value = $_.Key; id = if ($fixture.ArrayRoleId) { ,@($_.Value) } else { $_.Value }; allowedMemberTypes = @('Application') }
                            })
                        }) }
                    }
                    if ($query -match "id eq '([^']+)'") { return [pscustomobject] @{ value = @([pscustomobject] @{ id = $Matches[1] }) } }
                }
                if ($http.AbsolutePath -match '^/v1.0/servicePrincipals/([^/]+)/appRoleAssignments$') {
                    $principal = $Matches[1]
                    if ($verb -eq 'Get') {
                        if ($fixture.paginate) { return [pscustomobject] @{ value = @(); '@odata.nextLink' = 'more' } }
                        $items = if (-not $fixture.lag -and $fixture.assignments.ContainsKey($principal)) { $fixture.assignments[$principal] }
                        return [pscustomobject] @{ value = @($items | Where-Object { $null -ne $_ }) }
                    }
                    if ($verb -eq 'Post') {
                        if ($fixture.denyAssignment) {
                            $failure = [InvalidOperationException]::new('SENSITIVE SYNTHETIC RESPONSE')
                            $failure | Add-Member -NotePropertyName Response -NotePropertyValue ([pscustomobject] @{ StatusCode = 403 })
                            throw $failure
                        }
                        $body = $Body | ConvertFrom-Json
                        $body.principalId | Should -Be $principal
                        $body.resourceId | Should -Be $fixture.graphSpId
                        $expected = if ($principal -eq $fixture.inputs.LOGIC_APP_PRINCIPAL_ID) { '77777777-7777-4777-8777-777777777777' } else { '88888888-8888-4888-8888-888888888888' }
                        $body.appRoleId | Should -Be $expected
                        $body | Add-Member -NotePropertyName id -NotePropertyValue ('opaque_' + $body.appRoleId.Replace('-', ''))
                        $fixture.assignments[$principal] = $body
                        return
                    }
                }
            }
            throw "Unexpected synthetic REST request: $verb $($http.Host)$($http.AbsolutePath)"
        }
    }

    AfterEach {
        Remove-Item Function:global:Invoke-RestMethod -ErrorAction SilentlyContinue
        Remove-Variable -Name HealthPostFixture -Scope Global -ErrorAction SilentlyContinue
        foreach ($key in $script:oldEnv.Keys) { [Environment]::SetEnvironmentVariable($key, $script:oldEnv[$key]) }
    }

    It 'reports missing connector readiness and reads back both exact app roles' {
        $captured = @(& $script:postprovision 3>&1 | Where-Object { $_ -is [System.Management.Automation.WarningRecord] })
        $captured.Message -join ' ' | Should -Match 'Teams connection readiness is incomplete'
        @($global:HealthPostFixture.Calls | Where-Object { $_.Method -eq 'Post' -and $_.Uri -like '*/appRoleAssignments' }).Count | Should -Be 2
        @($global:HealthPostFixture.Calls | Where-Object { $_.Method -eq 'Get' -and $_.Uri -like '*/appRoleAssignments?*' }).Count | Should -Be 4
    }

    It 'keeps connector consent skip before all Graph app-role writes' {
        $global:HealthPostFixture.consent = [pscustomobject] @{ status = 'Pending'; link = 'https://example.invalid/consent' }
        & $script:postprovision 3>&1 | Out-Null
        Should -Invoke Read-Host -Exactly 1
        @($global:HealthPostFixture.Calls | Where-Object { $_.Uri -like '*/appRoleAssignments*' }).Count | Should -Be 0
    }

    It 'returns a redacted Graph assignment 403 and sends the failing write only once' {
        $global:HealthPostFixture.denyAssignment = $true
        $errorMessage = try { & $script:postprovision; throw 'Expected a failure' } catch { $_.Exception.Message }
        $errorMessage | Should -Match 'Graph application role assignment .*HTTP 403.*AppRoleAssignment.ReadWrite.All'
        $errorMessage | Should -Not -Match 'SENSITIVE SYNTHETIC RESPONSE|synthetic-token'
        @($global:HealthPostFixture.Calls | Where-Object { $_.Method -eq 'Post' -and $_.Uri -like '*/appRoleAssignments' }).Count | Should -Be 1
    }

    It 'does not post when the role inventory is incomplete' {
        $global:HealthPostFixture.paginate = $true
        { & $script:postprovision } | Should -Throw '*Graph role assignment read failed*'
        @($global:HealthPostFixture.Calls | Where-Object { $_.Method -eq 'Post' -and $_.Uri -like '*/appRoleAssignments' }).Count | Should -Be 0
    }

    It 'warns when the write is not visible and never retries that POST' {
        $global:HealthPostFixture.lag = $true
        $captured = @(& $script:postprovision 3>&1 | Where-Object { $_ -is [System.Management.Automation.WarningRecord] })
        @($captured.Message | Where-Object { $_ -like '*did not confirm exactly one*' }).Count | Should -Be 2
        @($global:HealthPostFixture.Calls | Where-Object { $_.Method -eq 'Post' -and $_.Uri -like '*/appRoleAssignments' }).Count | Should -Be 2
    }

    It 'rejects provider array IDs before submitting roles' {
        $global:HealthPostFixture.ArrayDiscoveryId = $true
        { & $script:postprovision } | Should -Throw '*Graph service-principal discovery failed*'
        $global:HealthPostFixture.ArrayDiscoveryId = $false
        $global:HealthPostFixture.ArrayRoleId = $true
        { & $script:postprovision } | Should -Throw '*malformed application role definitions*'
        @($global:HealthPostFixture.Calls | Where-Object { $_.Method -eq 'Post' -and $_.Uri -like '*/appRoleAssignments' }).Count | Should -Be 0
    }

    It 'refuses malformed and ambiguous assignment inventory before writes' {
        $id = $script:inputs.LOGIC_APP_PRINCIPAL_ID
        $row = [pscustomobject] @{
            id = 'aBc_3kZjWQ-testOpaqueId'; principalId = @($id); resourceId = $script:graphSpId
            appRoleId = '77777777-7777-4777-8777-777777777777'
        }
        $global:HealthPostFixture.Assignments[$id] = $row
        { & $script:postprovision } | Should -Throw '*Graph role assignment read failed*'
        $row.principalId = $id
        $duplicate = $row.PSObject.Copy()
        $duplicate.id = 'another-opaque_1'
        $global:HealthPostFixture.Assignments[$id] = @($row, $duplicate)
        { & $script:postprovision } | Should -Throw '*Graph role assignment read failed*'
        $duplicate.id = $row.id
        $duplicate.appRoleId = 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa'
        { & $script:postprovision } | Should -Throw '*Graph role assignment read failed*'
        @($global:HealthPostFixture.Calls | Where-Object { $_.Method -eq 'Post' -and $_.Uri -like '*/appRoleAssignments' }).Count | Should -Be 0
    }

    It 'keeps existing matching app assignments and does not repeat writes' {
        $global:HealthPostFixture.assignments[$script:inputs.LOGIC_APP_PRINCIPAL_ID] = [pscustomobject] @{
            id = 'aBc_3kZjWQ-testOpaqueId'; principalId = $script:inputs.LOGIC_APP_PRINCIPAL_ID; resourceId = $script:graphSpId; appRoleId = '77777777-7777-4777-8777-777777777777'
        }
        $global:HealthPostFixture.assignments[$script:inputs.LIFECYCLE_LOGIC_APP_PRINCIPAL_ID] = [pscustomobject] @{
            id = 'separate_opaque-99'; principalId = $script:inputs.LIFECYCLE_LOGIC_APP_PRINCIPAL_ID; resourceId = $script:graphSpId; appRoleId = '88888888-8888-4888-8888-888888888888'
        }
        & $script:postprovision 3>&1 | Out-Null
        @($global:HealthPostFixture.Calls | Where-Object { $_.Method -eq 'Post' -and $_.Uri -like '*/appRoleAssignments' }).Count | Should -Be 0
    }
}
