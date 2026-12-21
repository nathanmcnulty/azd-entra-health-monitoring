BeforeAll {
    $repo = Split-Path $PSScriptRoot -Parent
    $module = Join-Path $repo 'scripts/Health.Administrator.psm1'
    $preflight = Join-Path $repo 'scripts/Test-AdministratorPreflight.ps1'
    Import-Module $module -Force

    $script:tenant = '11111111-1111-4111-8111-111111111111'
    $script:subscription = '22222222-2222-4222-8222-222222222222'
    $script:other = '33333333-3333-4333-8333-333333333333'
    $script:actor = '44444444-4444-4444-8444-444444444444'
    $script:client = '55555555-5555-4555-8555-555555555555'
    $script:channel = 'https://teams.microsoft.com/l/channel/19%3Atest%40thread.tacv2/General%20Alerts' +
        "?groupId=$script:other&tenantId=$script:tenant"
    $script:inputs = @{ TenantId = $script:tenant; SubscriptionId = $script:subscription; TeamsChannelLink = $script:channel }

    function New-FixtureToken($Claims) {
        $bytes = [Text.Encoding]::UTF8.GetBytes(($Claims | ConvertTo-Json -Compress))
        $payload = [Convert]::ToBase64String($bytes).TrimEnd('=').Replace('+', '-').Replace('/', '_')
        return "fixture.$payload.inert"
    }


}

