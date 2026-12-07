# P2-06 · Plugin security assessment (status: BLOCKED for execution)

> Source of truth: `Sources/PopopxMacNode/Agent/PluginRegistry.swift`.
> Tests: `Tests/PopopxMacNodeTests/PluginSecurityTests.swift` (5 tests).
> **Verdict: plugin *execution* is BLOCKED.** Registration, verification and
> revocation are delivered and tested; running third-party code is refused by
> construction. This document records the assessment, the delivered safe subset,
> and what would be required to unblock.

## The question P2-06 asked

Can this node host third-party plugin code? An honest answer distinguishes two
layers:

1. **Metadata layer** — describing, verifying and revoking a plugin. No arbitrary
   code runs; the node only stores and validates records.
2. **Execution layer** — actually running the plugin's code.

P2-06 delivered layer 1 completely. Layer 2 is **BLOCKED**: this build has no
isolation mechanism strong enough to run untrusted code, and the brief's own
security constraints forbid pretending that registration or verification is
execution safety (sandbox monitoring ≠ mandatory isolation).

## Why execution is blocked (the isolation gap)

The node is a single Swift process holding the capability ledger, the approval
gate, idempotency receipts and the engine wiring. Any in-process execution of
third-party code would give that code the process's full authority:

- **No memory isolation** — a plugin could read every secret the node holds in
  memory; a crash takes the whole node down; an infinite loop starves the
  cooperative thread pool.
- **No syscall confinement** — Swift has no in-language capability that would
  stop a plugin from opening sockets or files the node itself can open. The
  node's file permissions would become the plugin's permissions.
- **No verifiable identity boundary** — without a separate signed binary, the
  node cannot even answer “whose code is this?” at the kernel level.
- **`sandbox_init` / seatbelt** are private/deprecated API surface, and applying a
  sandbox profile to *part of a process* is not a supported boundary; macOS
  sandboxing is a per-process property.

Anything short of a separate process with its own sandbox profile and a narrow
IPC contract would be “permission lowering dressed as a feature” — exactly what
the security constraints prohibit.

## What is delivered instead (safe, real, tested)

`PluginRegistry` (hardened `AgentJSONLedger`, same persist-first discipline as
every other P2 store):

- **`register`** — stores identity, version (semver), declared engines/tools/
  operations, trust level and an *artifact reference* (a locator/digest string,
  never a load instruction). Built-in plugins cannot be registered through the
  API; ids are shape-checked; duplicates and revoked ids are refused; the
  catalog is bounded (128) and the audit trail bounded (256, oldest trimmed).
- **`verify(id:verifiedBy:)`** — an operator may mark metadata `verified`. The
  audit row says explicitly `note=execution remains blocked`.
- **`revoke(id:)`** — sticky; a revoked plugin cannot re-register and its
  execution verdict names the revocation.
- **`executionVerdict(pluginID:)`** — **always** `.refused(reason:)`, for
  built-in, verified and untrusted plugins alike. `isAllowed` is hard-coded
  `false` — the refusal is a typed, test-covered answer rather than a silent
  absence, so callers cannot accidentally treat “verified” as “runnable”.

The five tests pin the guarantees: metadata registration + audit; built-in and
malformed refusal; verification requires a named operator and does **not** enable
execution; execution refused for every trust level; revocation sticky.

## What would be required to unblock (for a future phase)

1. A **separate process** (XPC service or helper executable) per plugin or trust
   domain, with its own `com.apple.security.app-sandbox` profile and entitlements;
2. **narrow IPC** — a versioned message contract (the `IntegrationContract`
   machinery in P2-05 is the natural basis), no shared memory by default;
3. **resource limits** — CPU/memory/wall-clock budgets enforced by the host
   before spawn and by the OS after;
4. **code identity** — signed plugin bundles with a pinning story (same
   discipline as the SMP identity work);
5. **an execution audit trail** whose rows can name the refused/allowed decision
   the same way `PluginAuditEvent` does today;
6. approval-policy integration so a plugin execution is a separately approvable
   action, not a side door around the tool registry.

Until then `executionVerdict` is the boundary: verified metadata is descriptive
only, and the node's execution gates (capability grant → tool prepare → approval
→ lease) remain the only path to an engine.

## Residual risk

- The registry trusts the operator to interpret `artifactReference`; it is
  deliberately *not* a digest verifier. A future verifier should hash the artifact
  and pin the digest — noted in the risk register.
- No plugin UI exists in the console; the registry is API-only for now.
