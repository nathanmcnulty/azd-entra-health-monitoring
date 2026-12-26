# Notification evidence

Start with [deployment validation](deployment-validation.md) for connection
readiness and run status. For a specific event, inspect the matching actions
in the selected tenant's alert and lifecycle workflows. Use action names,
statuses, run references, and UTC times. Keep callback URLs, validation
tokens, clientState, connection credentials, raw provider output, channel
identifiers, and message bodies out of shared evidence.

| Native evidence | What it establishes |
| --- | --- |
| `Return_validation_token` returns HTTP 200 with the decoded token as plain text | The callback answered the Graph validation challenge. This branch exits without processing an alert or posting to Teams. Check `Create_subscription` separately for Graph's create result. |
| Lifecycle operation | Check the [stage receipts](#lifecycle-stage-receipts) for the operation and independent readback. A successful daily run can also mean renewal was unnecessary. |
| `Acknowledge_notification` returns HTTP 202 | The receiver acknowledged the request before inspecting clientState or attempting downstream delivery. For an alert, follow the matching loop iteration through the clientState, case-normalized `created` change type, and nonempty ID gate, then check `Get_alert_details` for the managed-identity Graph lookup. The HTTP trigger validates declared field types. The signed callback and shared clientState are the ingress checks. The managed identity authenticates the outbound Graph read. |
| `Post_message_in_a_chat_or_channel` succeeds | The user-authorized Teams connector reported success for the configured channel. A near-expiration alert can trigger a separate `Post_near_expiration_warning` after that success. A run-level status alone cannot identify the outcome of either post. |
| `Relay_lifecycle_warning` succeeds | The receiver accepted the warning request. The relay runs after a failed PATCH within the seven-day warning window. Check the receiver's shared-clientState gate and `Post_internal_message_to_teams` for connector evidence. The lifecycle workflow explicitly fails after the warning check even when the relay succeeds. |
| An authorized observer finds the matching message in the intended channel | Recipient-visible evidence for that message. Correlate the alert ID shown in the message or the specific lifecycle warning and its time with the relevant action. Record only a safe confirmation and opaque evidence reference. |

## Lifecycle stage receipts

The deployment first provisions the same lifecycle resource disabled with
an inert definition. ARM returns its system-assigned tenant and principal IDs.
The enabled definition receives these and the full workflow resource ID
(including the Azure subscription and group). This happens on redeploy too.
Schedule a change window, drain existing runs and avoid concurrent deployments.
An interrupted deployment can leave renewal disabled. Check the resource,
identity and previous subscription before resuming. Do not enable the placeholder
or provision during shutdown.

Graph's [subscription resource](https://learn.microsoft.com/en-us/graph/api/resources/subscription?view=graph-rest-beta#properties)
defines optional read-only `creatorId` as the service principal object ID
for application access and the signed-in user ID for delegated access.
`applicationId` cannot substitute. The list selects a candidate by callback,
resource and change type. A continuation or multiple matches stops the run.
The exact GET must match the principal, subscription ID, callback, resource,
change type and clientState. Missing or conflicting creator evidence blocks
renewal and leaves any write unverified. Do not adopt a prior identity's
subscription after an identity change.

In the private run history inspect the following Compose actions. Retain
only their projected fields. Compare tenant, full workflow resource ID,
runtime workflow and run IDs, principal generation and exact Graph ID with
the selected deployment. Compare the verified creator with the principal.
Keep read completion and receipt times in UTC. A missing or misbound receipt
leaves the result unknown. Share only an opaque reference outside the authorized
record. The workflow emits no deployment or workflow output for these receipts.

| Action | Interpretation |
| --- | --- |
| `Record_create` | Acknowledgment requires HTTP 201 and a valid Graph ID. A separate exact GET must verify ownership and the requested expiry. There is no previous expiry. |
| `Record_inspect` | Existing subscription GET before any PATCH. Check its observed expiry. Unresolved ownership stops the run before the renewal decision. |
| `Record_not_needed` | More than ten days remain. The inspection supplies the observed expiry and read time. No expiration was submitted. |
| `Record_renew` | At ten days or less, one PATCH requests a new expiry. Check HTTP 200 acknowledgment separately from the subsequent exact GET. Compare previous, requested and observed times for the same ID. |

[Renewal also reauthorizes](https://learn.microsoft.com/en-us/graph/change-notifications-lifecycle-events).
The deployed workflow issues no separate reauthorization request.
`acknowledged` with `unresolved` readback cannot prove success. A failed,
timed-out or lost write stays `unknown` without a trusted acknowledgment.
There are no write retries within a run. Pause further runs and reconcile
through authorized reads before another write. Never infer current freshness
from a historical receipt.

For shutdown, follow [operations](operations.md#cleanup). Bind pre-expiry
complete-list visibility and exact detail to the same tenant, owner, Graph ID,
inventory client and operator as the later absence observations. Preserve
the observed expiry and observation times. Record natural expiry or separately
authorized removal only with corroborating cause evidence. Otherwise record
cause unknown. Absence alone establishes neither cause nor reader visibility.

For an entitled real alert, correlate the specific receiver run and loop
iteration, detail lookup, final post and intended-channel observer confirmation.
Use a private route reference and UTC observation times. Distinguish unknown,
connector accepted and recipient confirmed. Track warning relays separately.

## Diagnose before replay

- **Destination unavailable.** Guided setup requires a tenant-matched Teams
  channel link. Confirm the deployed team and channel still resolve and are
  accessible to the connector identity. A missing binding or a deleted or
  inaccessible selected channel needs destination investigation. A ready
  connection alone leaves destination usability unknown. The workflow uses
  the configured channel directly and exposes no fallback route or structured
  destination failure result.
- **Consent or authorization.** Check the existing Teams connection status,
  the exact failed action, and the connector user's access to the channel.
  Confirm the cause before changing configuration or completing Teams browser
  consent again. A Graph role error on a lifecycle or alert lookup action
  belongs to the separate managed-identity permission path. See
  [identity and authentication](identity-and-authentication.md).
- **Failed, timed out, or unclear.** Inspect the specific post action and any
  recorded attempts. A skipped action can mean its branch or prerequisite did
  not run. A missing action record, timeout, or lost result leaves acceptance
  unknown. Check the intended channel for a correlated message before any
  authorized replay, since a post might have succeeded without usable run
  evidence. The definitions do not set an explicit retry policy or persist a
  delivery checkpoint. The receiver's union only collapses identical normalized
  entries within one batch. Different normalized values or a separate request
  can produce another post. If only a warning failed, check the main alert
  action and channel before considering replay of the whole run.

## Relationship to reference v1

The native Teams actions correspond to the `teams.logicAppsConnector`
transport. Connector success is analogous to v1 `succeeded` at the transport
boundary. A confirmed missing or unusable selected channel is analogous to
`destinationUnavailable`, a failure. An unprocessed notification or an
unreached action has no native delivery result or v1 `skipped` outcome.
Confirmed credential or access failures may correspond to v1
`authentication` or `authorization`. Ambiguous acceptance provides no safe
basis for a v1 outcome or `retryable` flag. Batch deduplication supplies
no prior completion evidence for `alreadyDelivered`. The Graph callback is
ingress and the lifecycle relay is internal HTTP, so the transport mapping
applies only to the final Teams actions.

These are evidence comparisons. The workflows emit neither the v1 normalized
event envelope nor a per-route result with a v1 idempotency key and attempt.
The reviewed polling precedents likewise separate transport acceptance from
recipient visibility. Their webhook transport and persisted checkpoint
semantics are specific to their pollers. See
[azd-reference v1](https://github.com/nathanmcnulty/azd-reference/blob/bc2cf2aad4ff5ebadabe8fd0f0efcf71d94d0e0f/docs/notification-contracts.md),
[Risk-Based CA #40](https://github.com/nathanmcnulty/azd-risk-based-ca/pull/40),
and [PIM #39](https://github.com/nathanmcnulty/azd-pim/pull/39).
