#Requires -Version 7.6
[CmdletBinding()]
param(
    [Parameter(Mandatory)][guid] $SubscriptionId,
    [Parameter(Mandatory)][guid] $TenantId,
    [Parameter(Mandatory)][string] $TeamsChannelLink
)

$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'Health.Administrator.psm1')
Test-HealthAdministratorContext -SubscriptionId $SubscriptionId -TenantId $TenantId -TeamsChannelLink $TeamsChannelLink
