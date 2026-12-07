# DATA_MIGRATION — lease ledger schema versions

> Status: implemented 2026-12-07 (P0-01). Source:
> `Sources/PopopxMacNode/HubBridges/AgentLeaseLedger.swift`.
> Default path: `~/Library/Application Support/PopopxMacNode/ledger/agent-leases.json`
> (`AppPaths.agentLeaseLedgerFile`).

## Schema history

| Version | Shape | Written by |
| --- | --- | --- |
| 1 (legacy) | bare JSON array of lease records | releases before 2026-12-07 |
| 2 (current) | `{"schema_version": 2, "records": [...], "audit": [...]}` | this release |

Records gained `frozenAt`, `renewedAt`, `version` and `source` in v2. Decoding
uses `decodeIfPresent` with defaults (`version` = 1, `source` = `legacy`), so a
v1 record decodes without migration. The store always **writes** v2.

## Read path (both versions accepted)

1. Probe for `schema_version`. If found and greater than 2 → **refuse**: the
   store becomes read-only, every mutation throws `incompatibleSchema`, and the
   file is never overwritten.
2. If the probe matches, decode the v2 envelope.
3. Otherwise try the legacy bare array → treat as schema 1.
4. Anything else is corruption.

## Upgrade procedure (automatic)

There is no separate migration command. The first successful mutation after the
upgrade re-encodes the merged state as a v2 envelope in one atomic write
(temp + fsync + rename + directory fsync). Until then the file stays v1 and
keeps working.

## Downgrade warning

A pre-v2 binary cannot decode the v2 envelope: the old loader treats it as
unreadable and would start from an empty ledger (and could quarantine it in the
newer code). **Before downgrading, copy `agent-leases.json` aside.** Upgrading
again restores the leases as long as the copy is put back.

## Corruption quarantine

Unreadable bytes are never deleted. The loader moves the file to
`agent-leases.json.corrupt-<epoch>` (suffixing `-1`, `-2`, … on collision) and
continues on a fresh ledger with `ledgerWarning` in `snapshot()` and
`persistenceHealthy` still true — quarantine is recoverable, not read-only.

Manual recovery:

1. Inspect every `*.corrupt-*` file with a JSON parser.
2. If it is a valid v1 array or v2 envelope that only failed earlier, move it
   back to `agent-leases.json` (with the app stopped) and restart.
3. If unsalvageable, keep the quarantine file for forensics; leases it held are
   gone and must be re-issued by the operator.

If the move itself fails (e.g. the directory is unwritable), the store flips to
read-only instead of overwriting the damaged file, and the error appears in
`ledgerWarning`.

## Permissions

- directory `ledger/`: `0700`, owner-checked (`st_uid` must be the process uid)
- ledger file: `0600`
- lock file: `.agent-leases.lock`, `0600`
- temp files: `.agent-leases.json.tmp-*` (cleaned up on the next successful save)

Tests pin all of the above; see `AgentLeasePersistenceTests`.

## Device pairing (schema v2)

> Implemented 2026-12-07 (P1-05). Source:
> `Sources/PopopxMacNode/Pairing/PairingDeviceLedger.swift`.
> Default path: `~/Library/Application Support/PopopxMacNode/pairing/devices.json`.

| Version | Shape | Written by |
| --- | --- | --- |
| 1 (legacy) | `SBDeviceDocument` (`revision`, `updated_at`, `devices`) | releases before 2026-12-07 |
| 2 (current) | `{"schema_version": 2, "revision": …, "updated_at": …, "devices": [...]}` | this release |

Read path mirrors the lease ledger: probe `schema_version`; a version above 2
makes the store read-only and refuse writes; otherwise the v2 envelope, then the
legacy document as v1; anything else is quarantined as
`devices.json.corrupt-<epoch>` with the original bytes kept.

Writes merge under `.paired-devices.lock` (`O_EXLOCK`): revocation is monotonic,
rows only the disk knows survive a stale writer, and `last_seen` keeps the newer
value. Files are `0600` under a `0700` directory, no symlinks. Tests:
`PairingDeviceLedgerTests`.

## Engine configuration (settings.json, schema v1)

> Implemented 2026-12-07 (P1-05). Source: `SettingsStore` in
> `Sources/PopopxMacNode/Models/MacNodeModels.swift`.
> Default path: `~/Library/Application Support/PopopxMacNode/config/settings.json`.

