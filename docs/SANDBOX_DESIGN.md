# SANDBOX_DESIGN — what the compute cell enforces and what it only budgets

> Status: documented 2026-12-07 (P0-06). Sources: `Compute/HardenedSandbox.swift`,
> `Compute/ComputeManager.swift`, `Execution/ExecutionWorkspace.swift`,
> `Execution/SecureCleanup.swift`.

## The one-sentence boundary

The cell is a **process-level policy envelope** — per-task directory jail,
allow-listed environment, admission-time resource circuit breakers, one-shot
encryption key, verified wipe — not an OS-enforced sandbox. Swift and macOS give
this process no kernel facility (App Sandbox entitlements, `sandbox_init`,
`SIGKILL` on a worker PID) here: model work runs through the Ollama HTTP
transport, which this process does not spawn or own.

## What is enforced (testable, in code)

| Property | Mechanism | Where |
| --- | --- | --- |
| Workspace jail | every file verb resolves inside the task root; `..`/absolute/symlink escapes refused | `ExecutionWorkspace` |
| One throwaway directory per task | 0700 root, per-task subdirectory | `HardenedSandbox.open` |
| Environment allow-list | `PATH`/`LANG`/`TZ`/`TMPDIR`… only; credential-looking prefixes stripped even if allow-listed by mistake | `HostEnvironmentSanitiser` |
| Write-count/byte ceilings | `ComputeResourceLimits`: per-file, workspace, file-count | `ExecutionWorkspace` |
| Concurrency ceiling | `maximumConcurrentWorkspaces`; queue beyond it | `ComputeManager.pump` |
| Runtime ceiling | the model transport request carries `timeout`; a cancel revokes the workspace token, cancels the task, and force-finalizes after 3 s if the task has not settled | `ComputeManager.cancel`, `ComputeWorker` |
| Output confidentiality | one ephemeral 256-bit AES-GCM key per task, held in process memory only, zeroized on close (`memset_s`) | `HardenedSandbox` |
| Terminal cleanup | CSPRNG overwrite of every regular file, unlink, absence re-check; overwrite/removal failures are now **counted** in `SecureCleanupOutcome` (`overwriteFailures`, `removalFailures`) | `SecureCleanup` |
| Cleanup evidence | HMAC-signed zero-residue proof under its own `sandbox.v1` domain | `HardenedSandbox` |

## What is a budget / admission decision, not a measurement

- **Memory.** `HardenedSandboxLimits` says so in its own comment: the number is
  the *policy ceiling checked at admission* (`limits.memoryLimitBytes <=
  available`), not a per-process RSS sampler. A model that exceeds it after
  admission is not killed for exceeding it; the Ollama daemon runs outside the
  task and is bounded by the node's own admission gate. There is no cgroup,
  `taskpolicy`-based limit or `RLIMIT_AS` applied to a child — there is no
  child.
- **Runtime.** The "limit" is the transport timeout plus cancellation; a
  wedged daemon is handled by cancel/force-finalize bookkeeping, not by a
  kernel-enforced kill signal.
- **Erase.** APFS copy-on-write on SSDs may keep old blocks alive. The receipt
  says `removed` (the entries are gone), and the wipe reduces recoverability;
  it is **not** proof of physical destruction.

## What this design deliberately does not claim

- It is not kernel-level isolation and must not be described as such in the
  console, README or receipts.
- The zero-residue proof is evidence, not authority: nothing accepts it to
  start or widen a job.
- A local attacker running as the same uid is outside the threat model
  (they can read process memory); the cell defends against a misbehaving task
  and against leftovers on disk, which is what the code can actually prove.

## Failure reporting (2026-12-07)

`SecureCleanupOutcome` now carries:

- `overwriteFailures` — regular files whose open/type/identity/write/fsync
  check refused the overwrite (e.g. a mode-0400 file). A `zero_retention`
  receipt with a non-zero count must not be read as a complete erase.
- `removalFailures` — entries and the root that were still present after
  their removal attempt; `removed` stays honest (`false` whenever the root
  survives).

Tests: `ComputeWorkspaceTests.testAnUnwritableFileIsCountedAsAnOverwriteFailure`,
`testAnUnremovableEntryIsCountedAndRemovedStaysFalse`.
