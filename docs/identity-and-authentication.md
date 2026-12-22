# Identity and authentication

## Before running azd up

Use PowerShell 7.6 or later on Windows with the normal `azd` and Azure CLI browser or operating-system sign-in. Confirm both tools are using the intended AzureCloud tenant and subscription. The Teams channel link must belong to that tenant. The channel must be accessible to the approved Teams sender.

| Identity | Authorization used by this template |
| --- | --- |
| Azure deployment operator | Azure RBAC to select or create the resource group, provision the deployment, write both Logic Apps and the Teams API connection, and create or manage the environment Key Vault and its access policy. The preprovision hook grants the selected Azure CLI operator secret get/set on that vault and stores the Key Vault reference in azd. |
| Graph assignment operator | The Windows postprovision hook uses the signed-in **Azure CLI application's delegated Microsoft Graph token** in the selected tenant. The [role assignment API](https://learn.microsoft.com/en-us/graph/api/serviceprincipal-post-approleassignments) documents delegated `Application.Read.All` plus `AppRoleAssignment.ReadWrite.All` as least privileged for this write. A **Privileged Role Administrator or Global Administrator** must be authorized for assignment of Microsoft Graph application roles. This role does not give the Azure CLI token missing scopes. |
| Teams sender | The user authorizes the Microsoft Teams API connection in the browser. The connector posts as that user to the selected channel. Check Teams entitlement and access to that exact channel before starting. This is independent of Azure RBAC and the Graph workload application roles. |

If Azure and Graph duties are split, plan who will complete the recorded postprovision step. The hook still needs effective directory read access to confirm a pre-staged assignment. Confirm the exact client, tenant, signed-in operator, and appropriate scopes before relying on that session. Do not grant broader access to the shared CLI client to get past a failed preflight. [Microsoft Graph admin consent guidance](https://learn.microsoft.com/en-us/entra/identity/enterprise-apps/grant-admin-consent)

Run the optional administrator preflight from a checkout, before an azd environment or its Azure resources exist. Use the approved selectors and the copied channel link. Enter the link through a normal PowerShell prompt to keep it out of command history.

```powershell
$channelLink = Read-Host 'Paste the approved Teams channel link'
./scripts/Test-AdministratorPreflight.ps1 -SubscriptionId <subscription-id> -TenantId <tenant-id> -TeamsChannelLink $channelLink
Remove-Variable channelLink
```

The preflight uses the existing Azure CLI session for one exact ARM subscription GET and in-memory Graph token metadata. It checks the Teams link structure and tenant without contacting the channel. A malformed link, mismatched context, or unverified Enabled subscription stops the check. Missing delegated scopes are reported explicitly. Unknown Azure write access, Entra role, or Teams readiness do not make the command fail. Verify these independently before relying on them. Workload assignments are deferred until the identities exist. This command does not authenticate interactively, request consent, or initialize an azd environment.

The separate `GraphShutdownInventory` result checks whether the cached Graph token declares the role and scopes needed for the [shutdown inventory](operations.md#cleanup). A pass is an advisory claims check. Before shutdown, confirm the chosen client can list across applications and read the exact Graph subscription while it is still present. The provisioning operator, Graph inventory reader, and lifecycle managed identity can be different principals. The lifecycle managed identity remains the subscription owner. An Azure CLI sign-in or a passing assignment preflight does not supply the shutdown permissions. [Azure CLI maintainer notes on preauthorized Graph scopes](https://github.com/Azure/azure-cli/issues/30878)

## Workload identities

Bicep creates two distinct system-assigned managed identities. Azure Logic Apps HTTP actions use their own identity with Microsoft Graph as the audience.

| Identity | Microsoft Graph application role | Actual runtime calls |
| --- | --- | --- |
| Alert workflow | `HealthMonitoringAlert.Read.All` | Reads alert details after validating the notification. The separately authorized Teams connector posts the message. |
| Lifecycle workflow | `HealthMonitoringAlertConfig.ReadWrite.All` | Lists, creates, reads back and renews subscriptions for `/reports/healthmonitoring/alerts` at `/beta/subscriptions`. This is the client that owns subscriptions created by the deployed workflow. |

Keep the lifecycle workflow and its system-assigned identity together until subscription teardown completes. Replacing it creates a different Graph client. The template registers no separate application and stores no app client secret. The independent notification `clientState` is a random Key Vault secret injected as a secure deployment parameter. The Logic App identities do not need Key Vault access.

## Teams consent and readiness

Each postprovision run writes the Teams API connection and requests a browser consent link from Azure for that exact resource. It displays the link only when Azure returns one and does not report the connection already authenticated. A rerun is therefore an Azure write even if the connection already exists. It uses the current Azure CLI user's Graph `/me` object ID and the selected tenant as the link context. Resolve the intended sender before requesting a link. Use the link only for the approved sender and exact connection. A static link, a link for another account or tenant, and the signed Graph callback URL are unsuitable. Keep link values, tokens and callback URLs out of shared logs and issues.

The prompt's `skip` exits postprovision before assigning either workload role. A missing link can leave an unauthorized connection even though the script reaches the deployment summary. Confirm the exact connection reports `Authenticated`, `Connected`, or `Ready`. Then verify the sender and target independently of the Graph subscription result. See [postprovision troubleshooting](operations.md#rerun-and-recover).

Microsoft Graph supports both [delegated and application permissions](https://learn.microsoft.com/en-us/graph/api/subscription-post-subscriptions?view=graph-rest-beta) for the Health Monitoring alert resource. An explicitly approved client can test the subscription lifecycle with a disposable HTTPS callback without a Teams connector. That trial does not qualify the maintained deployment or Teams delivery.

## Security boundaries

Microsoft Graph health monitoring uses beta APIs. Verify the intended tenant's Health Monitoring entitlement and the Teams sender's separate Teams entitlement before relying on a delivery route. Keep the Teams channel link and generated authorization link in the approved operator flow. Keep tokens, clientState values and signed callback URLs out of logs, shared output and issue reports. Follow the [separate subscription cleanup](operations.md#cleanup) before removing the lifecycle identity.