| Version | Shape | Written by |
| --- | --- | --- |
| 1 | flat `NodeSettings` object plus `"schema_version": 1` | this release |

- A document without the key (every release before 2026-12-07) is the legacy v1
  format and is read unchanged; a read never rewrites the file.
- A `schema_version` above 1 makes the store **read-only**: `readOnly` is true,
  `loadWarning` names the version, and every persist returns `false` without
  touching the file.
- An unreadable file is read-only and left untouched.
- A corrupt file is quarantined as `settings.json.corrupt-<epoch>` with its
  bytes preserved; the node boots on defaults and the next save writes v1.
- Failure visibility: `loadWarning`, `lastPersistenceError`, and the `persist`
  return value (previously ignored).
- Downgrade-safe: older builds ignore the unknown `schema_version` key and still
  read the flat document.
- Tests: `SettingsStoreMigrationTests`.

## Task history (ledger/compute.json, schema v2)

> Implemented 2026-12-07 (P1-05). Source: `FileComputeReceiptLedger` in
> `Sources/PopopxMacNode/Compute/ComputeReceiptLedger.swift`, used by
> `ComputeManager`.
> Default path: `<data root>/ledger/compute.json`.

| Version | Shape | Written by |
| --- | --- | --- |
| 1 (legacy) | bare `[ComputeErasureReceipt]` array | releases before 2026-12-07 |
| 2 (current) | `{"schema_version": 2, "updated_at": …, "receipts": [...]}` | this release |

Read path mirrors the other ledgers: probe `schema_version`; a version above 2
makes the store read-only (`ledgerStatus().readOnly`) and `save` throws
`incompatibleSchema` without touching the file; otherwise the v2 envelope, then
the legacy bare array as v1. Reads never rewrite a legacy file. Anything else is
quarantined as `compute.json.corrupt-<epoch>[-n]` with the original bytes kept.

Writes merge under `.compute.json.lock` (`O_EXLOCK`): receipts are append-only
signed evidence, so the merge unions the on-disk and in-memory views by
`taskID|issuedAt|receipt` and keeps the newest `limit` (64) — a stale writer
never drops another process's receipt. Temp file `O_EXCL` + write loop + fsync +
`renameat` + directory fsync. Files are `0600` under a `0700` directory, no
symlinks. Write failures surface through `ComputeManager.ledgerStatus()`
(`warning`, `failures`, `readOnly`) instead of being silently swallowed.

Downgrade note: a pre-2026-12-07 build cannot decode the v2 envelope (it expects
a bare receipt array), so it loads zero receipts and the next receipt write
replaces the file with a bare array — downgrading after a v2 ledger drops the
earlier receipts. The versioned machinery protects against *newer* writers only;
do not downgrade a node whose ledger already carries v2 receipts if that history
matters.

Tests: `ComputeReceiptLedgerTests`, plus the envelope assertions in
`ComputeWorkspaceTests.testFileJobCompletesAndZeroRetentionErasesTheWorkspace`.

## Scheduler execution history (ledger/scheduler.json, schema v1)

> Implemented 2026-12-07 (P1-05 Scheduler State). Source:
> `FileSchedulerRecordLedger` in
> `Sources/PopopxMacNode/Scheduler/SchedulerRecordLedger.swift`, used by
> `EngineScheduler(historyURL:)`. The path is caller-supplied; the App does
> not wire it yet (production adoption is the P1-03 remainder), so today the
> scheduler runs in-memory unless a caller passes a URL. The intended location
> is `<data root>/ledger/scheduler.json`.

| Version | Shape | Written by |
| --- | --- | --- |
| 1 (current) | `{"schema_version": 1, "updated_at": …, "records": [...]}` | this release (first on-disk format) |

There is no legacy format: before this release `EngineScheduler` kept its
records in memory only, so v1 is born versioned and there is no migration to
re-run (the migration-log requirement is N/A for this file; the version machinery
exists for the next shape change). Only terminal records are persisted — an unfinished job is
evidence for the in-flight journal (`ledger/inflight.json`, P1-08), not for
this file — and a row that arrives non-terminal (torn or foreign write) is not
adopted on load.

