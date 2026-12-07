# Versioned integration contract (P2-05)

> Source of truth: `Sources/PopopxMacNode/Agent/IntegrationContract.swift`.
> Tests: `Tests/PopopxMacNodeTests/IntegrationVersioningTests.swift` (7 tests).
> The human contract for the bridge plugins now carries the matching header in
> `integrations/CONTRACT.md` / `integrations/CONTRACT.zh-CN.md` §0
> (`popopx-bridge-contract` v1.0.0, host `1.0.3`).

## What is versioned

An `IntegrationContract` is the machine-readable form of "what an integration may
ask of this node":

| Field | Meaning |
| --- | --- |
| `id`, `name` | stable identity (`[a-z0-9._-]`) |
| `version` | `ContractVersion` (semantic, `major.minor.patch`) |
| `compatibility` | `minimumHostVersion` + optional `maximumHostVersion` window |
| `inputSchema` / `outputSchema` | the tool-schema subset, validated at registration |
| `requiredOperations` | operations the integration calls (`engine.invoke`, …) |
| `allowedEngines` / `allowedTools` | the scope it may touch |
| `network`, `budget`, `timeoutSeconds` | resource envelope |
| `errorModel` | the error taxonomy it promises to speak |
| `healthCheckPath` | where the node can probe it |
| `registeredAt` / `revokedAt` | lifecycle |

`IntegrationContractValidator.validate` checks the document before anything is
stored: id/name shape, semantic version, at least one operation and one
engine-or-tool, schema subset, error model and health path. A document that fails
is refused with every issue listed, not the first one.

## Compatibility rules (`IntegrationCompatibilityChecker`)

Three layers, all enforced, each with its own refusal detail:

1. **Window** — `minimumHostVersion ≤ host ≤ maximumHostVersion` (when a maximum is
   declared). A contract whose window excludes the host is `incompatibleVersion`.
2. **Major equality** — the host may never run a contract with a different major
   version; inside a major, minor upgrades are compatible.
3. **Not newer than the host** — a contract version newer than the host build is
   refused: the host cannot run a contract it has never seen.

## Registry behaviour (`IntegrationRegistry`)

- `register` validates, checks compatibility, refuses a duplicate live version
  (`duplicateVersion`), a version not greater than the latest (`staleVersion`) and
  a revoked integration (`revokedContract` — revocation is sticky across restart).
- Older versions stay in `versionHistory`; `contract(_:)` keeps answering for them,
  so a consumer on 1.0.0 is not broken by a 1.1.0 registration. `activeContracts`
  answers the latest live version per id.
- The ledger is the hardened `AgentJSONLedger`: persist-first, 0600/0700,
  `O_NOFOLLOW`, `O_EXLOCK`, atomic write + fsync, corrupt quarantine, newer schema →
  read-only (`ledgerReadOnly`).
- `auditEvents` records `register` / `revoke` with the version and the checker's
  decision detail.

## Health monitor (`IntegrationHealthMonitor`)

A registered contract is not automatically healthy. The monitor tracks heartbeats
and failures per integration (`clock`, `timeout` 120 s, `failureThreshold` 3):

```
unknown ──(heartbeat)──→ healthy ──(failures ≥ 3)──→ unhealthy
   │                        │  ↑                         │
   └──(failures ≥ 3)──→ degraded ←──(heartbeat)──────────┘
```

`state`/`snapshot` answer the current truth (sorted, so diffs are stable). A stale
heartbeat older than the timeout degrades an integration without any failure — the
absence of evidence is reported as degradation, not as health.

## Relationship to the document contract

`integrations/CONTRACT.md` describes transports and authentication for the bridge
plugins; its §0 header pins the same version pair. Wire behaviour changes require
bumping both the document version and the in-code `ContractVersion`; the tests
assert the checker's semantics, and the document cites them. Neither file may
describe an authority the other lacks.
