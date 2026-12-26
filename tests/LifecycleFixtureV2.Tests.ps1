BeforeAll {
    $repoRoot = Split-Path $PSScriptRoot -Parent
    Import-Module (Join-Path $repoRoot 'scripts/Health.LifecycleFixture.psm1') -Force
    $v2Path = Join-Path $repoRoot 'validation/profiles/health-logic-fixture.v2.json'
    $v2SourcePath = 'infra/lifecycle-workflow-definition.v2.json'
    function Read-LocalFixtureJson([string]$Path) {
        Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json -AsHashtable -DateKind String
    }
}

Describe 'Health #17 offline successor profile' {
    It 'separately pins the historical successor to an exact ancestor without changing M1 selection' {
        $v1 = Get-HealthFixturePlan -RepositoryRoot $repoRoot
        $v2 = Get-HealthFixturePlan -RepositoryRoot $repoRoot -ProfilePath $v2Path
        $v1.Profile.profileVersion | Should -BeExactly '1.0.0'
        $v1.SourceCommit | Should -BeExactly '4d3273335aed8f59dc4df2151f28e8694dced7d9'
        $v1.Profile.accounting.billableActionActivations | Should -Be 32
        $v1.InclusiveTriggerCount | Should -Be 5
        $v1.SourceHashes.Contains($v2SourcePath) | Should -BeFalse
        $v2.Profile.profileVersion | Should -BeExactly '2.0.0'
        $v2.SourceCommit | Should -BeExactly '6e325050f0e3bd74542c4849013225e7d9026c24'
        $v2.SourceHashes.Contains('infra/lifecycle-workflow-definition.json') | Should -BeFalse
        $v2.SourceHashes['infra/workflow-definition.json'] | Should -BeExactly $v1.SourceHashes['infra/workflow-definition.json']
        $v2.SourceHashes[$v2SourcePath] | Should -BeExactly (Get-FileHash -LiteralPath (Join-Path $repoRoot $v2SourcePath) -Algorithm SHA256).Hash
        $v2.Cases[2].source | Should -BeExactly $v2SourcePath
        Get-Content -LiteralPath (Join-Path $repoRoot 'infra/main.bicep') -Raw |
            Should -Match "loadTextContent\('lifecycle-workflow-definition\.v3\.json'\)"
    }

    It 'exports only the modeled successor requests and derives its conservative budget from the graph' {
        $plan = Get-HealthFixturePlan -RepositoryRoot $repoRoot -ProfilePath $v2Path
        $out = Join-Path $TestDrive 'successor-export'
        Export-HealthLogicFixture -Plan $plan -OutputDirectory $out | Out-Null
        $manifest = Read-LocalFixtureJson (Join-Path $out 'manifest.json')
        $definition = Read-LocalFixtureJson (Join-Path $out 'cases/lifecycle-create/definition.json')
        $branch = $definition.actions.Check_existing_subscription.actions
        $manifest.sourceCommit | Should -BeExactly $plan.SourceCommit
        $manifest.profileVersion | Should -BeExactly '2.0.0'
        $manifest.dependencies.Graph | Should -BeFalse
        $manifest.dependencies.Teams | Should -BeFalse
        $manifest.dependencies.managedIdentity | Should -BeFalse
        $manifest.dependencies.externalProviderCalls | Should -BeFalse
        $manifest.budget.approval | Should -BeExactly 'proposal-only'
        $requestCount = @($definition.actions.Values | Where-Object { $_.type -eq 'Http' }).Count +
            @($branch.Values | Where-Object { $_.type -eq 'Http' }).Count
        $requestCount | Should -Be 3
        $manifest.budget.outerTriggerInvocations | Should -Be 3
        $manifest.budget.nestedStubTriggerInvocations | Should -Be $requestCount
        $manifest.budget.configuredRetryAttempts | Should -Be 0
        $manifest.budget.inclusiveTriggerTotal | Should -Be (3 + $requestCount)
        # The create path can reach one mismatch termination after the last read.
        $createWorstCase = $definition.actions.Count + $branch.Count + 1 + $requestCount
        $createWorstCase | Should -Be 17
        $manifest.caseAccounting[2].worstCaseActionActivations | Should -Be $createWorstCase
        $manifest.budget.worstCaseBillableActionActivations | Should -Be (14 + 9 + $createWorstCase)
        $manifest.budget.billableActionActivationLimit | Should -Be 40
        $definition.actions.Compose_requested_expiration.inputs | Should -BeExactly '2030-01-01T00:00:00Z'
        $branch.Read_created_subscription.runAfter.Create_reply_is_bound_to_an_id | Should -Be @('Succeeded')
        $branch.Verify_created_subscription.runAfter.Read_created_subscription | Should -Be @('Succeeded')
        $readback = $branch.Read_created_subscription.inputs.body.fixtureReply.body
        $readback.id | Should -BeExactly $branch.Create_subscription.inputs.body.fixtureReply.body.id
        $readback.notificationUrl | Should -BeExactly "@parameters('FixtureStubCallback')"
        $readback.clientState | Should -BeExactly "@parameters('GraphSubscriptionClientState')"
        $readback.expirationDateTime | Should -BeExactly $definition.actions.Compose_requested_expiration.inputs
        foreach ($http in @($definition.actions.List_subscriptions, $branch.Create_subscription, $branch.Read_created_subscription)) {
            $http.inputs.retryPolicy.type | Should -BeExactly 'none'
            $http.inputs.uri | Should -BeExactly "@parameters('FixtureStubCallback')"
        }
        $stub = Read-LocalFixtureJson (Join-Path $out 'cases/lifecycle-create/response-stub-definition.json')
        $stub.actions.Count | Should -Be 1
        $stub.actions.Return_fixture_response.type | Should -BeExactly 'Response'
    }

    It 'rejects cross-version selection, wrong commit and historical accounting on the successor' {
        $draft = Read-LocalFixtureJson $v2Path
        $v1 = Get-HealthFixturePlan -RepositoryRoot $repoRoot
        $bad = Join-Path $TestDrive 'wrong-version.json'
        $draft.profileVersion = '1.0.0'
        $draft | ConvertTo-Json -Depth 50 | Set-Content -LiteralPath $bad
        { Get-HealthFixturePlan -RepositoryRoot $repoRoot -ProfilePath $bad } | Should -Throw '*identity*'
        { Get-HealthFixturePlan -RepositoryRoot $repoRoot -ProfilePath $v2Path -SourceCommit $v1.SourceCommit } | Should -Throw '*identity mismatch*'
        $draft = Read-LocalFixtureJson $v2Path
        $draft.accounting = $v1.Profile.accounting
        $draft | ConvertTo-Json -Depth 50 | Set-Content -LiteralPath $bad
        { Get-HealthFixturePlan -RepositoryRoot $repoRoot -ProfilePath $bad } | Should -Throw '*accounting*'
    }

    It 'requires pinned ancestry and refuses a successor source edit after planning' {
        $plan = Get-HealthFixturePlan -RepositoryRoot $repoRoot -ProfilePath $v2Path
        $isolated = Join-Path $TestDrive 'successor-history'
        & git clone --no-hardlinks --quiet --no-checkout -- $repoRoot $isolated
        if ($LASTEXITCODE -ne 0) { throw 'Unable to copy the local fixture history.' }
        & git -C $isolated checkout --quiet --detach $plan.SourceCommit
        if ($LASTEXITCODE -ne 0) { throw 'Unable to check out the pinned successor source.' }
        $isolatedPlan = Get-HealthFixturePlan -RepositoryRoot $isolated -ProfilePath $v2Path
        Add-Content -LiteralPath (Join-Path $isolated $v2SourcePath) -Value ' '
        $out = Join-Path $TestDrive 'must-not-export-drift'
        { Export-HealthLogicFixture -Plan $isolatedPlan -OutputDirectory $out } | Should -Throw '*Pinned source drift*'
        Test-Path -LiteralPath $out | Should -BeFalse
        $earlier = Join-Path $TestDrive 'earlier-history'
        & git clone --no-hardlinks --quiet --no-checkout -- $repoRoot $earlier
        if ($LASTEXITCODE -ne 0) { throw 'Unable to copy the earlier fixture history.' }
        & git -C $earlier checkout --quiet --detach 4d3273335aed8f59dc4df2151f28e8694dced7d9
        if ($LASTEXITCODE -ne 0) { throw 'Unable to check out the earlier pinned history.' }
        { Get-HealthFixturePlan -RepositoryRoot $earlier -ProfilePath $v2Path } | Should -Throw '*not an ancestor*'
    }
}
