# Deployment validation and result contracts

`scripts/Test-Deployment.ps1` is a read-only operator check. It uses the pinned
`deployment-validation@2.0.0` component and writes a schema-valid report to the
ignored `reports/deployment-validation.json` path.

```powershell
./scripts/Test-Deployment.ps1 -Plan
./scripts/Test-Deployment.ps1
```

Plan mode performs no environment read, authentication, HTTP request, Azure
request, Graph request, connector operation, workflow run, or delivery. Verify
mode uses the selected cached Azure CLI context and ARM GET requests. It never
creates or changes a subscription, connector, workflow, role assignment, or
message.

Every environment selector is validated as one bounded resource-name segment
before account or token access. The adapter builds only the exact configured
Teams connection, alert/lifecycle latest-run, and lifecycle
`Compose_expiration` endpoints, with fixed API versions and query keys. It
escapes each segment and rejects a normalized URI that differs from that exact
allowlist before acquiring a token or sending a request.

Each ARM GET has a 10-second connection timeout and 30-second operation
timeout. These deadlines cover `Invoke-RestMethod`; the preceding Azure CLI
cached-account and token subprocesses do not have an adapter-enforced deadline.

The report keeps four evidence classes independent:

| Check | Evidence | What it does not prove |
| --- | --- | --- |
| Connection readiness | Current ARM status of the existing Teams API connection | Graph subscription health, workflow execution, or Teams receipt |
| Subscription freshness | Explicit `unknown` actual state, plus a historical expiration snapshot from the safe `Compose_expiration` action when available | Graph's current expiration or the outcome of a later renewal |
| Workflow run | Latest ARM run status for the alert and lifecycle workflows | Connector delivery or recipient receipt |
| Recipient receipt | External confirmation only | A ready connection or successful run never substitutes for confirmation |

Subscription freshness remains `unknown`. When available inline, the
`Compose_expiration` snapshot from the existing subscription's exact GET is
reported as `preRenewalExpirationUtc`, `preRenewalExpirationState` and
`snapshotRemainingHours` with semantics `preRenewalDetailSnapshot`. The time
classification compares that historical expiry with the validator clock.
A creation run has no such action. Skipped, inaccessible, link-only and
malformed results leave the snapshot unavailable. No output links are followed.

`Compose_requested_expiration` computes a candidate before the branch.
Only a write submits it. Check the separate private stage receipts for the
observed expiry after creation, renewal or a decision to skip renewal. The
validator reads neither raw Graph action outputs nor private receipts.
A current authoritative Graph read is still required. Failed
workflows are failures. Unknown freshness and unconfirmed receipt are warnings.
See [notification evidence](notification-evidence.md) for action-level checks.

Provider output is reduced to finite connection and workflow statuses. A run
identifier must be a raw scalar string before it is validated for the
expiration-action URI, and it is omitted from the report. Malformed identifiers
cannot start the downstream action read. Run timestamps accept the PowerShell
REST `DateTime` shape, `DateTimeOffset`, or a bounded ISO 8601 string with an
explicit offset, and are emitted in canonical UTC form. Unspecified `DateTime`
values and malformed, oversized, control-containing, or unexpected status,
identifier, and timestamp values become bounded `unknown` evidence and cannot
produce a passing workflow result.

## Shared contract decision

The stable deployment-validation component is compatible because it represents
read-only checks, planned checks, warnings, failures, redaction, and bounded
report output without changing the solution's runtime.

`notification-contracts@1.0.0` defines a per-route outcome with an event
ID, idempotency key, route, and attempt. The validator reports connection,
subscription, workflow, and receipt checks. The
[native evidence mapping](notification-evidence.md) describes where the Teams
connector fits and which evidence the workflows provide.

The Graph `/beta` receiver, subscription reconciliation, Teams connector
authorization, and connector lifecycle remain solution-owned. Validation adds
no permission and no runtime dependency on `azd-reference`.
