# Idempotency and reliable execution (P2-07)

> Source of truth: `Sources/PopopxMacNode/Agent/Idempotency.swift` and
> `Sources/PopopxMacNode/Agent/AgentExecutionPipeline.swift`.
> Tests: `Tests/PopopxMacNodeTests/AgentPipelineTests.swift` (23 tests) plus the
> pipeline route E2E in `WebConsoleBindTests` (3 tests, real pipeline behind the
> HTTP surface).

## The vocabulary, honestly

Three words that are not synonyms, and one claim this node does **not** make:

| Guarantee | Meaning for this node |
| --- | --- |
| `atMostOnce` | the node will never start the operation twice; a retry after an ambiguous failure is refused because the first attempt may already have had its external effect |
| `atLeastOnce` | the operation is safe to repeat (no external side effect); retried after failures classified `retryable` |
| `effectivelyOnce` | the caller supplies an idempotency key; the second request with the same key **and the same payload digest** returns the first receipt and runs nothing |

**Exactly-once delivery is not claimed.** A process crash between the external
side effect and the receipt write leaves a real gap. `effectivelyOnce` means
"deduplicated within this node's ledger", never a distributed transaction.

`ExternalSideEffectKind.isUnsafeToRepeat` is `self != .none` — a local file write
is deliberately on the unsafe side: the node cannot know whether the file
matters. Mail, calendar, publish, webhook, payment and external-system writes all
never auto-retry, keyed or not.

## Building blocks

**`IdempotencyKey`** — trimmed, 1–128 chars, `[A-Za-z0-9._:-]` only; anything
else is refused at the edge (`400`), never silently coerced.

**`ExecutionFingerprint`** — canonical SHA-256 over
`agentID | toolID | rendered(arguments)` with sorted object keys and canonical
JSON escaping. The same logical payload always digests the same; a substituted
payload can never pass for a replayed one.

**`ExecutionRetryPolicy`** — `maximumAttempts` (default 3), exponential backoff
(`initial × 2^(attempt−1)`, capped at 60 s), `retryableCategories` (default
`[.retryable]`). `permitsRetry` grants a retry only when **all three** hold:
attempts remain, the side effect is safe to repeat, and the failure category is
listed retryable. `ExecutionRetryPolicy.none` disables retries entirely.

**`ExecutionReceipt`** — `id` (`receipt-<sha256(executionID|state) prefix 16>`),
request id, execution id, idempotency key, agent, tool, engine, terminal state
(`succeeded`/`failed`/`cancelled`/`timedOut`), guarantee, payload result digest,
attempt count, timestamp and detail. **Every completed run gets a receipt** —
unkeyed runs are stamped too; the key only decides whether a retry can replay it.

## `DeduplicationStore`

Hardened ledger (`agent-idempotency.json`, same discipline as every P2 store:
persist-first, 0600/0700, `O_NOFOLLOW`, `O_EXLOCK`, atomic+fsync, corrupt
quarantine, newer schema → read-only). Bounds: 256 entries / 256 receipts;
eviction only removes non-`inFlight` entries.

`begin(key:requestDigest:…)` answers one of:

| Outcome | When | Pipeline reaction |
| --- | --- | --- |
| `unkeyed` | no key | proceeds; guarantee chosen from the side-effect class |
| `fresh(attempt:)` | new key, or a failed *safe* operation replaying | proceeds; attempt counter increments |
| `duplicateInFlight` | same key currently running | refused (`409`), the first run is never duplicated |
| `duplicateCompleted` | same key, same digest, completed | returns the stored receipt, **runs nothing** |
| `duplicateFailedRefused` | same key, failed on an unsafe side effect | refused (`409`) instead of attempting the side effect again |

A different payload digest under a claimed key throws `conflictingPayload`
(`securityViolation` → `400`). A "completed" entry whose receipt has vanished is
an `unknownKey` **refusal**, not a re-run: refusing is safer than repeating a
completed side effect.

`priorOutcome(forKey:requestDigest:)` is the read-only probe the pipeline uses
*before* approval, so an owner is never asked twice for work that already
completed, and a conflicting payload is caught before anyone is interrupted.

## The 13-link chain (one `invoke`, every link can refuse)

1. **Tool lookup** — the catalog says what may run, on which engine, at what risk.
2. **Lease authorization** — `AgentLeaseManager`, the caller's bearer token.
3. **Task identity** — one task per request id; a terminal task without a keyed
   receipt refuses a blind repeat.
