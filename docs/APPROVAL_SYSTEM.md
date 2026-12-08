# Unified approval system (P2-03)

> Source of truth: `Sources/PopopxMacNode/Agent/AgentApproval.swift`.
> Tests: `Tests/PopopxMacNodeTests/AgentApprovalGateTests.swift` (10 tests) plus the
> approval cases in `AgentPipelineTests` (deny, expiry, replay, parameter
> substitution, capability change, revoked agent, revoked lease).

## Three policies

`AgentApprovalPolicyResolver.resolve` answers one of:

| Policy | When | Effect |
| --- | --- | --- |
| `explicitDeny` | agent or lease inactive, or tool deny-listed | refused before an approval is even proposed |
| `userApproval` | **any unsafe external side effect**, `sensitive`/`destructive` risk, or an unclassified risk | parked until the owner decides |
| `autoAllow` | `readOnly` / `lowRisk` and no unsafe side effect | runs immediately, still fully audited |

Default auto-allow levels are `[.readOnly, .lowRisk]`. The resolver can never
auto-allow an unsafe side effect: `ExternalSideEffectKind.isUnsafeToRepeat` forces
`userApproval` first, which is why the pipeline tests drive the owner flow for the
email tool.

## Request → receipt flow

1. `propose(AgentApprovalRequest)` stores a pending request. The id is derived from
   the caller's request id (`approval-<requestID>`, truncated to 80 chars), so the
   same logical call maps to the same approval.
2. The owner decides through `decide(requestID:verb:by:)` (`approve` mints a
   receipt, `deny` records the decision and returns nil). The console reaches this
   through `POST /api/agent/approval`.
3. The requester invokes again with the same request id; the pipeline calls
   `redeem(requestID:context:)` with a **freshly rebuilt context**.

## Binding (what the receipt locks down)

`bindingDigest = approval.v1 | requestID | agentID | deviceFingerprint | leaseID |
toolID | engine | parameterDigest | capabilityVersion | expiryEpoch`, and the receipt
signature is an HMAC-SHA256 over `receiptID | bindingDigest | expiry` (32-char
base64url). Redemption recomputes the live context and refuses on any mismatch:

- `bindingMismatch` — device, lease, tool, engine or parameters changed;
- `parameterSubstitution` — the arguments are not the approved ones;
- `capabilityChanged(bound:current:)` — the grant version moved after approval;
- `revokedAgent` / `leaseInactive` — the principal died in between;
- `alreadyUsed` — receipts are one-shot; a second redemption is a replay;
- `expired` — receipts live at most `min(request.expiresAt, now + 300 s)`.

A failed redemption **does not burn** the approval: a denial, an expired receipt or
a mismatch leaves the owner's decision in place (a re-invocation with the same
request id answers from it), while a successful redemption marks it used.

## Replay / expiry / substitution / brute force

- Replay: one-shot redemption, verified in `testRedeemedApprovalCannotBeReplayed`.
- Expiry: request expiry caps receipt lifetime; `expired` is a typed refusal.
- Parameter substitution: the digest is recomputed at redeem; changed arguments are
  refused, not silently re-approved.
- Queue pressure: the gate bounds pending requests (`queueFull` → refused).
- Durable ledger with boot invalidation (ROUND_P4_1/R3): the gate mirrors every
  request, receipt and audit event into `ledger/agent-approvals.sqlite3`
  (0600 file / 0700 directory, symlink refused, future `user_version` is
  read-only). On boot, one transaction marks every leftover `pending` request
  `invalidated` and every unconsumed receipt `invalidated` (audited as
  `bootInvalidate`); a process therefore **never** resumes an old approval or
  redeems an old receipt. A re-proposal with the same request id across a
  restart is refused as `duplicateRequest`; a fresh proposal mints a fresh
  record and receipt. When the ledger is unsafe (symlink, foreign owner) or the
  schema is newer than this build, propose/decide fail closed with
  `ledgerReadOnly`. Persistence is used to *invalidate*, never to restore —
  `AgentApprovalPersistenceTests` locks the non-reuse direction across two gate
  instances over the same store.

## Live re-check at execution

Approval alone never authorizes execution. The pipeline re-runs `authorize` (lease),
`evaluate` (capability, with the approved version), `prepare` (tool) and the
approval redemption **at the dispatch seam** (`AgentExecutionPipeline.invoke`), then
checks the scheduler job at `requiresApproval: true`. Revocation and expiry win even
if they land between proposal and redemption.

## Audit

Every proposal, decision and refusal appends an `AgentApprovalAuditEvent`
(`propose`, `decide`, `redeem`, `refuse`). The pipeline additionally writes
`invoke.approval` rows into the capability audit trail, so the owner's click and
the execution can be correlated by request id.
