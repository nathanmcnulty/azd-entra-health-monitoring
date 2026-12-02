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
| `Create_subscription` or `Renew_subscription` succeeds | Graph accepted the respective operation. The daily workflow stops on a continuation or multiple callback matches. With one match it verifies the exact Graph detail before using its expiration. Within ten days of expiration, PATCH can follow either a successful or failed `Reauthorize_subscription` action. A successful lifecycle run can also mean renewal was unnecessary. Use a separate authorized read of the exact owned Graph subscription when current expiration is required. |
| `Acknowledge_notification` returns HTTP 202 | The receiver acknowledged the request before inspecting clientState or attempting downstream delivery. For an alert, follow the matching loop iteration through the clientState, case-normalized `created` change type, and nonempty ID gate, then check `Get_alert_details` for the managed-identity Graph lookup. The HTTP trigger validates declared field types. The signed callback and shared clientState are the ingress checks. The managed identity authenticates the outbound Graph read. |
| `Post_message_in_a_chat_or_channel` succeeds | The user-authorized Teams connector reported success for the configured channel. A near-expiration alert can trigger a separate `Post_near_expiration_warning` after that success. A run-level status alone cannot identify the outcome of either post. |
| `Relay_lifecycle_warning` succeeds | The receiver accepted the warning request. The relay runs after a failed PATCH within the seven-day warning window. Check the receiver's shared-clientState gate and `Post_internal_message_to_teams` for connector evidence. The lifecycle workflow explicitly fails after the warning check even when the relay succeeds. |
| An authorized observer finds the matching message in the intended channel | Recipient-visible evidence for that message. Correlate the alert ID shown in the message or the specific lifecycle warning and its time with the relevant action. Record only a safe confirmation and opaque evidence reference. |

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