Read path: probe `schema_version`; above 1 → read-only
(`historyStatus().readOnly`), the file is never overwritten; corrupt bytes are
quarantined as `scheduler.json.corrupt-<epoch>[-n]` with the original bytes
kept and the scheduler continues empty. Adopted terminal rows keep their
idempotency evidence: a `succeeded` key still answers `.deduplicated` in the
next process, so a restart is not a replay hole; `.failed` keys stay
resubmittable.

Writes: temp file `O_EXCL` + write loop + fsync + `renameat` + directory fsync,
`O_NOFOLLOW`, `0600` under a `0700` directory, serialised under
`.scheduler.json.lock` (`O_EXLOCK`). The persisted ring obeys `maximumRecords`
independently of the in-memory ring, which only prunes on submission. Write
failures are counted in `historyStatus().writeFailures` with a warning instead
of being swallowed; a missing history is reported, never faked.

Tests: `SchedulerRecordLedgerTests`.

## Security audit stores

> Implemented 2026-12-07 (P1-05). Three audit stores carry an explicit schema
> version; none of them deletes what it cannot understand.

### Assistant audit + scheduler state (SQLite, `user_version` = 1)

> Source: `AssistantAuditStore` in
> `Sources/PopopxMacNode/Assistant/AssistantAuditStore.swift`.
> Default path: `~/Library/Application Support/PopopxMacNode/ledger/assistant.sqlite3`.

The database holds the assistant audit table and the scheduler state table
(`assistant_state`: last briefing/patrol timestamps). Its version lives in
SQLite's `user_version` header:

| Version | Meaning |
| --- | --- |
| 0 | every database written before 2026-12-07 (header unset) |
| 1 (current) | tables created, version stamped |

- **Read path:** the store opens and reads `PRAGMA user_version`. v0 migrates;
  v1 opens as-is; anything above v1 is read-only (`isReadOnlyForSchema`), keeps
  serving reads, and refuses every write with the reason in `persistenceError`.
- **Migration (v0→v1):** one `BEGIN IMMEDIATE` transaction that runs the
  `CREATE TABLE/INDEX IF NOT EXISTS` set and stamps `user_version = 1`, so it is
  repeatable and leaves existing rows untouched. Success is logged in
  `schemaMigrationLog` (`assistant audit schema migrated v0 → v1`).
- **Failure recovery:** any statement failure rolls the whole transaction back —
  the header stays 0 **and** the DDL is undone, which the tests observe as "the
  table the failing transaction created is gone". The store then runs read-only
  for that session and the next launch retries the same migration automatically.
- **Incompatible data:** unknown files (unreadable header, garbage bytes) leave
  `healthy == false` with the bytes untouched — nothing is deleted or
  overwritten. A database from a newer build is never downgraded in place.
- Tests: `AssistantAuditSchemaTests`.

### JSONL audit streams (`schema_version` per row = 1)

> Sources: `RequestAuditLog` (`Core/RequestAuditLog.swift`, rows in
> `logs/gateway-requests.jsonl`) and `GodsEyeViewManager`
> (`GodsEyeView/GodsEyeViewManager.swift`, rows in `logs/godseyeview-audit.jsonl`).

These are append-only streams, so the version is a per-row field instead of a
file envelope:

| Version | Shape |
| --- | --- |
| 1 (current) | row JSON plus `"schema_version": 1` |
| legacy | the same row without the key — read as v1 |

A missing key is legacy v1, not damage: rows written before 2026-12-07 keep
decoding and are not counted as skipped. A future row that adds unknown fields
still decodes (unknown keys are ignored); a row with an incompatible shape is
skipped and counted exactly as before. Tests: the schema-version cases in
`RequestAuditLogTests` and `GodsEyeViewTests`.

### Token stores (mapping, not a new file)

P1-05 names Token as a store to version. The persisted token state already
lives in versioned ledgers, and the remaining tokens are deliberately volatile:

| Token | Where it lives | Versioning |
| --- | --- | --- |
| Agent lease tokens | `AgentLeaseLedger` (sha256 digests only) | schema v2 (P0-01) |
| Device pairing tokens | `PairingDeviceLedger` (hashes only) | schema v2 (P1-05) |
| Hub / bridge credentials | macOS Keychain (`HubSecrets`) | Keychain item, no file schema |
| Console bearer + exchange codes | process memory, random per launch | never persisted — nothing to migrate |

`ConsoleCredentialFile` is a 0600 handoff file rewritten every launch and
removed on clean exit; it is a channel, not a store, and it is intentionally not
loaded across restarts.
