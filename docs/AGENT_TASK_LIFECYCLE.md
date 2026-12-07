# Agent task lifecycle (P2-04)

> Source of truth: `Sources/PopopxMacNode/Agent/AgentTask.swift`.
> Tests: `Tests/PopopxMacNodeTests/AgentTaskLifecycleTests.swift` (7 tests).

## Ten states, one graph

```
created ──→ pending ──→ queued ──→ running ──→ succeeded
   │           │           │          │  │
   │           ├──→ waitingApproval    │  ├──→ paused ──→ running
   │           │        │  │           │  │
   └───────────┴────────┴──┴───────────┴──┴──→ cancelled / failed / timedOut
```

`AgentTaskState.allowedNext(after:)` is the only transition table.
`AgentTaskStore.transition` refuses everything else with
`AgentTaskTransitionError.illegalTransition`:

- `created → running` is illegal; a task must pass through pending and queued.
- A terminal state (`succeeded`, `failed`, `cancelled`, `timedOut`) has no
  outgoing edges — a late engine result can never overwrite a cancellation.
- From `waitingApproval` the task can go back to `queued` (approved) or to
  `cancelled` / `failed` / `timedOut`.
- `paused → running` is the only way back from a pause; `created` has no timeout
  edge (it was never admitted).

## Identity

Task ids are minted by the store (`task-<uuid>`) and are globally unique within the
node. The caller's `requestID`, the scheduler `executionID` and the approval request
id are recorded **alongside** the task (`attachExecution`, `attachApprovalRequest`)
so cancel, timeout and receipt answers can all be traced back to one record.

## Lifecycle fields

Each record carries `state`, `createdAt`/`updatedAt`, an ordered progress trail with
timestamps, optional execution and approval bindings, a timeout budget and a failure
reason. `AgentTaskStore.activeTasks` answers the non-terminal rows; a reopen after
restart reloads `queued`/`running` rows faithfully (they are **not** auto-resumed —
recovery policy belongs to the caller, see `docs/SHUTDOWN_RECOVERY.md`).

## How the pipeline drives it

`AgentExecutionPipeline.invoke`:

1. creates the task in `pending` on first sight of a request id;
2. parks it in `waitingApproval` when the approval policy demands the owner,
   attaching the approval request id;
3. moves it `waitingApproval → queued` (approved) or `pending → queued`;
4. transitions to `running` inside the scheduler operation, just before the engine
   call;
5. on success: validates the result schema, then `→ succeeded` and stamps the
   receipt — the receipt write happens after the state change, and a receipt write
   failure surfaces as an error, not a silent success;
6. on engine failure: `→ failed` with the reason and an `invoke.execute` audit row;
7. on timeout: `scheduler.cancel` + `engine.cancel` + `→ timedOut` + a `.timedOut`
   receipt;
8. on lease revocation: the task is marked `cancelled` **before** the scheduler and
   engine are cancelled, so a fast engine answer cannot race a `succeeded`
   transition (test: `testLeaseRevocationCancelsARunningExecution`);
9. a `cancelled` task always wins over whatever the engine reports afterwards.

## Persistence

`AgentTaskStore` shares the hardened ledger (`AgentJSONLedger`): persist-first,
0600 file in a 0700 directory, `O_NOFOLLOW`, `O_EXLOCK`, atomic write with fsync,
corrupt quarantine, newer schema → read-only. An illegal transition or a failed
write returns a typed error and leaves the visible state untouched.
