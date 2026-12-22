#Requires -Version 7.6
$ErrorActionPreference = 'Stop'

Import-Module (Join-Path $PSScriptRoot 'Health.Administrator.psm1')

function Import-AzdEnvironment {
    $values = azd env get-values --cwd (Split-Path $PSScriptRoot -Parent)
    if ($LASTEXITCODE -ne 0) { throw 'The current azd environment could not be read.' }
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

function Set-AzdValue {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Name,
        [Parameter(Mandatory = $true)]
        [AllowEmptyString()]
        [string]$Value
    )

    azd env set $Name $Value --cwd (Split-Path $PSScriptRoot -Parent) | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "The $Name environment value could not be saved." }
    Set-Item -Path "env:$Name" -Value $Value
}

function Read-ValueWithDefault {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Prompt,
        [Parameter(Mandatory = $false)]
        [string]$DefaultValue = ''
    )

    $displayPrompt = if ([string]::IsNullOrWhiteSpace($DefaultValue)) {
        $Prompt
    } else {
        "$Prompt (default: $DefaultValue)"
    }

    $value = Read-Host $displayPrompt
    if ([string]::IsNullOrWhiteSpace($value)) {
        return $DefaultValue
    }

    return $value.Trim()
}

Import-AzdEnvironment

if ([string]::IsNullOrWhiteSpace($env:LOGIC_APP_NAME)) {
    $logicAppName = Read-ValueWithDefault -Prompt 'Logic App name' -DefaultValue 'la-entra-health-alerts'
    if ([string]::IsNullOrWhiteSpace($logicAppName)) {
        throw 'A Logic App name is required.'
    }

    Set-AzdValue -Name 'LOGIC_APP_NAME' -Value $logicAppName
}

if ([string]::IsNullOrWhiteSpace($env:TEAMS_CHANNEL_LINK)) {
    Write-Host 'In Microsoft Teams, right-click the target channel, select Copy link, then paste it here.'
    $teamsChannelLink = Read-ValueWithDefault -Prompt 'Paste the Teams channel link'
    if ([string]::IsNullOrWhiteSpace($teamsChannelLink)) {
        throw 'TEAMS_CHANNEL_LINK must be provided before running azd provision.'
    }

    Set-AzdValue -Name 'TEAMS_CHANNEL_LINK' -Value $teamsChannelLink
}

$env:TEAMS_CHANNEL_LINK = (azd env get-value TEAMS_CHANNEL_LINK)

if ([string]::IsNullOrWhiteSpace($env:TEAMS_CHANNEL_LINK)) {
    throw 'TEAMS_CHANNEL_LINK must be provided before running azd provision.'
}

$channel = Resolve-HealthTeamsChannel -Link $env:TEAMS_CHANNEL_LINK -TenantId $env:AZURE_TENANT_ID
Set-AzdValue -Name 'TARGET_CHANNEL_ID' -Value $channel.ChannelId
Set-AzdValue -Name 'TARGET_CHANNEL_DISPLAY_NAME' -Value $channel.ChannelDisplayName
Set-AzdValue -Name 'TARGET_TEAM_ID' -Value $channel.TeamId
Set-AzdValue -Name 'TARGET_TENANT_ID' -Value $channel.TenantId
