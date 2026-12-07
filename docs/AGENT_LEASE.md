# AGENT_LEASE — scoped bearer leases for the Agent Host

> Status: implemented 2026-12-07 (P0-01/P0-02). Source of truth:
> `Sources/PopopxMacNode/HubBridges/AgentLeaseManager.swift` and
> `Sources/PopopxMacNode/HubBridges/AgentLeaseLedger.swift`. Tests:
> `Tests/PopopxMacNodeTests/AgentLeaseTests.swift`,
> `Tests/PopopxMacNodeTests/AgentLeasePersistenceTests.swift`.

## What a lease is

A lease is a bearer capability that an external Agent Host presents on
`/api/engine/invoke`. It grants one engine (from the ten business engines), for
a bounded TTL, and nothing else. The plaintext token exists exactly once — in
the `issue` answer — and is never written to disk, never logged, and never
echoed by `snapshot()` or the audit trail. The ledger stores only
`SHA-256(token)` plus a short fingerprint for display.

`source` and `agentName` are audit metadata stamped by the issuing surface
(`console`, `phone`). They are never authorization inputs: the token hash is
the only credential.

## Lifecycle

| Verb | Semantics | On persistence failure |
| --- | --- | --- |
| `issue` | Persist-first: the record is on disk before the token is handed out | Throws `persistenceFailed`; no token, no in-memory lease |
| `authorize` | Checks revoked → expired → frozen → engine allow-list, then bumps `useCount` (best effort) | Authorization still succeeds; `persistenceHealthy=false` is surfaced |
| `revoke` / `revokeAll` | Fail-closed: applied in memory first, then persisted | Throws; the lease stays revoked in this process |
| `freeze` | Same rule as `revoke` | Throws; frozen in-process |
| `resume` / `renew` | Persist-first (widening authority that cannot be written must not exist) | Throws; state unchanged |

Every mutation bumps the record `version`. `revoke` additionally signals
`AgentLeaseInvocationTracker`, so calls that already passed admission are
cancelled instead of finishing under a dead lease.

## Persistence guarantees

`FileAgentLeaseLedger.save` is a transactional write:

1. Directory created/opened `0700` (`O_DIRECTORY|O_NOFOLLOW`), owner must be
   the current uid, `fchmod 0700` enforced.
2. `O_EXLOCK` on `.agent-leases.lock` serialises writers across processes.
3. The current disk state is re-read **under the lock** and merged with the
   candidate (`AgentLeaseLedgerState.merge`): higher `version` wins, a
   revocation is monotonic (once set it is never cleared), `useCount`/`lastUsedAt`
   keep the maximum, audit tails union by event id and cap at 100.
4. The merged envelope is written to a `0600` temp file (`O_CREAT|O_EXCL|O_NOFOLLOW`),
   `fsync`ed, `renameat`ed over the ledger, then the directory is `fsync`ed.
   Stale temps from crashed writers are removed on the next successful save.

A second writer that never saw a revocation therefore cannot resurrect it: the
merge runs against the disk state at write time.

Reader-side reflections (2026-12-07):

- the ledger path is `lstat`ed: a symlink or non-regular file is refused
  (`unsafePath`), and the type is re-checked with `fstat` on the descriptor;
- unreadable JSON is quarantined to `agent-leases.json.corrupt-<epoch>`
  (preserved byte-identical, never deleted) and the store continues on a fresh
  ledger with `ledgerWarning` set;
- an envelope with a newer `schema_version` puts the store into read-only mode:
  every mutation throws and the file bytes are never touched;
- file mode is `0600`, directory `0700`; both are asserted by tests.

## Restart behaviour

- Issued leases survive a restart (the digest is what authorises).
- Revocations, freezes and renewals survive a restart.
- A revoke whose write failed survives within the process only, and the next
  successful mutation flushes it to disk (covered by
  `testRevokeThatCannotBePersistedThrowsButStaysRevokedInProcessAndFlushesLater`).

## Audit trail

Lifecycle events (`issue`, `revoke`, `revokeAll`, `freeze`, `resume`, `renew`,
plus refusals) are appended to a bounded (100) audit tail that is persisted in
the same atomic write. Event detail never contains the plaintext token; refused
`authorize` attempts are memory-only on purpose, so spraying bad tokens cannot
force disk traffic.

## Threat model — what this does and does not claim

- Assumed attacker: a local process under another uid, a stale process, a
  corrupted disk, a partially written file. Against these the ledger is
  owner-checked, symlink-proof, atomically replaced and merge-protected.
- **Not** defended: an attacker that already runs as the same uid can read the
  process memory and the ledger's hashes. The ledger is not MACed/HMACed: an
  HMAC key stored beside the file adds nothing against that attacker, and
  without such an attacker the file's `0600` mode is the boundary. This is a
  local-trust design, not a tamper-proof log.
- The usage counter and last-used timestamp are telemetry: their write is best
  effort, and a failure flips `persistenceHealthy`/`ledgerWarning` in
  `snapshot()` instead of refusing a valid authorization.
