# Health M1 synthetic lifecycle fixture profile

This profile is a local-only adapter for three deterministic logic cases from the pinned Health workflow sources: receiver duplicate-batch, receiver mismatched-state, and lifecycle create when the list is empty. The source files remain the inputs; the exported definitions are separate generated artifacts with separate hashes. The adapter refuses source drift, an unknown case/action type, duplicate JSON properties (case-insensitive), unknown profile fields, and reuse of an output directory.

The generated receiver replaces its Graph and Teams actions with fixed Compose values. The lifecycle workflow uses a manual request trigger and sends its two exercised HTTP operations (`List_subscriptions` and `Create_subscription`) only to a secure `FixtureStubCallback` parameter. A generated response-stub definition returns deterministic fixture envelopes. The exported configuration contains no callback URL or credential. If deployed, the lifecycle fixture requires network access to that supplied response stub; only the export/test tooling itself is local and provider-free. This tests intended local logic only; it does not validate Health, Graph, Teams, managed identity, Azure deployment, or live workflow behavior.

The bound profile has three outer trigger invocations and two nested stub trigger invocations, with retry policies disabled on each transformed HTTP action. Its inclusive trigger total is five against a proposal limit of twenty. Conservative potential action activations total 32 (14 + 9 + 9, including both nested response-stub actions) against a limit of 40. Aggregate input plus nested request/response fixture payload is capped at 10 MiB; logs are capped at 100 MiB. These are planning and offline-ledger bounds, not Azure billing measurements or runtime enforcement. The billing estimate treats each potential Logic Apps action activation as one conservative action unit; actual billing may differ.

The offline activity ledger counts outer and nested invocations, configured retry attempts, action activations, payload bytes, and log bytes. It rejects duplicate event identifiers, out-of-order retries, and any event that crosses a bound rather than hiding activity. The generated artifact manifest records the source/profile/generated-file/configuration hashes independently. Each output file is opened with `CreateNew`, and output ancestry is rechecked for reparse points before writes. This prevents overwriting an existing file and fails closed on observed path collisions. It does not provide an OS-level reservation against a same-user process racing directory creation; partial output is preserved on any collision or failure.

Lifecycle evidence keeps the operation result separate from resource absence. A successful delete plus zero process exit and observed absence is the only pass. An unknown/lost delete result, nonzero teardown, or no-op cleanup remains incomplete even if absence is observed. Absence is a recovery observation; it cannot establish which actor created a resource or prove restoration of shared resources. The profile grants no cleanup authority and creates no Azure resources.

The generic lifecycle evaluator and its seven stages are a separate component. These case records belong under `intended-function`; they must not be relabeled as target, deployment, payload-readback, or teardown evidence. The adapter profile is separately pinned to source commit `4d3273335aed8f59dc4df2151f28e8694dced7d9` and the LF-normalized SHA-256 hashes of the two original workflow files. M1 does not promote legacy harness exit codes into lifecycle qualification. Live trigger/action/log enforcement remains an M2 requirement.

## Health #17 successor profile 2.0.0

The original local v1 profile, its workflow inputs and the vendored qualification profile remain the exact historical pins for M1, M20 and M21. Deployment now loads `infra/lifecycle-workflow-definition.v3.json`. The explicitly selected local successor still pins the historical `infra/lifecycle-workflow-definition.v2.json` and the unchanged receiver to the source commit and SHA-256 values in `validation/profiles/health-logic-fixture.v2.json`. The adapter checks the current file hashes, the pinned Git blobs and ancestry. It refuses version, source or budget drift. Default exports and the admission plans still select their historical versions.

Choose the successor for a local, provider-free export:

```powershell
./scripts/Export-LifecycleFixture.ps1 -ProfilePath ./validation/profiles/health-logic-fixture.v2.json
```

The two receiver cases retain 14 and 9 conservative action activations. The create case exercises exactly three stub requests in order: list, create and exact-ID readback. Its successful branch has seven top-level actions, six create-branch actions and three one-action stub replies, for 16 activations. The late readback mismatch can add one termination action, giving a conservative maximum of 17. The successor total is therefore 40 potential action activations and six inclusive triggers (three outer, three nested, zero configured retries). The existing limits remain 40 actions and 20 triggers. The tests recompute this budget from the exported actions and stub definition.

The create fixture uses a fixed requested expiration and an exact synthetic readback. It verifies the expected callback, resource, change type, clientState and expiration in the generated branch and contains no URL value or credentials. Maintained renewal behavior is covered separately by workflow tests. The successor export grants no execution authority and does not change the vendored qualification evaluator or any native admission profile.

## Deployed v3 offline checks

Run `python3 -B tests/test_lifecycle_receipts.py` with Python 3.11+ and Bicep
0.46.1 on PATH. This compares the generated ARM definition with the source
and exercises ownership and receipt expressions on synthetic data. It does
not run a Logic Apps scheduler or qualify a live deployment.
