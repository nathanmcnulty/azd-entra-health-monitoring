# Entra Health Monitoring

Deploy an Azure workflow that forwards Microsoft Entra health alerts to a Microsoft Teams channel and renews its Microsoft Graph subscription. A random Graph notification validation secret is held in Azure Key Vault; the template does not create an app registration or client secret.

This template helps an administrator:

1. Receive Microsoft Entra health alert notifications in Teams.
2. Keep the Graph health-alert subscription renewed automatically.
3. Monitor connection, subscription, and workflow status without storing an app secret.

> This is a beta Graph health-monitoring integration. It uses Microsoft Graph `/beta` resources and may require consent for the managed-identity permissions described in the documentation.

## Quickstart

### Before you begin

Install:

- [Azure Developer CLI](https://learn.microsoft.com/azure/developer/azure-developer-cli/install-azd) 1.23.0 or later
- [Azure CLI](https://learn.microsoft.com/cli/azure/install-azure-cli)
- PowerShell 7.6 or later on Windows

Before `azd up`, confirm the selected Azure tenant and subscription, the operator’s Azure resource and Key Vault access, and the delegated Azure CLI Graph context for role assignment. Assigning Microsoft Graph application roles requires a **Privileged Role Administrator or Global Administrator** with the needed client scopes. Confirm the Teams sender and channel separately. Run the [read-only administrator preflight](docs/identity-and-authentication.md#before-running-azd-up) before provisioning.

Have a Microsoft Teams channel ready. During setup, copy its channel link. A user or service account must complete the browser consent for the Teams connection; use the identity that should appear as the sender of alert messages.

The normal Azure CLI and operating-system/browser sign-in flows are used. Cached sessions are reused when they match the selected tenant. Device-code authentication is never used.

### Deploy

```powershell
azd init -t nathanmcnulty/azd-entra-health-monitoring && azd up
```

The guided setup asks for an alert Logic App name and Teams channel link, lets `azd` select or create the resource group, and pauses for Teams browser consent when required. It validates that the Teams link belongs to the selected Azure tenant before provisioning.

## What gets deployed

The preprovision hook creates or reuses an environment-bound Key Vault secret. Provisioning creates two Logic App Consumption workflows and one Teams API connection:

- An alert workflow receives Graph health-alert change notifications, reads alert details with its managed identity, and posts them to Teams.
- A lifecycle workflow runs daily, creates the Graph subscription when missing, renews it before expiration, and relays renewal warnings to the alert workflow.
- System-assigned managed identities are granted only the documented Graph application roles.

The Key Vault secret stays stable across redeployments and renewals. The current `azd` environment stores only its Key Vault reference. The Teams connection is user-authorized during setup.

```mermaid
flowchart LR
  G[Microsoft Graph beta health alerts] --> S[Graph subscription]
  S --> A[Alert Logic App]
  A --> T[Teams channel]
  L[Daily lifecycle Logic App] --> S
  L --> A
```

## Verify the deployment

After `azd up`:

1. Confirm the Teams connection reports `Authenticated`, `Connected`, or `Ready`.
2. Check the printed Logic App names and resource group in the deployment summary.
3. Confirm the lifecycle workflow has a successful run in the Azure portal.
4. Send or wait for a health alert that your tenant is entitled to receive and confirm the Teams message.

Run `./scripts/Test-Deployment.ps1` for a bounded, read-only report. It keeps
connection readiness, Graph subscription freshness, workflow execution, and
recipient receipt as separate evidence. A ready connection or successful run
never proves that a recipient saw a Teams message.

Use `azd hooks run postprovision` to resume Teams consent or bootstrap steps after an interrupted run. See [operations](docs/operations.md) for status and troubleshooting.

## Upgrade an existing project

Use the reviewed target release to preview and apply a local file upgrade.
The helper preserves azd environment and ownership state. See
[standalone upgrades and release notices](docs/solution-upgrades.md).

## Documentation

| Guide | Use it for |
| --- | --- |
| [Identity and authentication](docs/identity-and-authentication.md) | Roles, Graph consent, Teams consent, and sign-in boundaries |
| [Configuration](docs/configuration.md) | Inputs, derived values, defaults, and supported automation |
| [Architecture](docs/architecture.md) | Components, identities, data flow, and beta API boundary |
| [Operations](docs/operations.md) | Verification, reruns, monitoring, troubleshooting, and cleanup |
| [Deployment validation](docs/deployment-validation.md) | Read-only checks, evidence boundaries, and shared-contract decisions |
| [Development and publishing](docs/development.md) | Contributor checks, packaging, CI, and publishing |
| [Agent-assisted deployment](docs/agent-assisted-deployment.md) | Safe administrator-plus-agent workflow |

## Cleanup

First disable the lifecycle workflow, allow existing runs to finish, and keep its managed identity and callback until the exact Graph subscription is deleted or confirmed expired. Follow the [subscription cleanup and read-only verification procedure](docs/operations.md#cleanup) before running `azd down`. Verify the selected azd environment at the confirmation prompt and keep Key Vault soft-delete retention unless purge is separately authorized.

## Security

The workflows use managed identities and no app client secret. Their Graph notification `clientState` is a protected Key Vault secret. Review the [security boundaries](docs/identity-and-authentication.md#security-boundaries) before granting Graph admin consent, and report vulnerabilities through the repository's security policy.