4. **Capability evaluation** — default-deny over live grant/agent/lease state
   (`docs/AGENT_CAPABILITIES.md`).
5. **Tool preparation** — closed schema subset + payload budget
   (`docs/TOOL_REGISTRY.md`).
6. **Approval** — policy → propose/wait, or redeem a one-shot receipt
   (`docs/APPROVAL_SYSTEM.md`).
7. **Idempotency** — `begin` on the key; replay answers with the receipt,
   conflicts refuse.
8. **Scheduling** — bounded concurrency, cost, timeout, cancellation
   (`EngineScheduler`).
9. **Engine execution** — through the P1-02 `NodeEngine` handle.
10. **Result validation** — engine domain result + declared output schema.
11. **Task termination** — `succeeded` / `failed` / `cancelled` / `timedOut`
    (`docs/AGENT_TASK_LIFECYCLE.md`).
12. **Execution receipt** — written with the terminal state; a write failure
    surfaces as an error, not a silent success.
13. **Audit** — capability-registry rows for allow and deny alike.

Two concurrency guards: an `inFlightRequests` set inside the pipeline actor
prevents actor reentrancy from starting the same request twice, and
`DeduplicationStore.duplicateInFlight` is the durable second line (a restart
mid-run still refuses a duplicate start).

`leaseRevoked(taskID:)` is the emergency road: task marked `cancelled` **before**
the scheduler job and the engine run are cancelled, so a fast engine answer can
never race a `succeeded` transition.

## Unsafe effects are never retried

`ExecutionRetryPolicy.permitsRetry` refuses any retry when
`sideEffect.isUnsafeToRepeat`, independent of key, attempts and category. A
failed keyed attempt stays failed; replaying the key answers with the failed
receipt (`duplicateFailedRefused`) rather than a second attempt. Pinned by
`testFailedUnsafeSideEffectIsNeverRetried` and
`testExternalSideEffectWithoutKeyIsAtMostOnce`.

## Test coverage matrix (23 pipeline tests + 3 route E2E tests)

| Area | Tests |
| --- | --- |
| full chain + audit | `testPipelineRunsTheFullChainAndAudits` |
| at-most-once unsafe | `testExternalSideEffectWithoutKeyIsAtMostOnce` |
| refusal ordering | `testUnknownToolIsRefusedBeforeTheLease`, `testRevokedLeaseIsRefused`, `testUnregisteredAgentIsDenied`, `testDeviceFingerprintMismatchIsDenied`, `testExpiredCapabilityIsDenied`, `testRevokedGrantIsDeniedAndAudited`, `testRevokedToolAndInvalidSchemaAreRefused` |
| approval | `testSensitiveToolWaitsForApprovalThenExecutesTheSameTask`, `testDeniedApprovalNeverExecutes`, `testExpiredApprovalIsRefused`, `testRedeemedApprovalCannotBeReplayed`, `testParameterSubstitutionAfterApprovalIsRefused`, `testCapabilityChangeInvalidatesTheApproval` |
| idempotency | `testKeyedReplayReturnsTheReceiptAndRunsOnce`, `testConflictingKeyedPayloadIsRefused`, `testFailedUnsafeSideEffectIsNeverRetried`, `testInFlightKeyRefusesASecondStart`, `testConcurrentDuplicateRequestsRunOnce` |
| lifecycle / failure paths | `testLeaseRevocationCancelsARunningExecution`, `testHungEngineIsTimedOut`, `testResultOutsideTheOutputSchemaFailsTheRun` |
| HTTP surface | `test_agentInvokeRouteRunsTheRealPipelineEndToEnd`, `test_agentApprovalRouteDecidesPendingRequests`, `test_pipelineRefusalsMapOntoDistinctHTTPStatuses` |

## Residual risks

- The ledger keeps 256 receipts; a replay older than the eviction window answers
  `unknownKey` (refused), never a silent re-run — but callers should treat old
  keys as expired rather than expect the receipt forever.
- A crash between side effect and receipt write is a known gap (see vocabulary);
  keyed retries of unsafe operations answer "refused", which is the
  conservative side of that gap.
- Retry policy is enforced by the pipeline for engine runs; no background
  meter or distributed dedupe exists (single-node semantics by design).
