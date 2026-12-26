BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '../scripts/Health.Administrator.psm1')
    $preflight = Join-Path $PSScriptRoot '../scripts/Test-AdministratorPreflight.ps1'
    $shutdown = Join-Path $PSScriptRoot '../scripts/Test-SubscriptionShutdown.ps1'
    function New-SyntheticReaderToken($Claims) {
        $bytes = [Text.Encoding]::UTF8.GetBytes(($Claims | ConvertTo-Json -Compress))
        $part = [Convert]::ToBase64String($bytes).TrimEnd('=').Replace('+','-').Replace('/','_')
        "fake.$part.signature"
    }
    function Set-SyntheticAbsence {
        $case = $global:HealthShutdownTestFixture
        $case.Now = $case.Now.AddDays(2)
        $case.Graph = @{ value = @() }
        $case.ExactStatus = 404
        $case.Exact = @{ error = @{ code = 'ResourceNotFound'; message = 'synthetic-provider-detail' } }
    }
    function New-Response($Body, $Status = 200) {
        [pscustomobject] @{ StatusCode = $Status; Content = ConvertTo-Json -InputObject $Body -Depth 100 -Compress }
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
            DuplicateClaim = $false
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
                if ($global:HealthShutdownTestFixture.DuplicateClaim) {
                    $json = '{"oid":"00000000-0000-0000-0000-000000000011",' + $json.Substring(1)
                }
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

    Context 'Paired shutdown evidence' {
        BeforeEach {
            $fixture = $global:HealthShutdownTestFixture
            $folder = Join-Path $TestDrive ([guid]::NewGuid().ToString())
            $null = [IO.Directory]::CreateDirectory($folder)
            if (-not $IsWindows) { [IO.File]::SetUnixFileMode($folder, 'UserRead,UserWrite,UserExecute') }
            $pair = $target + @{
                EvidenceDirectory = $folder
                ShutdownId = [guid]::NewGuid()
                VerifiedShutdownRecord = $true
            }
            $positivePath = Join-Path $folder "health-$($pair.ShutdownId)-qualify.json"
            $postPath = Join-Path $folder "health-$($pair.ShutdownId)-confirm.json"
            $fixture.Workflow.type = 'Microsoft.Logic/workflows'
            $fixture.Workflow.properties.definition = Get-Content (Join-Path $PSScriptRoot '../infra/lifecycle-workflow-definition.v2.json') -Raw |
                ConvertFrom-Json -Depth 100 -AsHashtable -DateKind String
            $fixture.Now = [datetime]::new(2030,1,1,0,0,0,[DateTimeKind]::Utc)
            Mock Get-Date { $global:HealthShutdownTestFixture.Now } -ParameterFilter { $AsUTC }
            $fixture.Claims.ver = '2.0'
            $fixture.Claims.oid = '00000000-0000-0000-0000-000000000011'
            $fixture.Claims.azp = '00000000-0000-0000-0000-000000000012'
            $arm = @{
                ver = '1.0'; tid = $target.TenantId; aud = 'https://management.azure.com/'
                oid = '00000000-0000-0000-0000-000000000013'; appid = '00000000-0000-0000-0000-000000000014'
            }
            $fixture.ArmToken = New-SyntheticReaderToken $arm
            $fixture.Graph['@odata.nextLink'] = 'https://graph.microsoft.com/beta/subscriptions?%24skip=2'
            $fixture.Graph['Keys'] = 'synthetic-metadata'
            $fixture.ExactStatus = 200
            $fixture.Exact = @{
                id = $target.GraphSubscriptionId
                creatorId = $target.LifecyclePrincipalId
                changeType = 'created'
                resource = '/reports/healthmonitoring/alerts'
                expirationDateTime = '2030-01-02T00:00:00Z'
                clientState = 'synthetic-private'
                notificationUrl = 'synthetic-private'
            }
            $fixture.GraphLast.value = @($fixture.Exact.Clone())
        }

        It 'links page-two visibility and typed absence with separate readers, allowing retention pruning' {
            $proof = & $shutdown @pair -Qualify
            $proof.Result | Should -BeExactly 'VisibilityQualified'
            $fixture.RunReads | Should -Be 2
            $fixture.LifecycleReads | Should -Be 2
            $arm.oid = [guid]::NewGuid().ToString()
            $fixture.ArmToken = New-SyntheticReaderToken $arm
            Set-SyntheticAbsence
            $fixture.Runs.value = @()
            $post = & $shutdown @pair -Confirm -TrustedQualification -QualificationReference $proof.Reference
            $post.Result | Should -BeExactly 'QualifiedAbsenceObservedAfterExpiry'
            $fixture.RunReads | Should -Be 4
            $fixture.LifecycleReads | Should -Be 4
            foreach ($shared in $proof,$post) {
                @($shared.PSObject.Properties.Name | Sort-Object) | Should -Be @('Reference','Result')
                $shared.Reference | Should -Match '^[0-9a-f]{64}$'
            }
            $before = Get-Content $positivePath -Raw | ConvertFrom-Json -AsHashtable -DateKind String
            $after = Get-Content $postPath -Raw | ConvertFrom-Json -AsHashtable -DateKind String
            $before.armOperator | Should -Not -Be $after.armOperator
            $after.armOperator | Should -Be $arm.oid
            $before.graphOperator | Should -Be $fixture.Claims.oid
            $after.graphClient | Should -Be $fixture.Claims.azp
            $before.phase | Should -BeExactly 'Operational-v2'
            $before.terminalRunCount | Should -Be 1
            $after.terminalRunCount | Should -Be 0
            $before.expiryUtc | Should -BeExactly '2030-01-02T00:00:00.0000000Z'
            $after.qualificationReference | Should -BeExactly $proof.Reference
            $after.cause | Should -BeExactly 'Unknown'
            $fields = ('schema shutdownId tenant azureSubscription environment workflow identity principal version changedUtc phase state ' +
                'stableTerminalRuns graphSubscription graphOperator graphClient graphAudience armOperator armClient terminalRunCount ' +
                'startedUtc listedUtc detailUtc completedUtc expiryUtc result listMatches detailStatus').Split(' ')
            @($before.psbase.Keys | Sort-Object) | Should -Be @($fields | Sort-Object)
            @($after.psbase.Keys | Sort-Object) | Should -Be @(($fields + 'qualificationReference' + 'cause') | Sort-Object)
            (Get-Content $positivePath,$postPath -Raw) -join '' | Should -Not -Match 'synthetic|token|signature|clientState|notificationUrl|run-1|skip=|definition'
            $expectedGraph = 'Bearer ' + (New-SyntheticReaderToken $fixture.Claims)
            Should -Invoke Invoke-WebRequest -Times 5 -Exactly -ParameterFilter {
                $Uri.Host -eq 'graph.microsoft.com' -and $Headers.Authorization -ceq $expectedGraph
            }
            Should -Invoke Invoke-WebRequest -Times 15 -Exactly
            Should -Invoke Invoke-WebRequest -Times 0 -Exactly -ParameterFilter {
                $Method -ne 'Get' -or $MaximumRedirection -ne 0 -or $Uri.Scheme -ne 'https' -or
                $Uri.Host -notin 'management.azure.com','graph.microsoft.com'
            }
        }

        It 'blocks an incomplete or conflicting positive observation for <_>' -ForEach @(
            'list-only','detail-only','duplicate','listOwner','detailOwner','listResource','detailResource',
            'detailId','detailChange','listChange','listExpiry','ambiguousDetail','nonUtc','malformedTime','arrayTime',
            'atExpiry','expired','incomplete','bracketTimeout','runDrift','versionDrift','noIntent'
        ) {
            $item = $fixture.GraphLast.value[0]
            $Case = $_
            switch ($Case) {
                'list-only' { $fixture.ExactStatus = 404; $fixture.Exact = @{ error = @{ code='gone'; message='synthetic' } } }
                'detail-only' { $fixture.GraphLast.value = @() }
                'duplicate' { $fixture.Graph.value = @($item) }
                'listOwner' { $item.creatorId = $target.TenantId }
                'detailOwner' { $fixture.Exact.creatorId = $target.TenantId }
                'listResource' { $item.resource = '/other' }
                'detailResource' { $fixture.Exact.resource = '/other' }
                'detailId' { $fixture.Exact.id = $target.TenantId }
                'detailChange' { $fixture.Exact.changeType = 'updated' }
                'listChange' { $item.changeType = 'updated' }
                'ambiguousDetail' { $fixture.Exact.value = @() }
                'listExpiry' { $item.expirationDateTime = '2030-01-03T00:00:00Z' }
                'nonUtc' { $item.expirationDateTime = $fixture.Exact.expirationDateTime = '2030-01-02T01:00:00+01:00' }
                'malformedTime' { $item.expirationDateTime = $fixture.Exact.expirationDateTime = '2030-02-31T00:00:00Z' }
                'arrayTime' { $item.expirationDateTime = $fixture.Exact.expirationDateTime = @('2030-01-03T00:00:00Z') }
                'atExpiry' { $fixture.Now = $fixture.Now.AddDays(1) }
                'expired' { $fixture.Now = $fixture.Now.AddDays(2) }
                'incomplete' { $fixture.GraphLast['@odata.nextLink'] = 'https://example.invalid/more' }
                'bracketTimeout' {
                    Mock Get-Date {
                        $global:HealthShutdownTestFixture.Now = $global:HealthShutdownTestFixture.Now.AddMinutes(2)
                        $global:HealthShutdownTestFixture.Now
                    } -ParameterFilter { $AsUTC }
                }
                'runDrift' { $fixture.ChangeRuns = $true }
                'versionDrift' { $fixture.ChangeWorkflow = $true }
                'noIntent' { $pair.VerifiedShutdownRecord = $false }
            }
            { & $shutdown @pair -Qualify } | Should -Throw '*inconclusive*'
            Test-Path $positivePath | Should -BeFalse
        }

        It 'refuses incorrect or ambiguous reader metadata for <_>' -ForEach @(
            'missingOid','zeroOid','missingClient','wrongVersion','missingVersion','conflict','both','duplicateClaim',
            'malformed','arrayClient','wrongTenant','applicationOnly','audience','wrongArm','noArmReader','missingRole','missingScope'
        ) {
            $Case = $_
            switch ($Case) {
                'missingOid' { $fixture.Claims.Remove('oid') }
                'zeroOid' { $fixture.Claims.oid = [guid]::Empty.ToString() }
                'missingClient' { $fixture.Claims.Remove('azp') }
                'wrongVersion' { $fixture.Claims.ver = '1.0' }
                'missingVersion' { $fixture.Claims.Remove('ver') }
                'conflict' { $fixture.Claims.appid = $target.TenantId }
                'both' { $fixture.Claims.appid = $fixture.Claims.azp }
                'duplicateClaim' { $fixture.DuplicateClaim = $true }
                'malformed' { $fixture.Claims.azp = 'bad' }
                'arrayClient' { $fixture.Claims.azp = @($fixture.Claims.azp) }
                'applicationOnly' { $fixture.Claims.idtyp = 'app' }
                'wrongTenant' { $fixture.Claims.tid = $target.SubscriptionId }
                'audience' { $fixture.Claims.aud = $arm.aud }
                'wrongArm' { $arm.aud = $fixture.Claims.aud; $fixture.ArmToken = New-SyntheticReaderToken $arm }
                'noArmReader' { $fixture.ArmToken = 'synthetic' }
                'missingRole' { $fixture.Claims.wids = @() }
                'missingScope' { $fixture.Claims.scp = 'Subscription.Read.All' }
            }
            { & $shutdown @pair -Qualify } | Should -Throw '*inconclusive*'
            Should -Invoke Invoke-WebRequest -Times 0 -Exactly -ParameterFilter { $Uri.Host -eq 'graph.microsoft.com' }
        }

        It 'requires the same Graph context and stable target even with a typed 404 for <_>' -ForEach @(
            'operator','client','missingClient','lostScope','lostRole','target','version','changedTime','priorOwner',
            'atExpiry','beforeExpiry','wrongReference','untrusted','staleGeneration','changedEnvironment'
        ) {
            $proof = & $shutdown @pair -Qualify
            Set-SyntheticAbsence
            $trusted = $true
            $Case = $_
            switch ($Case) {
                'operator' { $fixture.Claims.oid = $target.TenantId }
                'client' { $fixture.Claims.azp = $target.SubscriptionId }
                'missingClient' { $fixture.Claims.Remove('azp') }
                'lostScope' { $fixture.Claims.scp = 'Subscription.Read.All' }
                'lostRole' { $fixture.Claims.wids = @() }
                'target' { $pair.GraphSubscriptionId = $target.TenantId }
                'version' { $fixture.Workflow.properties.version = '02' }
                'changedTime' { $fixture.Workflow.properties.changedTime = '2029-12-31T00:00:00Z' }
                'priorOwner' { $pair.LifecyclePrincipalId = $target.TenantId }
                'atExpiry' { $fixture.Now = $fixture.Now.AddDays(-1) }
                'beforeExpiry' { $fixture.Now = $fixture.Now.AddDays(-1).AddTicks(-1) }
                'wrongReference' { $proof.Reference = '0' * 64 }
                'untrusted' { $trusted = $false }
                'staleGeneration' { $pair.LifecyclePrincipalId = $fixture.Workflow.identity.principalId = $target.SubscriptionId }
                'changedEnvironment' { $pair.EnvironmentName = $fixture.Workflow.tags['entra-health-env'] = 'another' }
            }
            { & $shutdown @pair -Confirm -TrustedQualification:$trusted -QualificationReference $proof.Reference } | Should -Throw '*inconclusive*'
            Test-Path $postPath | Should -BeFalse
            Should -Invoke Invoke-WebRequest -Times 3 -Exactly -ParameterFilter { $Uri.Host -eq 'graph.microsoft.com' }
        }

        It 'rejects <Kind> on both exact-ID 404 paths without issuing absence evidence' -ForEach @(
            @{ Kind='authorization denial'; ErrorJson='{"code":"Authorization_RequestDenied","message":"synthetic-private"}' }
            @{ Kind='access denial'; ErrorJson='{"code":"accessDenied","message":"synthetic-private"}' }
            @{ Kind='unknown code'; ErrorJson='{"code":"NewNotFound","message":"synthetic-private"}' }
            @{ Kind='case variant'; ErrorJson='{"code":"resourcenotfound","message":"synthetic-private"}' }
            @{ Kind='code suffix'; ErrorJson='{"code":"itemNotFound ","message":"synthetic-private"}' }
            @{ Kind='embedded null'; ErrorJson='{"code":"item\u0000NotFound","message":"synthetic-private"}' }
            @{ Kind='outer denial with nested absence'; ErrorJson='{"code":"accessDenied","message":"synthetic-private","innerError":{"code":"itemNotFound"}}' }
            @{ Kind='nested denial'; ErrorJson='{"code":"ResourceNotFound","message":"synthetic-private","innerError":{"code":"Authorization_RequestDenied"}}' }
            @{ Kind='deep unknown'; ErrorJson='{"code":"itemNotFound","message":"synthetic-private","innererror":{"request-id":"private","innerError":{"code":"other"}}}' }
            @{ Kind='conflicting recognized codes'; ErrorJson='{"code":"ResourceNotFound","message":"synthetic-private","innerError":{"code":"itemNotFound"}}' }
            @{ Kind='contradictory second detail'; ErrorJson='{"code":"itemNotFound","message":"synthetic-private","details":[{"code":"itemNotFound","message":"x"},{"code":"accessDenied","message":"y"}]}' }
            @{ Kind='denial below matching detail'; ErrorJson='{"code":"itemNotFound","message":"synthetic-private","details":[{"code":"itemNotFound","message":"x","innererror":{"code":"Forbidden"}}]}' }
            @{ Kind='duplicate nested fields'; ErrorJson='{"code":"itemNotFound","message":"synthetic-private","innerError":{"code":"itemNotFound","Code":"Denied"}}' }
            @{ Kind='malformed inner code'; ErrorJson='{"code":"ResourceNotFound","message":"synthetic-private","innererror":{"code":["ResourceNotFound"]}}' }
            @{ Kind='malformed inner error'; ErrorJson='{"code":"itemNotFound","message":"synthetic-private","innerError":null}' }
            @{ Kind='malformed details'; ErrorJson='{"code":"itemNotFound","message":"synthetic-private","details":{"code":"itemNotFound"}}' }
            @{ Kind='incomplete detail'; ErrorJson='{"code":"itemNotFound","message":"synthetic-private","details":[{"message":"x"}]}' }
            @{ Kind='alternate status'; ErrorJson='{"code":"ResourceNotFound","message":"synthetic-private","status":403}' }
            @{ Kind='unrecognized extension'; ErrorJson='{"code":"itemNotFound","message":"synthetic-private","other":{"code":"Authorization_RequestDenied"}}' }
            @{ Kind='object in diagnostic field'; ErrorJson='{"code":"ResourceNotFound","message":"synthetic-private","innerError":{"request-id":{"code":"accessDenied"}}}' }
        ) {
            $proof = & $shutdown @pair -Qualify
            Set-SyntheticAbsence
            $fixture.ExactRaw = '{"error":' + $ErrorJson + '}'
            { & $shutdown @target } | Should -Throw '*HTTP 404 without an unambiguous Graph absence code*'
            { & $shutdown @pair -Confirm -TrustedQualification -QualificationReference $proof.Reference } | Should -Throw '*inconclusive*'
            Test-Path $postPath | Should -BeFalse
            @(Get-ChildItem -LiteralPath $folder -Force).Count | Should -Be 1
            (Get-FileHash $positivePath).Hash.ToLowerInvariant() | Should -BeExactly $proof.Reference
        }

        It 'accepts only concordant <_> diagnostics after a rejected denial on the same qualification' -ForEach @(
            'ResourceNotFound', 'itemNotFound'
        ) {
            $absenceCode = $_
            $proof = & $shutdown @pair -Qualify
            Set-SyntheticAbsence
            $fixture.Exact.error.code = 'Authorization_RequestDenied'
            { & $shutdown @pair -Confirm -TrustedQualification -QualificationReference $proof.Reference } | Should -Throw '*inconclusive*'
            Test-Path $postPath | Should -BeFalse

            $fixture.Exact.error = @{
                code = $absenceCode
                message = 'synthetic-private'
                innerError = @{ date='2030-01-03T00:00:00Z'; 'request-id'='synthetic-id'; 'client-request-id'='synthetic-id' }
                details = @(@{ code=$absenceCode; message='synthetic-private'; innererror=@{ code=$absenceCode } })
            }
            (& $shutdown @target).Result | Should -BeExactly 'OwnerBoundAbsenceObserved'
            $post = & $shutdown @pair -Confirm -TrustedQualification -QualificationReference $proof.Reference
            $post.Result | Should -BeExactly 'QualifiedAbsenceObservedAfterExpiry'
            $text = Get-Content $postPath -Raw
            ($text | ConvertFrom-Json).cause | Should -BeExactly 'Unknown'
            $text | Should -Not -Match 'synthetic|request-id|innererror|message|ResourceNotFound|itemNotFound'
        }

        It 'rejects inconclusive post observations for <_>' -ForEach @(
            'exactListed','otherOwned','denied','throttled','ambiguous404','stillPresent','active','runDrift','versionDrift'
        ) {
            $proof = & $shutdown @pair -Qualify
            $original = $fixture.Exact
            Set-SyntheticAbsence
            $fixture.RunReads = $fixture.LifecycleReads = 0
            $Case = $_
            switch ($Case) {
                'exactListed' { $fixture.Graph.value = @($original) }
                'otherOwned' { $original.id = $target.TenantId; $fixture.Graph.value = @($original) }
                'denied' { $fixture.ExactStatus = 403 }
                'throttled' { $fixture.ExactStatus = 429 }
                'ambiguous404' { $fixture.Exact.id = $target.GraphSubscriptionId }
                'stillPresent' { $fixture.ExactStatus = 200; $fixture.Exact = $original }
                'active' { $fixture.Runs.value[0].properties.status = 'Running' }
                'runDrift' { $fixture.ChangeRuns = $true }
                'versionDrift' { $fixture.ChangeWorkflow = $true }
            }
            { & $shutdown @pair -Confirm -TrustedQualification -QualificationReference $proof.Reference } | Should -Throw '*inconclusive*'
            Test-Path $postPath | Should -BeFalse
        }

        It 'rejects an invalid private qualification even with its new digest for <_>' -ForEach @(
            'schema','typedStatus','falseStability','extra','missing','reversed','staleExpiry','duplicate','notObject','privateId'
        ) {
            $null = & $shutdown @pair -Qualify
            Set-SyntheticAbsence
            $record = Get-Content $positivePath -Raw | ConvertFrom-Json -AsHashtable -DateKind String
            $Case = $_
            switch ($Case) {
                'schema' { $record.schema = 'other' }
                'typedStatus' { $record.detailStatus = '200' }
                'falseStability' { $record.stableTerminalRuns = $false }
                'extra' { $record.unknown = 'synthetic-provider-body' }
                'missing' { $record.Remove('listMatches') }
                'reversed' { $record.listedUtc = '2030-01-01T00:00:01.0000000Z' }
                'staleExpiry' { $record.expiryUtc = $record.completedUtc }
                'privateId' { $record.armOperator = 'invalid' }
            }
            $text = ConvertTo-Json $record -Compress
            if ($Case -eq 'duplicate') { $text = '{"detailStatus":200,' + $text.Substring(1) }
            if ($Case -eq 'notObject') { $text = "[$text]" }
            [IO.File]::WriteAllText($positivePath, $text)
            $ref = (Get-FileHash $positivePath).Hash.ToLowerInvariant()
            { & $shutdown @pair -Confirm -TrustedQualification -QualificationReference $ref } | Should -Throw '*inconclusive*'
            Test-Path $postPath | Should -BeFalse
        }

        if (-not $IsWindows) {
            It 'refuses group-readable evidence or a shared destination' {
                [IO.File]::SetUnixFileMode($folder, 'UserRead,UserWrite,UserExecute,GroupRead')
                { & $shutdown @pair -Qualify } | Should -Throw '*inconclusive*'
                Test-Path $positivePath | Should -BeFalse
                [IO.File]::SetUnixFileMode($folder, 'UserRead,UserWrite,UserExecute')
                $proof = & $shutdown @pair -Qualify
                [IO.File]::GetUnixFileMode($positivePath) | Should -Be ([IO.UnixFileMode]'UserRead,UserWrite')
                Set-SyntheticAbsence
                [IO.File]::SetUnixFileMode($positivePath, 'UserRead,UserWrite,GroupRead')
                { & $shutdown @pair -Confirm -TrustedQualification -QualificationReference $proof.Reference } | Should -Throw '*inconclusive*'
                Test-Path $postPath | Should -BeFalse
            }
        }

        It 'never promotes an empty list and 404 without qualification' {
            Set-SyntheticAbsence
            $snapshot = & $shutdown @target
            $snapshot.Qualification | Should -BeExactly 'Unqualified'
            { & $shutdown @pair -Confirm -TrustedQualification -QualificationReference ('1' * 64) } | Should -Throw '*inconclusive*'
            Test-Path $postPath | Should -BeFalse
        }

        It 'supports v1 appid and re-anchors a renewed expiry under a fresh shutdown record without overwriting' {
            $fixture.Claims.appid = $fixture.Claims.azp
            $fixture.Claims.Remove('azp')
            $fixture.Claims.ver = '1.0'
            $first = & $shutdown @pair -Qualify
            $fixture.Exact.expirationDateTime = '2030-01-05T00:00:00Z'
            $fixture.GraphLast.value[0].Remove('expirationDateTime')
            { & $shutdown @pair -Qualify } | Should -Throw '*inconclusive*'
            (Get-FileHash $positivePath).Hash.ToLowerInvariant() | Should -BeExactly $first.Reference
            $pair.ShutdownId = [guid]::NewGuid()
            $fresh = & $shutdown @pair -Qualify
            Set-SyntheticAbsence
            { & $shutdown @pair -Confirm -TrustedQualification -QualificationReference $first.Reference } | Should -Throw '*inconclusive*'
            { & $shutdown @pair -Confirm -TrustedQualification -QualificationReference $fresh.Reference } | Should -Throw '*inconclusive*'
            $fixture.Now = $fixture.Now.AddDays(3)
            (& $shutdown @pair -Confirm -TrustedQualification -QualificationReference $fresh.Reference).Result |
                Should -BeExactly 'QualifiedAbsenceObservedAfterExpiry'
            { & $shutdown @pair -Confirm -TrustedQualification -QualificationReference $fresh.Reference } | Should -Throw '*inconclusive*'
        }

        It 'reports interrupted identity bootstrap without qualifying either phase or allowing recovery to reuse stale evidence' {
            $proof = & $shutdown @pair -Qualify
            Set-SyntheticAbsence
            $final = $fixture.Workflow.properties.definition
            $fixture.Workflow.properties.definition = @{ actions = @{
                Await_identity_binding = @{ type = 'Terminate'; inputs = @{ runStatus = 'Cancelled' } }
            } }
            (& $shutdown @target).Result | Should -BeExactly 'BootstrapInterrupted'
            $observation = & $shutdown @pair -Confirm -TrustedQualification -QualificationReference $proof.Reference
            $observation.Result | Should -BeExactly 'BootstrapInterrupted'
            @($observation.PSObject.Properties.Name) | Should -Be @('Result')
            $fixture.Workflow.properties.definition = $final
            $fixture.Workflow.properties.version = '03'
            { & $shutdown @pair -Confirm -TrustedQualification -QualificationReference $proof.Reference } | Should -Throw '*inconclusive*'
            Test-Path $postPath | Should -BeFalse
            Should -Invoke Invoke-WebRequest -Times 3 -Exactly -ParameterFilter { $Uri.Host -eq 'graph.microsoft.com' }
        }

        It 'does not qualify a disabled bootstrap' {
            $fixture.Workflow.properties.definition = @{ actions = @{
                Await_identity_binding = @{ type = 'Terminate'; inputs = @{ runStatus = 'Cancelled' } }
            } }
            (& $shutdown @pair -Qualify).Result | Should -BeExactly 'BootstrapInterrupted'
            Test-Path $positivePath | Should -BeFalse
        }

        It 'rejects unresolved or contradictory workflow type for <_>' -ForEach @('missing','marked','unknown','placeholder','type') {
            $Case = $_
            switch ($Case) {
                'missing' { $fixture.Workflow.properties.Remove('definition') }
                'marked' { $fixture.Workflow.properties.definition.actions.Await_identity_binding = @{ type = 'Terminate' } }
                'unknown' { $fixture.Workflow.properties.definition.actions.List_subscriptions.type = 'Compose' }
                'placeholder' { $fixture.Workflow.properties.definition = @{actions=@{Await_identity_binding=@{type='Compose'}}} }
                'type' { $fixture.Workflow.type = 'other' }
            }
            { & $shutdown @pair -Qualify } | Should -Throw '*inconclusive*'
            Should -Invoke Invoke-WebRequest -Times 0 -Exactly -ParameterFilter { $Uri.Host -eq 'graph.microsoft.com' }
        }

        if (Test-Path (Join-Path $PSScriptRoot '../infra/lifecycle-workflow-definition.v3.json')) {
            It 'recognizes the sibling final definition only with matching deployment bindings' {
                $fixture.Workflow.properties.definition = Get-Content (Join-Path $PSScriptRoot '../infra/lifecycle-workflow-definition.v3.json') -Raw |
                    ConvertFrom-Json -AsHashtable -Depth 100 -DateKind String
                $parameters = @{
                    LifecycleResourceId = @{value=$lifecycleId}
                    LifecycleTenantId = @{value=$target.TenantId}
                    LifecyclePrincipalId = @{value=$target.LifecyclePrincipalId}
                }
                $fixture.Workflow.properties.parameters = $parameters
                $proof = & $shutdown @pair -Qualify
                (Get-Content $positivePath -Raw | ConvertFrom-Json).phase | Should -BeExactly 'Operational-v3'
                Set-SyntheticAbsence
                $parameters.LifecyclePrincipalId.value = $target.SubscriptionId
                { & $shutdown @pair -Confirm -TrustedQualification -QualificationReference $proof.Reference } | Should -Throw '*inconclusive*'
                $parameters.LifecyclePrincipalId.value = $target.LifecyclePrincipalId
                (& $shutdown @pair -Confirm -TrustedQualification -QualificationReference $proof.Reference).Result |
                    Should -BeExactly 'QualifiedAbsenceObservedAfterExpiry'
            }
        }

        Context 'Creator handoff from evaluated v3 renewal' {
            BeforeAll {
                # Carry the verified workload target into an independent shutdown observation.
                # Only the synthetic renewal projection crosses the process boundary.
                $python = if ($IsWindows) { 'python' } else { 'python3' }
                $evaluator = Join-Path $PSScriptRoot 'test_lifecycle_receipts.py'
                $output = & $python -I -B $evaluator --shutdown-renewal
                if ($LASTEXITCODE -ne 0 -or $output -isnot [string]) {
                    throw 'Expected one v3 renewal from the offline evaluator (Python 3.11+).'
                }
                $renewal = $output | ConvertFrom-Json -AsHashtable -DateKind String
                $renewal.stage | Should -BeExactly 'renew'
                $renewal.operation | Should -BeExactly 'acknowledged'
                $renewal.readback | Should -BeExactly 'verified'
                $renewal.creatorId | Should -Be $renewal.principalId
            }

            BeforeEach {
                $lifecycleId = $renewal.workflowResourceId
                $target.TenantId = $renewal.tenantId
                $target.SubscriptionId = $lifecycleId.Split('/')[2]
                $target.ResourceGroup = $lifecycleId.Split('/')[4]
                $target.LifecyclePrincipalId = $renewal.principalId
                $target.GraphSubscriptionId = $renewal.graphSubscriptionId
                foreach ($key in $target.Keys) { $pair[$key] = $target[$key] }

                $fixture.Claims.tid = $renewal.tenantId
                $arm.tid = $renewal.tenantId
                $fixture.ArmToken = New-SyntheticReaderToken $arm
                $fixture.Now = ([datetimeoffset]$renewal.observedExpirationUtc).UtcDateTime.AddDays(-1)
                $fixture.LifecycleId = $lifecycleId
                $fixture.Workflow.id = $lifecycleId
                $fixture.Workflow.identity.tenantId = $renewal.tenantId
                $fixture.Workflow.identity.principalId = $renewal.principalId
                $properties = $fixture.Workflow.properties
                $properties.changedTime = $fixture.Now.AddHours(-1).ToString('o')
                $properties.definition = Get-Content (Join-Path $PSScriptRoot '../infra/lifecycle-workflow-definition.v3.json') -Raw |
                    ConvertFrom-Json -AsHashtable -Depth 100 -DateKind String
                $properties.parameters = @{
                    LifecycleResourceId = @{ value = $lifecycleId }
                    LifecycleTenantId = @{ value = $renewal.tenantId }
                    LifecyclePrincipalId = @{ value = $renewal.principalId }
                }

                # The renewal run and subscription are both on page two, behind Keys metadata.
                $fixture.Runs.value[0].id = "$lifecycleId/runs/8"
                $fixture.Runs['Keys'] = 'ordinary'
                $fixture.Runs['nextLink'] = "https://management.azure.com$lifecycleId/runs?api-version=2019-05-01&%24skiptoken=opaque%3D%26%2B"
                $fixture.RunsLast.value = @(@{ id = $renewal.runId; properties = @{ status = 'Succeeded' } })
                $fixture.Exact.creatorId = $renewal.creatorId
                $fixture.Exact.id = $renewal.graphSubscriptionId
                $fixture.Exact.expirationDateTime = $renewal.observedExpirationUtc
                $fixture.GraphLast.value = @($fixture.Exact.Clone())
            }

            It 'refuses qualification for <_>' -ForEach @(
                'wrongListOwner', 'wrongDetailOwner', 'busyRun', 'missingInventoryScope',
                'missingHealthScope', 'wrongRole', 'unverifiedIntent'
            ) {
                switch ($_) {
                    wrongListOwner { $fixture.GraphLast.value[0].creatorId = $renewal.tenantId }
                    wrongDetailOwner { $fixture.Exact.creatorId = $renewal.tenantId }
                    busyRun { $fixture.RunsLast.value[0].properties.status = 'Running' }
                    missingInventoryScope { $fixture.Claims.scp = 'HealthMonitoringAlertConfig.Read.All' }
                    missingHealthScope { $fixture.Claims.scp = 'Subscription.Read.All' }
                    wrongRole { $fixture.Claims.wids = @($renewal.tenantId) }
                    unverifiedIntent { $pair.VerifiedShutdownRecord = $false }
                }
                { & $shutdown @pair -Qualify } | Should -Throw '*inconclusive*'
                @(Get-ChildItem $folder -Force).Count | Should -Be 0
            }

            Context 'After expiry' {
                BeforeEach {
                    $proof = & $shutdown @pair -Qualify
                    $proof.Result | Should -BeExactly 'VisibilityQualified'
                    $proof.Reference | Should -BeExactly (Get-FileHash $positivePath).Hash.ToLowerInvariant()
                    $listed = $fixture.GraphLast.value[0]
                    Set-SyntheticAbsence
                    $fixture.Graph['Keys'] = @()
                    $fixture.Graph['@odata.nextLink'] = 'https://graph.microsoft.com/beta/subscriptions?%24skip=2'
                    $fixture.GraphLast.value = @()
                }

                It 'withholds confirmation for <_>' -ForEach @(
                    'driftedTenant', 'changedIdentity', 'stillPresent', 'otherOwned', 'denial', 'incomplete'
                ) {
                    switch ($_) {
                        driftedTenant { $properties.parameters.LifecycleTenantId.value = $renewal.principalId }
                        changedIdentity {
                            $fixture.Workflow.identity.principalId = $renewal.tenantId
                            $properties.parameters.LifecyclePrincipalId.value = $renewal.tenantId
                        }
                        stillPresent { $fixture.GraphLast.value = @($listed) }
                        otherOwned {
                            $listed.id = $renewal.tenantId
                            $fixture.GraphLast.value = @($listed)
                        }
                        denial { $fixture.Exact.error.code = 'Authorization_RequestDenied' }
                        incomplete { $fixture.GraphLast['@odata.nextLink'] = 'https://example.invalid/partial' }
                    }
                    { & $shutdown @pair -Confirm -TrustedQualification -QualificationReference $proof.Reference } |
                        Should -Throw '*inconclusive*'
                    Test-Path $postPath | Should -BeFalse
                    (Get-FileHash $positivePath).Hash.ToLowerInvariant() | Should -BeExactly $proof.Reference
                }

                It 'links both paginated observations to the renewed owner and subscription' {
                    $post = & $shutdown @pair -Confirm -TrustedQualification -QualificationReference $proof.Reference
                    $post.Result | Should -BeExactly 'QualifiedAbsenceObservedAfterExpiry'
                    $post.Reference | Should -BeExactly (Get-FileHash $postPath).Hash.ToLowerInvariant()
                    $before = Get-Content $positivePath -Raw | ConvertFrom-Json -AsHashtable -DateKind String
                    $after = Get-Content $postPath -Raw | ConvertFrom-Json -AsHashtable -DateKind String
                    foreach ($record in $before,$after) {
                        $record.phase | Should -BeExactly 'Operational-v3'
                        $record.principal | Should -Be $renewal.creatorId
                        $record.tenant | Should -Be $renewal.tenantId
                        $record.workflow | Should -Be $renewal.workflowResourceId
                        $record.graphSubscription | Should -Be $renewal.graphSubscriptionId
                        $record.expiryUtc | Should -BeExactly $renewal.observedExpirationUtc
                        $record.terminalRunCount | Should -Be 2
                        $record.graphOperator | Should -Be $fixture.Claims.oid
                    }
                    $before.listMatches | Should -Be 1
                    $before.detailStatus | Should -Be 200
                    $after.listMatches | Should -Be 0
                    $after.detailStatus | Should -Be 404
                    $after.cause | Should -BeExactly 'Unknown'
                    $after.qualificationReference | Should -BeExactly $proof.Reference
                    Should -Invoke Invoke-WebRequest -Times 4 -Exactly -ParameterFilter { $Uri.Query -like '*%24skiptoken=*' }
                    Should -Invoke Invoke-WebRequest -Times 2 -Exactly -ParameterFilter { $Uri.Query -eq '?%24skip=2' }
                    (Get-Content $positivePath,$postPath -Raw) -join '' |
                        Should -Not -Match 'synthetic|token|signature|clientState|notificationUrl|/runs/|skip=|definition'
                }
            }
        }
    }
}
