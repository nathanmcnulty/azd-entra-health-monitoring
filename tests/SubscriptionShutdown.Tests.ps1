BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '../scripts/Health.Administrator.psm1')
    $preflight = Join-Path $PSScriptRoot '../scripts/Test-AdministratorPreflight.ps1'
    $shutdown = Join-Path $PSScriptRoot '../scripts/Test-SubscriptionShutdown.ps1'
    function New-Response($Body, $Status = 200) {
        [pscustomobject] @{ StatusCode = $Status; Content = ConvertTo-Json -InputObject $Body -Depth 10 -Compress }
    }
}

Describe 'Health pre-down subscription verification' {
    BeforeEach {
        $target = @{
            TenantId = '00000000-0000-0000-0000-000000000001'
            SubscriptionId = '00000000-0000-0000-0000-000000000002'
            LifecyclePrincipalId = '00000000-0000-0000-0000-000000000003'
            GraphSubscriptionId = '00000000-0000-0000-0000-000000000004'
            ResourceGroup = 'health-fixture'
            EnvironmentName = 'fixture'
        }
        $lifecycleId = "/subscriptions/$($target.SubscriptionId)/resourceGroups/health-fixture/providers/Microsoft.Logic/workflows/la-graph-subscription-management"
        $global:HealthShutdownTestFixture = @{
            Target = $target
            LifecycleId = $lifecycleId
            Workflow = @{
                id = $lifecycleId
                tags = @{ 'entra-health-env' = 'fixture' }
                identity = @{ type = 'SystemAssigned'; tenantId = $target.TenantId; principalId = $target.LifecyclePrincipalId }
                properties = @{ state = 'Disabled'; version = '01'; changedTime = '2026-12-22T00:00:00Z' }
            }
            Runs = @{ value = @(@{ id = "$lifecycleId/runs/run-1"; properties = @{ status = 'Succeeded' } }) }
            RunReads = 0
            ChangeRuns = $false
            Graph = @{ value = @() }
            GraphLast = @{ value = @() }
            GraphRaw = $null
            RunsLast = @{ value = @() }
            RunsRaw = $null
            ExactStatus = 404
            Exact = @{ error = @{ code = 'ResourceNotFound'; message = 'synthetic-provider-detail' } }
            ExactRaw = $null
            Claims = @{
                tid = $target.TenantId
                aud = 'https://graph.microsoft.com'
                scp = 'Subscription.Read.All HealthMonitoringAlertConfig.Read.All'
                wids = @('62e90394-69f5-4237-9190-012177145e10')
            }
            ArmToken = 'synthetic-arm-token'
            LifecycleReads = 0
            ChangeWorkflow = $false
        }

        $azMock = {
            $global:LASTEXITCODE = 0
            if ($args[1] -eq 'show') {
                ConvertTo-Json -Compress @{
                    id = $global:HealthShutdownTestFixture.Target.SubscriptionId
                    tenantId = $global:HealthShutdownTestFixture.Target.TenantId
                    state = 'Enabled'
                    environmentName = 'AzureCloud'
                }
            } elseif ($args -contains 'https://management.azure.com/') { $global:HealthShutdownTestFixture.ArmToken }
            elseif ($args -contains 'https://graph.microsoft.com/') {
                $json = ConvertTo-Json $global:HealthShutdownTestFixture.Claims -Depth 8 -Compress
                $part = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($json)).TrimEnd('=').Replace('+', '-').Replace('/', '_')
                "fake.$part.signature"
            } else { throw 'Unexpected synthetic CLI invocation.' }
        }

        Mock az -MockWith $azMock
        Mock az -ModuleName Health.Administrator -MockWith $azMock

        Mock Invoke-WebRequest {
            if ($Method -ne 'Get' -or $MaximumRedirection -ne 0) { throw 'Unexpected HTTP method or redirection policy.' }
            switch -CaseSensitive ($Uri.AbsolutePath) {
                "/subscriptions/$($global:HealthShutdownTestFixture.Target.SubscriptionId)" {
                    return New-Response @{
                        subscriptionId = $global:HealthShutdownTestFixture.Target.SubscriptionId
                        tenantId = $global:HealthShutdownTestFixture.Target.TenantId
                        state = 'Enabled'
                    }
                }
                $global:HealthShutdownTestFixture.LifecycleId {
                    $global:HealthShutdownTestFixture.LifecycleReads++
                    if ($global:HealthShutdownTestFixture.ChangeWorkflow -and $global:HealthShutdownTestFixture.LifecycleReads -eq 2) {
                        $global:HealthShutdownTestFixture.Workflow.properties.version = '02'
                    }
                    return New-Response $global:HealthShutdownTestFixture.Workflow
                }
                "$($global:HealthShutdownTestFixture.LifecycleId)/runs" {
                    if ($Uri.Query -like '*%24skiptoken=*') {
                        return New-Response $global:HealthShutdownTestFixture.RunsLast
                    }
                    if ($global:HealthShutdownTestFixture.RunsRaw) {
                        return [pscustomobject] @{ StatusCode = 200; Content = $global:HealthShutdownTestFixture.RunsRaw }
                    }
                    $global:HealthShutdownTestFixture.RunReads++
                    if ($global:HealthShutdownTestFixture.ChangeRuns -and $global:HealthShutdownTestFixture.RunReads -eq 2) {
                        $global:HealthShutdownTestFixture.Runs.value[0].id += '-new'
                    }
                    return New-Response $global:HealthShutdownTestFixture.Runs
                }
                '/beta/subscriptions' {
                    if ($Uri.Query -cin @('?%24skiptoken=opaque%3D%26%2B','?%24skip=2')) { return New-Response $global:HealthShutdownTestFixture.GraphLast }
                    if ($global:HealthShutdownTestFixture.GraphRaw) {
                        return [pscustomobject] @{ StatusCode = 200; Content = $global:HealthShutdownTestFixture.GraphRaw }
                    }
                    return New-Response $global:HealthShutdownTestFixture.Graph
                }
                "/beta/subscriptions/$($global:HealthShutdownTestFixture.Target.GraphSubscriptionId)" {
                    if ($null -ne $global:HealthShutdownTestFixture.ExactRaw) {
                        return [pscustomobject] @{
                            StatusCode = $global:HealthShutdownTestFixture.ExactStatus
                            Content = $global:HealthShutdownTestFixture.ExactRaw
                        }
                    }
                    return New-Response $global:HealthShutdownTestFixture.Exact $global:HealthShutdownTestFixture.ExactStatus
                }
                default { throw 'Unexpected synthetic HTTP route.' }
            }
        }
    }

    AfterEach {
        Remove-Variable HealthShutdownTestFixture -Scope Global -ErrorAction SilentlyContinue
    }

    It 'separates provisioning, subscription ownership and pre-down Graph inventory in the admin flow' {
        $fixture = $global:HealthShutdownTestFixture
        $operator = '00000000-0000-0000-0000-000000000010'
        $inventoryReader = '00000000-0000-0000-0000-000000000011'
        $cliClient = '04b07795-8ddb-461a-bbee-02f9e1bf7b46'
        $arm = @{ tid = $target.TenantId; oid = $operator; aud = 'https://management.azure.com/'; appid = $cliClient }
        $part = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes(($arm | ConvertTo-Json -Compress))).TrimEnd('=').Replace('+', '-').Replace('/', '_')
        $fixture.ArmToken = "fake.$part.signature"

        Mock Invoke-RestMethod {
            if ($Method -ne 'Get' -or $Uri -notlike 'https://management.azure.com/subscriptions/*') { throw 'Unexpected provider call during preflight.' }
            [pscustomobject] @{
                subscriptionId = $global:HealthShutdownTestFixture.Target.SubscriptionId
                tenantId = $global:HealthShutdownTestFixture.Target.TenantId
                state = 'Enabled'
            }
        } -ModuleName Health.Administrator

        $inventoryClaims = $fixture.Claims.Clone()
        $fixture.Claims.oid = $operator
        $fixture.Claims.appid = $cliClient
        $fixture.Claims.scp = 'Application.Read.All AppRoleAssignment.ReadWrite.All'
        $fixture.Claims.wids = @('e8611ab8-c189-46e8-94e1-60213ab1f814')
        $teams = "https://teams.microsoft.com/l/channel/19%3Atest%40thread.tacv2/General?groupId=$operator&tenantId=$($target.TenantId)"
        $report = & $preflight -TenantId $target.TenantId -SubscriptionId $target.SubscriptionId -TeamsChannelLink $teams
        ($report | Where-Object Check -eq GraphDelegatedScopes).Status | Should -Be 'Passed'
        ($report | Where-Object Check -eq GraphShutdownInventory).Status | Should -Be 'Missing'
        Should -Invoke Invoke-RestMethod -ModuleName Health.Administrator -Times 1 -Exactly

        { & $shutdown @target } | Should -Throw '*cross-application inventory*'
        Should -Invoke Invoke-WebRequest -Times 0 -Exactly -ParameterFilter { $Uri.Host -eq 'graph.microsoft.com' }

        # Cross-application reads use a distinct already authorized delegated operator.
        $fixture.Claims = $inventoryClaims
        $fixture.Claims.oid = $inventoryReader
        $fixture.Claims.appid = $cliClient
        $fixture.Graph.value = @(@{
            id = $target.GraphSubscriptionId
            resource = '/reports/healthmonitoring/alerts'
            creatorId = $target.LifecyclePrincipalId
        })
        { & $shutdown @target } | Should -Throw '*recorded Graph subscription is still listed*'
        $fixture.Graph.value = @()
        $fixture.ExactStatus = 403
        { & $shutdown @target } | Should -Throw '*Exact Graph subscription read returned HTTP 403*'
        $fixture.ExactStatus = 404
        $receipt = & $shutdown @target
        $receipt.Result | Should -Be 'OwnerBoundAbsenceObserved'
        $receipt.LifecyclePrincipalId | Should -Be $target.LifecyclePrincipalId
        $receipt.LifecyclePrincipalId | Should -Not -Be $inventoryReader
        $receipt.LifecyclePrincipalId | Should -Not -Be $operator
    }

    It 'observes owner-bound absence with a terminal run, complete listing, and exact 404' {
        $receipt = & $shutdown @target
        $receipt.Result | Should -BeExactly 'OwnerBoundAbsenceObserved'
        $receipt.LifecyclePrincipalId | Should -Be $target.LifecyclePrincipalId
        $receipt.GraphSubscriptionId | Should -Be $target.GraphSubscriptionId
        $receipt.LifecycleWorkflowId | Should -BeExactly $lifecycleId
        ($receipt | ConvertTo-Json) | Should -Not -Match 'synthetic-|signature|clientState|notificationUrl'
        Should -Invoke Invoke-WebRequest -Times 7 -Exactly
    }

    It 'rejects a stale original principal before Graph access' {
        $global:HealthShutdownTestFixture.Workflow.identity.principalId = '00000000-0000-0000-0000-000000000099'
        { & $shutdown @target } | Should -Throw '*original system-assigned owner*'
        Should -Invoke Invoke-WebRequest -Times 0 -Exactly -ParameterFilter { $Uri.Host -eq 'graph.microsoft.com' }
    }

    It 'rejects an enabled workflow before Graph access' {
        $global:HealthShutdownTestFixture.Workflow.properties.state = 'Enabled'
        { & $shutdown @target } | Should -Throw '*Disable the exact lifecycle workflow*'
        Should -Invoke Invoke-WebRequest -Times 0 -Exactly -ParameterFilter { $Uri.Host -eq 'graph.microsoft.com' }
    }

    It 'blocks <Status> runs' -ForEach @(
        @{ Status = 'Running' }, @{ Status = 'Waiting' }, @{ Status = 'Suspended' }, @{ Status = @('Succeeded') }
    ) {
        $global:HealthShutdownTestFixture.Runs.value[0].properties.status = $Status
        { & $shutdown @target } | Should -Throw '*have not drained*'
        Should -Invoke Invoke-WebRequest -Times 0 -Exactly -ParameterFilter { $Uri.Host -eq 'graph.microsoft.com' }
    }

    It 'requires evidence of existing cross-app visibility before listing' {
        $global:HealthShutdownTestFixture.Claims.wids = @()
        { & $shutdown @target } | Should -Throw '*cross-application inventory*'
        Should -Invoke Invoke-WebRequest -Times 0 -Exactly -ParameterFilter { $Uri.Host -eq 'graph.microsoft.com' }
    }

    It 'refuses a singleton top-level claims array' {
        $global:HealthShutdownTestFixture.Claims = ,$global:HealthShutdownTestFixture.Claims
        { & $shutdown @target } | Should -Throw '*cross-application inventory*'
        Should -Invoke Invoke-WebRequest -Times 0 -Exactly -ParameterFilter { $Uri.Host -eq 'graph.microsoft.com' }
    }

    It 'fails closed on an exact-ID read returning HTTP <Status>' -ForEach @(
        @{ Status = 401 }, @{ Status = 403 }, @{ Status = 429 }, @{ Status = 503 }
    ) {
        $global:HealthShutdownTestFixture.ExactStatus = $Status
        { & $shutdown @target } | Should -Throw "*Exact Graph subscription read returned HTTP $Status*"
    }

    It 'fails when the exact ID still resolves even after an empty inventory' {
        $global:HealthShutdownTestFixture.ExactStatus = 200
        $global:HealthShutdownTestFixture.Exact = @{ id = $target.GraphSubscriptionId }
        { & $shutdown @target } | Should -Throw '*still returns the recorded subscription*'
    }

    It 'blocks a recorded ID found on a subsequent Graph page even if represented as a different resource' {
        $global:HealthShutdownTestFixture.Graph['@odata.nextLink'] = 'https://graph.microsoft.com/beta/subscriptions?%24skiptoken=opaque%3D%26%2B'
        $global:HealthShutdownTestFixture.GraphLast.value = @(@{ id = $target.GraphSubscriptionId; resource = '/users' })
        { & $shutdown @target } | Should -Throw '*recorded Graph subscription is still listed*'
        Should -Invoke Invoke-WebRequest -Times 0 -Exactly -ParameterFilter { $Uri.AbsolutePath -like '/beta/subscriptions/*' }
    }

    It 'follows Graph continuation even when ordinary Keys metadata shadows the dictionary' {
        $fixture = $global:HealthShutdownTestFixture
        $fixture.Graph['Keys'] = @()
        $fixture.Graph['@odata.nextLink'] = 'https://graph.microsoft.com/beta/subscriptions?%24skiptoken=opaque%3D%26%2B'
        $fixture.GraphLast.value = @(@{
            id = '00000000-0000-0000-0000-000000000005'
            resource = '/reports/healthmonitoring/alerts'
            creatorId = $target.LifecyclePrincipalId
        })
        { & $shutdown @target } | Should -Throw '*created by the selected lifecycle owner*'
        Should -Invoke Invoke-WebRequest -Times 0 -Exactly -ParameterFilter { $Uri.AbsolutePath -like '/beta/subscriptions/*' }
    }

    It 'follows ARM continuation even when ordinary Keys metadata shadows the dictionary' {
        $fixture = $global:HealthShutdownTestFixture
        $fixture.Runs['Keys'] = @()
        $fixture.Runs['nextLink'] = "https://management.azure.com$lifecycleId/runs?api-version=2019-05-01&%24skiptoken=opaque%3D%26%2B"
        $fixture.RunsLast.value = @(@{ id = "$lifecycleId/runs/late-run"; properties = @{ status = 'Running' } })
        { & $shutdown @target } | Should -Throw '*Lifecycle runs have not drained*'
        Should -Invoke Invoke-WebRequest -Times 0 -Exactly -ParameterFilter { $Uri.Host -eq 'graph.microsoft.com' }
    }

    It 'completes a Graph offset page with harmless Keys metadata and a documented error envelope' {
        $fixture = $global:HealthShutdownTestFixture
        $fixture.Graph['Keys'] = 'ordinary metadata'
        $fixture.Graph['@odata.nextLink'] = 'https://graph.microsoft.com/beta/subscriptions?%24skip=2'
        $fixture.Exact.error.code = 'itemNotFound'
        (& $shutdown @target).Result | Should -BeExactly 'OwnerBoundAbsenceObserved'
        Should -Invoke Invoke-WebRequest -Times 1 -Exactly -ParameterFilter { $Uri.Query -ceq '?%24skip=2' }
    }

    It 'refuses an ambiguous exact-ID 404 with <Kind>' -ForEach @(
        @{ Kind = 'an HTML response'; Json = '<html>Not found</html>' }
        @{ Kind = 'an empty response'; Json = '' }
        @{ Kind = 'an error without a machine code'; Json = '{"error":{"message":"synthetic"}}' }
        @{ Kind = 'an array-valued error code'; Json = '{"error":{"code":["ResourceNotFound"]}}' }
        @{ Kind = 'duplicate error codes'; Json = '{"error":{"code":"ResourceNotFound","code":"ambiguous"}}' }
        @{ Kind = 'a missing error message'; Json = '{"error":{"code":"ResourceNotFound"}}' }
        @{ Kind = 'an array-valued error message'; Json = '{"error":{"code":"ResourceNotFound","message":["synthetic"]}}' }
    ) {
        $global:HealthShutdownTestFixture.ExactRaw = $Json
        { & $shutdown @target } | Should -Throw '*HTTP 404*'
    }

    It 'blocks another health subscription belonging to the original principal' {
        $global:HealthShutdownTestFixture.Graph.value = @(@{
            id = '00000000-0000-0000-0000-000000000005'
            resource = '/reports/healthmonitoring/alerts'
            creatorId = $target.LifecyclePrincipalId
        })
        { & $shutdown @target } | Should -Throw '*created by the selected lifecycle owner*'
    }

    It 'blocks an out-of-scope continuation before disclosing any token to a second host' {
        $global:HealthShutdownTestFixture.Graph['@odata.nextLink'] = 'https://example.invalid/beta/subscriptions?page=2'
        { & $shutdown @target } | Should -Throw '*out-of-scope continuation*'
        Should -Invoke Invoke-WebRequest -Times 0 -Exactly -ParameterFilter { $Uri.Host -eq 'example.invalid' }
    }

    It 'handles an ARM continuation with the original API version and an opaque encoded cursor' {
        $global:HealthShutdownTestFixture.Runs['nextLink'] =
            "https://management.azure.com$lifecycleId/runs?api-version=2019-05-01&%24skiptoken=opaque%3D%26%2B"
        $receipt = & $shutdown @target
        $receipt.Result | Should -BeExactly 'OwnerBoundAbsenceObserved'
        Should -Invoke Invoke-WebRequest -Times 2 -Exactly -ParameterFilter { $Uri.Query -like '*%24skiptoken=*' }
    }

    It 'refuses a scope-changing ARM filter before following a continuation' {
        $global:HealthShutdownTestFixture.Runs['nextLink'] =
            "https://management.azure.com$lifecycleId/runs?api-version=2019-05-01&%24skiptoken=cursor&%24filter=Status%20eq%20%27Succeeded%27"
        { & $shutdown @target } | Should -Throw '*out-of-scope continuation*'
        Should -Invoke Invoke-WebRequest -Times 0 -Exactly -ParameterFilter { $Uri.Query -like '*%24filter=*' }
    }

    It 'refuses an ambiguous <Collection> continuation' -ForEach @(
        @{ Collection = 'Runs'; Key = 'nextLink' }, @{ Collection = 'Graph'; Key = '@odata.nextLink' }
    ) {
        $global:HealthShutdownTestFixture[$Collection][$Key] = $null
        { & $shutdown @target } | Should -Throw '*out-of-scope continuation*'
    }

    It 'refuses a <Collection> error envelope even with a value array' -ForEach @(
        @{ Collection = 'Runs' }, @{ Collection = 'Graph' }
    ) {
        $global:HealthShutdownTestFixture[$Collection].error = @{ message = 'do-not-report-provider-body' }
        { & $shutdown @target } | Should -Throw '*invalid or ambiguous JSON*'
    }

    It 'refuses competing continuation fields in a Graph response' {
        $global:HealthShutdownTestFixture.Graph.nextLink = 'https://graph.microsoft.com/beta/subscriptions?%24skip=2'
        { & $shutdown @target } | Should -Throw '*ambiguous continuation*'
    }

    It 'rejects a duplicate Graph envelope property before interpreting absence' {
        $global:HealthShutdownTestFixture.GraphRaw = '{"value":[],"value":[]}'
        { & $shutdown @target } | Should -Throw '*invalid or ambiguous JSON*'
    }

    It 'refuses a Graph continuation with a second decoded cursor value' {
        $global:HealthShutdownTestFixture.Graph['@odata.nextLink'] =
            'https://graph.microsoft.com/beta/subscriptions?%24skiptoken=one&$skiptoken=two'
        { & $shutdown @target } | Should -Throw '*out-of-scope continuation*'
        Should -Invoke Invoke-WebRequest -Times 0 -Exactly -ParameterFilter { $Uri.Query -like '*skiptoken=*' }
    }

    It 'refuses differently cased <Collection> continuation metadata before interpreting absence' -ForEach @(
        @{ Collection = 'Runs'; Key = 'NextLink' }, @{ Collection = 'Graph'; Key = '@odata.NextLink' }
    ) {
        $global:HealthShutdownTestFixture[$Collection][$Key] = 'https://example.invalid/more'
        { & $shutdown @target } | Should -Throw '*ambiguous continuation*'
    }

    It 'rejects duplicate nested ARM run statuses' {
        $global:HealthShutdownTestFixture.RunsRaw =
            '{"value":[{"id":"' + $lifecycleId + '/runs/run-1","properties":{"status":"Running","status":"Succeeded"}}]}'
        { & $shutdown @target } | Should -Throw '*invalid or ambiguous JSON*'
    }

    It 'rejects duplicate nested Graph owner and resource evidence' -ForEach @(
        @{ Field = 'creatorId'; First = '00000000-0000-0000-0000-000000000003'; Last = '00000000-0000-0000-0000-000000000008' }
        @{ Field = 'resource'; First = '/reports/healthmonitoring/alerts'; Last = '/users' }
    ) {
        $global:HealthShutdownTestFixture.GraphRaw = '{"value":[{"id":"00000000-0000-0000-0000-000000000005","' +
            $Field + '":"' + $First + '","' + $Field + '":"' + $Last + '"}]}'
        { & $shutdown @target } | Should -Throw '*invalid or ambiguous JSON*'
    }

    It 'rejects a blank resource instead of treating it as unrelated' {
        $global:HealthShutdownTestFixture.Graph.value = @(@{
            id = '00000000-0000-0000-0000-000000000005'
            resource = ' '
        })
        { & $shutdown @target } | Should -Throw '*without a valid ID or resource*'
    }

    It 'rejects a new lifecycle run after Graph readback even if that run completed' {
        $global:HealthShutdownTestFixture.ChangeRuns = $true
        { & $shutdown @target } | Should -Throw '*run inventory changed during verification*'
    }

    It 'rejects a lifecycle revision change after Graph readback' {
        $global:HealthShutdownTestFixture.ChangeWorkflow = $true
        { & $shutdown @target } | Should -Throw '*changed during verification*'
    }
}