Describe 'Optional administrator preflight through its maintained script' {
    BeforeEach {
        $global:HealthAdminTestContext = @{
            Tenant = $script:tenant; Subscription = $script:subscription; Actor = $script:actor; Client = $script:client
            CliSubscription = $script:subscription; ArmSubscription = $script:subscription; GraphAudience = "https://graph.microsoft.com"
            ArgumentsSeen = [Collections.Generic.List[object]]::new()
            GraphScopes = 'Application.Read.All AppRoleAssignment.ReadWrite.All'
            GraphTenant = $script:tenant; GraphActor = $script:actor; GraphClient = $script:client
            GraphTokenAvailable = $true; SubscriptionState = 'Enabled'; ArmTenant = $script:tenant
            NewToken = ${function:New-FixtureToken}
        }
        & (Get-Module Health.Administrator) {
            function script:az {
                $global:LASTEXITCODE = 0
                $fixture = $global:HealthAdminTestContext
                $fixture.ArgumentsSeen.Add(@($args))
                switch ($args[1]) {
                    'show' {
                        @{ id = $fixture.CliSubscription; tenantId = $fixture.Tenant; environmentName = 'AzureCloud'; state = 'Enabled' } | ConvertTo-Json -Compress
                    }
                    'get-access-token' {
                        if ($args -contains 'https://management.azure.com/') {
                            & $fixture.NewToken @{ aud = 'https://management.azure.com/'; tid = $fixture.Tenant; oid = $fixture.Actor; appid = $fixture.Client }
                        }
                        elseif ($args -contains 'https://graph.microsoft.com/') {
                            if ($fixture.GraphTokenAvailable) {
                                & $fixture.NewToken @{ aud = $fixture.GraphAudience; tid = $fixture.GraphTenant; oid = $fixture.GraphActor; azp = $fixture.GraphClient; scp = $fixture.GraphScopes }
                            }
                            else { $global:LASTEXITCODE = 1 }
                        }
                        else { throw 'Unapproved token audience.' }
                    }
                    default { throw 'Unexpected Azure CLI command.' }
                }
            }
        }
        Mock -ModuleName Health.Administrator Invoke-RestMethod {
            $fixture = $global:HealthAdminTestContext
            $Method.ToString() | Should -BeExactly 'Get'
            $Uri.ToString() | Should -BeExactly "https://management.azure.com/subscriptions/$($fixture.Subscription)?api-version=2022-12-01"
            $Headers.Authorization | Should -Match '^Bearer fixture\.'
            [pscustomobject] @{ subscriptionId = $fixture.ArmSubscription; tenantId = $fixture.ArmTenant; state = $fixture.SubscriptionState }
        }
    }

    AfterEach {
        & (Get-Module Health.Administrator) { Remove-Item Function:script:az }
        Remove-Variable -Scope Global -Name HealthAdminTestContext -ErrorAction SilentlyContinue
    }

    It 'uses one scoped ARM GET, binds delegated scopes, and leaves authority and readiness unknown' {
        $report = & $preflight @script:inputs
        ($report | Where-Object Check -eq AzureSubscription).Status | Should -Be 'Passed'
        ($report | Where-Object Check -eq GraphDelegatedScopes).Status | Should -Be 'Passed'
        @($report | Where-Object Status -eq Unknown).Count | Should -Be 3
        ($report | Where-Object Check -eq ManagedIdentities).Status | Should -Be 'Deferred'
        ($report | ConvertTo-Json) | Should -Not -Match 'fixture\.|teams\.microsoft\.com|11111111-1111'
        Should -Invoke Invoke-RestMethod -ModuleName Health.Administrator -Exactly 1
        $global:HealthAdminTestContext.ArgumentsSeen.Count | Should -Be 3
        foreach ($call in $global:HealthAdminTestContext.ArgumentsSeen) {
            $call | Should -Contain $script:subscription
            $call | Should -Not -Contain 'login'
        }
    }

    It 'stops before acquiring a token for a different tenant channel' {
        $inputs = $script:inputs.Clone()
        $inputs.TeamsChannelLink = $script:channel.Replace($script:tenant, $script:other)
        { & $preflight @inputs } | Should -Throw '*channel tenant does not match*'
        $global:HealthAdminTestContext.ArgumentsSeen.Count | Should -Be 0
        Should -Invoke Invoke-RestMethod -ModuleName Health.Administrator -Exactly 0
    }

    It 'rejects malformed and duplicate Teams selectors without logging the link' {
        foreach ($link in @("$script:channel&tenantId=$script:other", $script:channel.Replace('teams.microsoft.com', 'example.invalid'))) {
            $inputs = $script:inputs.Clone()
            $inputs.TeamsChannelLink = $link
            { & $preflight @inputs } | Should -Throw
        }
        $global:HealthAdminTestContext.ArgumentsSeen.Count | Should -Be 0
    }

    It 'requires an authoritative Enabled subscription before probing the Graph context' {
        $global:HealthAdminTestContext.SubscriptionState = 'Disabled'
        { & $preflight @script:inputs } | Should -Throw '*ARM did not confirm*'
        $global:HealthAdminTestContext.ArgumentsSeen.Count | Should -Be 2
    }

    It 'fails closed for foreign Graph <Dimension> metadata' -ForEach @(
        @{ Dimension = 'tenant'; Variable = 'graphTenant' }
        @{ Dimension = 'actor'; Variable = 'graphActor' }
        @{ Dimension = 'client'; Variable = 'graphClient' }
    ) {
        $global:HealthAdminTestContext[$Variable] = $script:other
        { & $preflight @script:inputs } | Should -Throw '*cached Graph token*'
        Should -Invoke Invoke-RestMethod -ModuleName Health.Administrator -Exactly 1
    }

    It 'rejects singleton-array IDs from CLI and ARM responses' {
        $global:HealthAdminTestContext.CliSubscription = @($script:subscription)
        { & $preflight @script:inputs } | Should -Throw '*exact AzureCloud tenant and subscription*'
        Should -Invoke Invoke-RestMethod -ModuleName Health.Administrator -Exactly 0

        $global:HealthAdminTestContext.CliSubscription = $script:subscription
        $global:HealthAdminTestContext.ArmSubscription = @($script:subscription)
        { & $preflight @script:inputs } | Should -Throw '*ARM did not confirm*'
        Should -Invoke Invoke-RestMethod -ModuleName Health.Administrator -Exactly 1
    }

    It 'rejects matching singleton-array Graph audience and principal claims' {
        $global:HealthAdminTestContext.GraphAudience = @('https://graph.microsoft.com')
        { & $preflight @script:inputs } | Should -Throw '*Graph token contains malformed binding metadata*'
        $global:HealthAdminTestContext.GraphAudience = 'https://graph.microsoft.com'
        $global:HealthAdminTestContext.GraphActor = @($script:actor)
        { & $preflight @script:inputs } | Should -Throw '*Graph token contains malformed binding metadata*'
    }

    It 'reports missing scope and unavailable token separately without requesting consent' {
        $global:HealthAdminTestContext.GraphScopes = 'User.Read'
        $withMissing = & $preflight @script:inputs
        ($withMissing | Where-Object Check -eq GraphDelegatedScopes).Status | Should -Be 'Missing'
        $global:HealthAdminTestContext.GraphTokenAvailable = $false
        $withUnknown = & $preflight @script:inputs
        ($withUnknown | Where-Object Check -eq GraphDelegatedScopes).Status | Should -Be 'Unknown'
    }
}
