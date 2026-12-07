# Tool registry (P2-02)

> Source of truth: `Sources/PopopxMacNode/Agent/ToolRegistry.swift`.
> Tests: `Tests/PopopxMacNodeTests/ToolRegistryTests.swift` (8 tests).

## Principle: registration ≠ execution right

A `ToolDescriptor` describes what a tool *is*: its id, version, schema, risk level,
engine scope and side-effect class. Registering it makes it discoverable and
preparable — it conveys **no** right to call the engine. Execution additionally
requires a capability grant that names the tool (`docs/AGENT_CAPABILITIES.md`) and
the approval policy and the lease gate (`docs/APPROVAL_SYSTEM.md`).

## Descriptor

| Field | Meaning |
| --- | --- |
| `id` | `[A-Za-z0-9._-]`, 1–120 chars, unique |
| `version` | semantic `x.y.z`; re-registering the same id requires a **greater** version |
| `inputSchema` / `outputSchema` | the supported JSON-Schema subset (`ToolParameterSchema`, validated at registration) |
| `requiredOperations` | default `["engine.invoke"]` |
| `engineScope` / `engineAction` | the one engine action this tool performs |
| `risk` | `readOnly` < `lowRisk` < `sensitive` < `destructive` |
| `timeoutSeconds` | executor deadline, passed to the scheduler |
| `maxPayloadBytes` | encoded-JSON size cap (default 256 KiB) |
| `externalSideEffect` | `none` or an unsafe-to-repeat kind |
| `availability` | `available` / `disabled` / `revoked` |
| `builtIn` | catalog tools are built-in and cannot be replaced by plugin data |

Schema validation is a closed subset check (`ToolSchemaValidator.validateSchema`):
unknown types, negative bounds, or a non-object root refuse the registration
instead of being partially enforced.

## Lifecycle

- `register`: validates descriptor and schema; same id + equal version is
  `duplicateID`, a lower version is `staleVersion`, a revoked tool cannot be
  resurrected by re-registering.
- `setAvailability`: toggles dispatchability without deleting the record.
- `revoke`: sticky — `revokedAt` is set and the descriptor keeps answering so
  audits can name it.
- `deregister`: removes a non-revoked record.
- `prepare(id:arguments:)`: the pipeline seam. Checks availability, validates the
  arguments against the schema, measures the encoded payload, and returns the
  unkeyed execution guarantee. A refused preparation never reaches the engine.

All mutations follow persist-first: the ledger write (`AgentJSONLedger`) must
succeed before the in-memory catalog changes. A read-only ledger (newer schema)
refuses every mutation with `ledgerReadOnly` and is surfaced as a warning on the
registry.

## Built-in catalog

The production composition root registers, at boot, one built-in tool per
`EngineCapabilityCatalog` action (`engine.<engine>.<action>`), so the registry
cannot describe a routing the engine table does not perform. Risk mapping:

- catalog `destructive` or `requiresOwnerApproval` → `.destructive`;
- `status` / `registry` / `poll` / `list` / `health` → `.readOnly`;
- everything else → `.sensitive`.

The approval gate — not the tool's name — decides whether an owner decision is
needed; unclassified actions default to asking.
