# Operations

## Verify

After deployment, inspect the printed resource group, Logic App names, and Teams connection status. In the Azure portal, confirm the lifecycle workflow has a successful run and the alert workflow is enabled. Confirm delivery with an actual health alert when one is available to the tenant.

Run the structured read-only validation before the manual checks:

```powershell
./scripts/Test-Deployment.ps1
```

Use `./scripts/Test-Deployment.ps1 -Plan` to inspect the four checks without
reading the azd environment or making authentication, HTTP, Azure, Graph,
connector, workflow, or delivery calls. The report keeps connection readiness,
subscription freshness, workflow runs, and recipient receipt separate. Missing
safe evidence stays `unknown`; a successful Logic App run never becomes proof
that the Teams recipient saw the message. See [deployment validation and result
contracts](deployment-validation.md).

The legacy `scripts/status.ps1` remains available for a short console view of
the current connection and latest lifecycle run.

Use [notification evidence](notification-evidence.md) to identify which action
ran, diagnose destination or consent problems, and check Teams before replay.

## Rerun and recover

The prompts reuse values stored in the selected azd environment. If bootstrap stops, check the failing step and current Azure resource state before rerunning. Both workflows are already Enabled after provisioning, and a lifecycle run can fail before its Graph role propagates. For a fresh environment, use the [read-only administrator preflight](identity-and-authentication.md#before-running-azd-up) first.

| Observation | Check before rerunning |
| --- | --- |
| ARM or Key Vault 403 | Confirm azd and Azure CLI are in the same intended AzureCloud tenant and subscription. Check effective Azure permissions at the selected group and vault, including vault access policy and secret get/set. These errors do not establish a missing Graph scope. |
| Graph 403 while reading service principals or assigning app roles | Confirm the exact delegated Azure CLI client and signed-in tenant. Check the granted scopes and the operator's effective Entra role. For the assignment write, the documented least-privileged scopes are `Application.Read.All` plus `AppRoleAssignment.ReadWrite.All`. Graph app-role assignment requires the authorized Privileged Role Administrator or Global Administrator. If assignments were pre-staged, verify the two exact service principals and the CLI context's read access. Azure Owner and Teams Administrator do not replace Graph grant authority. |
| Teams consent skipped, link missing, or connection not ready | Skipping exits before workload role assignment. If no link is shown, inspect the exact connection's status in Azure. Confirm that the approved Teams user is entitled to use Teams and can post to the exact channel. An authorized sender can complete the existing connection's supported browser authorization flow. The hook's generated URL is bound to the Azure CLI user and tenant used to request it. Keep the contents out of copied outputs. Inspect readiness again after consent. |
| Lifecycle Graph 401 or 403 | Inspect the lifecycle run and the **lifecycle** managed identity's exact Graph app-role assignment. Confirm it has propagated. A successful operator sign-in or Teams connection does not establish the lifecycle identity's effective Graph permission. |

When the exact scope, effective rights and connection are confirmed, resume the supported bootstrap. This rewrites the connection, requests a consent link and reconciles Graph role assignments. Use a read-only status check if you just need to inspect readiness.

```powershell
azd hooks run postprovision
```

Graph assignment submission and exact readback are reported separately. An unavailable or inconclusive readback does not trigger another write. The deployment summary is a status snapshot. Verify both workload roles and inspect one successful lifecycle create or renewal on the same Graph ID. The workflow runs daily in UTC, requests 42,300 minutes (29 days and 9 hours) per create or renewal, and renews with 10 days or less remaining. A failed or timed-out renewal can relay a Teams warning with 7 days or less remaining. Check the separate Graph readback for an accepted expiration, and use an authorized current Graph read for freshness. An ARM run-history timestamp or a Teams warning alone cannot prove renewal.

The Graph notification `clientState` is generated once as a random Key Vault secret and reused by every ordinary redeployment. Graph's subscription list omits `clientState`; the lifecycle workflow stops if that listing has another page or multiple matches for the exact callback, then retrieves the sole matching subscription by ID and verifies its creator against the deployed lifecycle principal along with its callback, resource, change type and `clientState` before renewal. See the [stage receipts and redeployment precautions](notification-evidence.md#lifecycle-stage-receipts). A missing or mismatched detail response fails closed. The workflow does not adopt, renew, or delete a mismatched subscription. A legacy deployment with no `GRAPH_SUBSCRIPTION_CLIENT_STATE` Key Vault reference also stops before changing the receiver. These cases require the following explicit migration or rotation procedure:

1. Confirm the selected AzureCloud tenant, subscription, resource group, and alert/lifecycle workflows. Disable `la-graph-subscription-management` in the Azure portal and verify its state is **Disabled**. Keep the alert workflow available until the old subscription is gone.
2. Using an authorized Graph context that can see the lifecycle managed identity's subscriptions, enumerate **all pages** of `/beta/subscriptions`. A Global Administrator with the delegated `Subscription.Read.All` permission [can inventory subscriptions from other apps](https://learn.microsoft.com/en-us/graph/api/subscription-list?view=graph-rest-1.0); a normal delegated listing may omit the managed identity's subscription. In memory, compare the full signed alert callback URL from the alert trigger's Azure management `listCallbackUrl` operation with each subscription's `notificationUrl`. Identify exactly one subscription with that callback, `changeType: created`, and resource `/reports/healthmonitoring/alerts` (with or without the leading slash). Because the list omits `clientState`, retrieve that ID through [GET `/beta/subscriptions/{id}`](https://learn.microsoft.com/en-us/graph/api/subscription-get?view=graph-rest-beta) and verify the same ID, lifecycle principal object ID as `creatorId`, callback, resource, change type, and clientState against the current Key Vault secret or the legacy deployed value in memory. Do not display, save, or paste the callback URL or clientState. If the listing or detail is incomplete, ambiguous, mismatched, or inaccessible, stop.
3. Through an authorized Graph administration path, remove **only that verified subscription ID**, or wait for its confirmed expiration if the authorized context cannot delete it. Verify a complete listing no longer contains the exact callback-bound subscription. This creates a notification gap until the new subscription is created; plan the change window accordingly. Do not remove other health-alert subscriptions.
4. For a legacy deterministic-state deployment, set `GRAPH_SUBSCRIPTION_MIGRATION_READY=true` in the current `azd` environment and run `azd provision`. The hook requires the lifecycle workflow to remain Disabled and then creates the protected random secret. Set the marker back to `false` afterward. For a later deliberate rotation of an already protected deployment, run `pwsh ./scripts/Rotate-GraphClientState.ps1 -VerifiedSubscriptionAbsent` while the lifecycle workflow is Disabled, then run `azd provision`. The rotation script creates a new Key Vault secret version; it never prints the value or changes the `akvs://` reference.
5. Complete postprovision consent if needed. Run or await the lifecycle workflow, verify one new Graph subscription is bound to the exact callback and its run succeeded, and confirm an actual health alert reaches the Teams channel. If renewal or creation fails, leave the mismatch fail-closed and investigate; do not restore an unverified subscription.

The rotation flag is an operator assertion of step 3, not a Graph deletion command. The [Graph subscription PATCH operation](https://learn.microsoft.com/en-us/graph/api/subscription-update?view=graph-rest-1.0) cannot change `clientState`, and a [duplicate POST](https://learn.microsoft.com/en-us/graph/api/subscription-post-subscriptions?view=graph-rest-1.0) for the same resource/change type can return 409. Never overwrite the Key Vault secret in place while the old subscription is active.

## Prepare a historical callback exposure assessment

This preparation does not assert that any environment, host history, pipeline, or retained artifact has been assessed. Complete the target-bound inventory and obtain separate approval before rotating an access key, changing a Graph subscription, deleting an environment value or artifact, or testing delivery.

The alert workflow callback is a signed bearer credential. Its Logic Apps Primary access key and the Graph subscription `clientState` are separate credentials: regenerating the callback access key does not rotate `clientState`, and rotating `clientState` does not invalidate a callback URL. Microsoft documents that [regenerating an access key invalidates URLs signed with the old key](https://learn.microsoft.com/en-us/azure/logic-apps/set-up-security-permissions#regenerate-access-keys). The current template's `listCallbackUrl` call uses Logic Apps' default Primary key and passes the result directly into the lifecycle workflow's secure `NotificationUrl` parameter.

Prepare a redacted assessment packet with these boundaries:

1. Record the selected AzureCloud tenant and subscription, resource group, alert workflow resource ID, lifecycle workflow resource ID, and alert trigger resource ID ending in `/triggers/When_a_HTTP_request_is_received`. Verify that every resource is owned by the selected `azd` environment. Record IDs and states only; do not record a callback URL, signature, `clientState`, token, or other secret.
2. Inventory the exact `azd` environment names through a name-only metadata source. For each selected environment, use an approved value-safe check that returns only whether the legacy key `GRAPH_NOTIFICATION_URL` exists. Do not run `azd env get-values` or `azd env get-value` interactively because those commands can disclose values. Stop if presence cannot be established without exposing the value.
3. Identify locations that an authorized operator must assess for pre-PR #8 disclosure: terminal scrollback or transcripts, local command logs, CI run logs and artifacts, issue or support attachments, copied deployment output, and retained environment backups. For each location, record only its owner, retention boundary, assessment state, and an opaque evidence reference. Never inspect or copy secret-bearing content into the packet. An unassessed or inaccessible location remains an explicit gap.
4. Define the impact window before requesting rotation. Disabling `la-graph-subscription-management`, removing or expiring the exact verified Graph subscription, and regenerating the Primary access key create a notification gap until provisioning refreshes the lifecycle workflow and a new subscription is verified. Regeneration also invalidates every callback URL for a request trigger in the exact alert workflow that was signed with the old Primary key; inventory those consumers before requesting the action.

If the assessment supports a separate rotation request, bind that request to the recorded resource IDs and require this fail-closed sequence:

1. Disable the exact lifecycle workflow and verify **Disabled**. Use the complete-list and exact-detail ownership checks in the preceding procedure to identify the sole Graph subscription bound to the alert callback. Enumerate all pages and stop if any page or continuation cannot be retrieved, or on ambiguity, mismatch, missing access, or any target drift.
2. Through a separately authorized Graph administration path, delete only the verified subscription ID or wait for its confirmed expiration. Verify its absence from a complete listing. Do not alter another subscription.
3. Through a separately authorized Azure management path, use the [workflow access-key API](https://learn.microsoft.com/en-us/rest/api/logic/workflows/regenerate-access-key?view=rest-logic-2019-05-01) exactly against `POST {alert-workflow-resource-id}/regenerateAccessKey?api-version=2019-05-01` with body `{ "keyType": "Primary" }`. Stop unless the response succeeds for the recorded tenant, subscription, resource group, and workflow. Never print or retain the old or new callback URL.
4. During the controlled change window, run `azd provision` for the exact selected environment. The current template calls `listCallbackUrl` for `When_a_HTTP_request_is_received`, passes the result into the lifecycle workflow's secure `NotificationUrl` parameter, and sets that workflow's state to **Enabled**. Provisioning is therefore the release point: the recurrence can run as soon as deployment re-enables the lifecycle workflow. Immediately verify successful deployment, the exact target binding without reading the URL, the Enabled state, and the first lifecycle run. If any of those checks fails or cannot be completed, disable the exact lifecycle workflow and stop.
5. Allow the Graph subscription to be recreated only through that ordinary lifecycle path. Verify the sole subscription's exact ID, callback, resource, change type, and `clientState` using the value-safe checks above. Actual alert receipt remains a separate delivery gate.
6. Only after successful recreation and verification, request separate approval to remove the one legacy `GRAPH_NOTIFICATION_URL` entry and any confirmed historical artifacts under their owners' retention rules. If any step fails, keep the lifecycle workflow disabled, preserve the redacted evidence, and do not delete environment entries or historical records.

The completion receipt contains the selected resource IDs, old-subscription ID and absence result, access-key operation status, deployment and lifecycle run IDs, new-subscription ID, timestamps, assessment state for each historical location, and approved cleanup outcomes. It never contains callback URLs, signatures, `clientState`, environment values, tokens, message data, or copied log content.

## Cleanup

Keep the receiver, callback, and exact lifecycle workflow with its system-assigned identity available until you finish Graph reconciliation. Schedule a change window and pause provisioning and manual runs or resubmissions. Provisioning enables the lifecycle workflow again.

1. Record the tenant, Azure subscription, environment, workflow resource ID, lifecycle principal object ID, and exact Graph subscription ID. If the subscription ID is unknown, use an authorized complete listing and the [exact-detail ownership checks](#rerun-and-recover). Verify that Graph's `creatorId` matches the lifecycle principal object ID and compare the callback, resource, change type and clientState in memory. Retain IDs only. Reconcile any earlier owner or callback generation separately.
2. Disable the exact lifecycle workflow and verify **Disabled**. Wait for every existing run to finish before removing a subscription. A disabled Consumption workflow can finish in-progress or pending runs, including a renewal already in flight. Keep the receiver and its callback available through this step. [Microsoft Logic Apps shutdown behavior](https://learn.microsoft.com/en-us/azure/logic-apps/manage-logic-apps-with-azure-portal)
3. Record intentional shutdown and [qualify the inventory reader](#paired-shutdown-evidence) while the owned subscription is still active. A failed deployment can also leave a disabled workflow. Resolve the deployment phase before treating the workflow as intentionally stopped.
4. For the expiry path, keep the lifecycle workflow disabled and the receiver available. After the recorded expiry, confirm absence under the same qualified Graph observer. Keep provisioning, resubmissions and manual runs paused through reconciliation.
5. Separately authorized removal remains a distinct path. Only a separately approved execution path for the creating identity may remove the exact verified ID. This repository has no owner-run delete action. Cross-application read access grants no such authority. Retain independent operation evidence and verify absence under the qualified observer. Reconcile an uncertain result through reads before considering any further write. The paired expiry check cannot certify early removal. [Microsoft Graph subscription deletion](https://learn.microsoft.com/en-us/graph/api/subscription-delete?view=graph-rest-beta)

### Paired shutdown evidence

Use the existing authorized Azure CLI context. The verifier needs ARM reads
of the selected subscription, workflow and runs. For Graph it checks the
delegated Global Administrator role, `Subscription.Read.All` and
`HealthMonitoringAlertConfig.Read.All` or the existing read/write equivalent.
Token metadata is advisory. The operator object ID and application ID come
from the actual Graph token (`appid` for v1 or `azp` for v2). ARM provenance
is recorded independently and the ARM reader can change. No new grant,
sign-in or token transfer is part of verification. See the Graph
[list visibility](https://learn.microsoft.com/en-us/graph/api/subscription-list?view=graph-rest-beta#advanced-scenarios)
and [exact read](https://learn.microsoft.com/en-us/graph/api/subscription-get?view=graph-rest-beta#permissions)
requirements.

Use a private, access-controlled directory outside the checkout and shared
logs. Use an existing absolute path without links, with access restricted
to the operator on Unix (0700) or an equivalent private Windows ACL.
Maintain a separate trusted change record with a unique shutdown GUID,
the intended target, the authorized disable, and the verified owner and
subscription from a private workload receipt or the in-memory checks above.
The workload receipt alone cannot qualify the inventory reader.

Only set `VerifiedShutdownRecord` after checking that record. In each phase
use the same recorded values. With PowerShell 7.6 or later, run the first
observation after disable and drain.

```powershell
$shutdown = @{
    TenantId = $tenantId
    SubscriptionId = $azureSubscriptionId
    ResourceGroup = $resourceGroup
    EnvironmentName = $environment
    LifecyclePrincipalId = $originalLifecyclePrincipalId
    GraphSubscriptionId = $graphSubscriptionId
    ShutdownId = $shutdownId
    EvidenceDirectory = $privateDirectory
    VerifiedShutdownRecord = $true
}
$positive = ./scripts/Test-SubscriptionShutdown.ps1 @shutdown -Qualify
```

Require `VisibilityQualified`. Record its opaque `Reference` separately in
the protected change record. A complete listing must contain the exact item
once, and the same Graph context must read its exact ID successfully.
The verified detail supplies the UTC expiry. Both reads and their ARM
bracket must finish before expiry. Check the private observation's
`expiryUtc`. Retire this qualification if a renewal, identity or deployment
change, visibility loss or interruption occurs. Reconcile outstanding writes
and qualify again under a fresh change record while the lease is active.

After that UTC expiry, recover `$qualificationReference` from trusted custody
and check that the matching positive file is the original, current record
from this change window. Only then attest `TrustedQualification`.

```powershell
$post = ./scripts/Test-SubscriptionShutdown.ps1 @shutdown -Confirm `
    -QualificationReference $qualificationReference -TrustedQualification
```

Require `QualifiedAbsenceObservedAfterExpiry`. The verifier repeats the
eligibility checks, matches the same Graph tenant, operator and client,
checks a complete listing for both the recorded ID and other Health
subscriptions from this owner, and requires an exact-ID HTTP 404 with the
[Graph error envelope](https://learn.microsoft.com/en-us/graph/errors).
Both the point check and paired confirmation accept only the exact codes
`ResourceNotFound` and `itemNotFound`. Every code within `innerError`,
`innererror` or `details` must agree with the top-level code. Authorization
errors, unknown codes, conflicting details and unrecognized error fields
remain inconclusive even on HTTP 404. No absence receipt is produced.
Do not infer absence or its cause from the provider message.
The observation establishes neither continuous absence nor its cause.
Natural expiry and separately authorized removal require independent evidence.

Each observation brackets Graph with exact disabled workflow reads and
complete terminal run inventories within five minutes. Run IDs and statuses
must agree inside each bracket. History may age out between observations.
The operational definition, workflow version, change time and original
identity must still match across both. Two snapshots cannot prove continuous
quiescence. The latest-run deployment validator cannot replace these reads.

Private files `health-<shutdown-guid>-qualify.json` and
`health-<shutdown-guid>-confirm.json` are create-only. Preserve any partial
file and investigate before starting a fresh record. Restrict these records
to the authorized operators. Share only status and opaque reference. The
digest links the exact bytes and detects accidental changes. It does not
authenticate a provider read. Never substitute manually supplied JSON or
a recomputed digest for trusted provenance.

If the CLI lacks visibility, an already approved separate inventory client
can document equivalent paired reads under the same operator and client in
both phases, correlated with each independently authorized ARM bracket.
Keep that evidence in its own trusted process. The script accepts no external
bearer tokens or imported observations. Without both phases defer down.
Calling the verifier without phase arguments retains the private legacy
`OwnerBoundAbsenceObserved` point observation labeled `Unqualified`. It
cannot satisfy the paired requirement.

### Interrupted provisioning

The verifier recognizes reviewed operational definitions present in the
checkout (v2 and, when integrated, v3 with matching principal, tenant and
workflow bindings). Unknown, missing or inconsistent definitions cannot
qualify. The two-step identity deployment can leave the same resource
disabled with only `Await_identity_binding`. Treat `BootstrapInterrupted`
as a hold even with zero active runs. Keep the receiver and identity available.
Use authorized reads to reconcile the ARM deployment, last operational owner,
Graph ID and uncertain writes. Never enable the placeholder as a repair.
Coordinate a deliberate redeployment or separately approved recovery plan
with the change owner. No override or recovery record authorizes down through
this verifier.

### Separate Azure cleanup

After authoritative Graph reconciliation and separate authorization, run
`azd down --environment <environment>` and confirm the displayed Azure target
before proceeding. Record resource-group absence separately. The template
does not invoke Graph cleanup in an azd hook. Keep Key Vault soft-delete
retention unless recovery or purge is separately authorized.
