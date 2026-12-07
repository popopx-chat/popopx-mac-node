# Agent capabilities, grants and the evaluator (P2-01)

> Source of truth: `Sources/PopopxMacNode/Agent/AgentCapability.swift`.
> Tests: `Tests/PopopxMacNodeTests/AgentCapabilityEvaluationTests.swift` (14 tests).

## What this is

A registered agent (an external Agent Host, a bridge plugin, the console) may only
reach the node through a **capability grant**: a versioned, revocable document that
names the engines, tools, operations, file scope, network scope and budget it may
use. Registration on its own conveys **nothing** — `registerAgent` creates an
identity, not a permission.

## Data model

| Type | Fields (abridged) |
| --- | --- |
| `AgentRecord` | `id`, `name`, `version`, `source`, `status` (`active`/`suspended`/`revoked`), `capabilityVersion` |
| `AgentResourceBudget` | `maxRunsPerHour`, `maxRuntimeSeconds`, `maxPayloadBytes` |
| `FileScope` | `readRoots`, `writeRoots`, `maxWriteBytes` |
| `NetworkScope` | `allowedHosts`, `allowLoopback`, `allowsExternalSideEffects` |
| `AgentCapability` | `version`, `engines`, `tools`, `operations`, `requiresOwnerApprovalFor`, `fileScope`, `networkScope`, `budget`, `expiresAt` |
| `CapabilityGrant` | `id`, `agentID`, `deviceFingerprint`, `leaseID`, `capability`, `issuedAt`, `revokedAt` |

Grants are bound to **one device fingerprint and one lease** at issue time. Issuing a
new grant bumps `capabilityVersion` by one; the approval gate binds the version a
request was approved under, so a capability change invalidates an in-flight approval
(see `docs/APPROVAL_SYSTEM.md`).

## The evaluator (`CapabilityEvaluator.evaluate`)

Default-deny, ordered, and each refusal carries a typed `CapabilityDenial`
(19 cases). A request is allowed only if **every** gate passes:

1. agent identity is registered;
2. agent status is `active` (suspended and revoked are distinct denials);
3. a grant exists, belongs to this agent, and is not revoked;
4. the capability has not expired;
5. the device fingerprint is non-empty and equal to the grant's;
6. the request lease is the grant's lease, and the lease is active at this moment;
7. if the request redeems an approval, the capability version it was approved under
   still matches the current version (staleness is a denial, not a warning);
8. the operation (`engine.invoke`, …) is declared;
9. the engine is in the grant's allowlist;
10. the tool id is in the grant's allowlist;
11. the payload is within `maxPayloadBytes`;
12. the hourly run budget is not exhausted;
13. any file path is inside the declared read/write scope;
14. any network host is inside the declared scope, and `network.post` additionally
    requires `allowsExternalSideEffects`.

The answer is `allowed(approvalRequired:)` when all gates pass. `approvalRequired`
is set by the caller (`requiresApproval`), the operation, or the tool — any one of
them escalates to the owner even when the capability is green.

## Audit

`AgentCapabilityRegistry.recordAudit` appends typed `CapabilityAuditEvent` rows
(`register`, `grant`, `revoke`, `invoke.*`, …). The pipeline writes `invoke.lease`,
`invoke.capability` and `invoke.execute` rows on every invocation; a refusal is
audited with `outcome=refused|denied` and the denial reason. Rows live in the same
ledger as the registry, so an audit row and the state it describes cannot diverge
across a crash.

## Persistence and failure behaviour

`AgentCapabilityRegistry` shares the hardened ledger (`AgentJSONLedger`): 0700
directory, `O_NOFOLLOW`, `O_EXLOCK`, 0600 temp + fsync + `renameat` + directory
fsync, corrupt files quarantined as `.corrupt-<ts>` (bytes preserved), a newer
schema makes the ledger read-only, and every mutation **persists first and commits
in memory only after the write succeeds**. A failed write returns the typed error;
it never leaves the visible state ahead of the disk.

## What this is not

- Registration is not execution right. A registered agent without a grant is
  denied at gate 3.
- The evaluator never talks to the lease store itself; the caller passes
  `leaseActive`, measured by `AgentLeaseManager.authorize` at the same moment.
- Budgets are enforced per-request from the caller-supplied `runsInLastHour`;
  the pipeline supplies the live count. There is no separate background meter.

## Test coverage

`AgentCapabilityEvaluationTests` (14/14): unknown agent; suspended vs revoked;
missing/mismatched/revoked grant; expiry boundary; device mismatch; lease binding
mismatch and inactive lease; stale capability version; operation/engine/tool
allowlist denials; payload and hourly budget; file scope read/write; network scope
and external side effects; approval escalation; grant version bump; audit trail and
ledger reload.
