# Settlement operations

This runbook covers settlement-job recovery,
including the five scenarios from [#1675](https://github.com/agglayer/agglayer/issues/1675)
and the private `admin` JSON-RPC methods that resolve them.
These methods inspect or edit stored settlement state, or control a live settlement task.
They can cause an L1 transaction to be stopped, replaced, or re-driven.

The admin listener binds to `rpc.host` and `rpc.admin-port` and defaults to port `9091`.
`AGGLAYER_ADMIN_PORT` overrides the port.
The listener has no authentication beyond network placement, so do not expose it publicly.
Before overriding an outcome, verify the relevant transaction and nonce on L1.
The settlement contract's replay protection is the final double-settlement backstop for an
incorrect operator assertion.

The examples use positional parameters in their wire order and target
`http://127.0.0.1:9091/` by default.

## Unstick a settlement job

### Choose the recovery path

Before you reload a pending job with no live task, ask whether it was stopped on purpose
(Scenario 3).

| Scenario | Method | Effect and recovery |
|---|---|---|
| 1. A job looks stuck and must be inspected | `admin_listSettlementJobs`, then `admin_getSettlementJob(job_id)` | Find the job and inspect its task liveness, attempts, errors, and result. A pending job with `hasLiveTask: false` has no task; see Scenario 1. |
| 2. A job is wedged for a transient reason | `admin_abortSettlementTask(job_id)`, then `admin_reloadSettlementTask(job_id)` | Stop the stale task, wait for teardown, and respawn it from storage. |
| 3. A job blocks a wallet's nonce pipeline | `admin_abortSettlementTask(job_id)` | Stop the in-memory task without changing stored state. Reload it when it is safe to continue. |
| 4. A transaction was handled outside the node | `admin_insertSettlementAttempt(job_id, attempt, force?)` or `admin_markSettlementAttemptDefinitelyFailed(job_id, attempt_number, reason, force?)` | Register the external transaction, or record the trusted assertion that an existing attempt cannot land. |
| 4. No gas bump of a pending attempt fits under the fee ceilings | `admin_getSettlementJob`, L1 reads, then `admin_markSettlementAttemptDefinitelyFailed` or a ceiling change | See [Attempt stuck at the fee ceiling](#attempt-stuck-at-the-fee-ceiling). Abort and reload keep the ceilings. |
| 5. An attempt or completed-job result is wrong | `admin_removeSettlementAttemptResult(job_id, attempt_number, force?)` or `admin_forceRemoveSettlementJobResult(job_id)` | Remove the wrong attempt result, or un-complete and immediately re-drive the whole job. Correct attempt rows before force-removing a completed-job result. |
| 6. A certificate is `InError` after a reverted settlement | `interop_sendCertificate`, optionally `admin_unlinkCertificateSettlementJob(certificate_id)` first | Re-submitting the same certificate automatically supersedes its terminally reverted job with a fresh one. Manual unlink is available before re-submission. Both paths refuse a pending or successful linked job. |

### Scenario 1: find and inspect a job

Call `admin_listSettlementJobs` first.
Each readable summary carries:

- `jobId`, the optional `certificateId`, and storage-derived `status`;
- `hasLiveTask`, `attemptCount`, and the latest attempt's number, wallet, nonce, and transaction
  hash;
- `lastError`, a human-readable rendering of the latest recorded attempt result when it is a
  client error or L1 revert.

If one job's related storage records cannot be read, the list keeps the other jobs visible.
The failed row instead carries `jobId`, `status: "unreadable"`, and `error` with the full
contextual storage error.

Then call `admin_getSettlementJob` for full detail.
It carries `jobId`, `certificateId`, `status`, `hasLiveTask`, the contract address, ETH value,
gas limit, calldata, every attempt and recorded attempt result, the optional terminal
`jobResult`, and `lastError`.
An attempt includes `attemptNumber`, `senderWallet`, `nonce`, `txHash`,
`submissionTimeUnixSecs`, `maxFeePerGas`, `maxPriorityFeePerGas`, and `result`.

A `pending` job with `hasLiveTask: false` has durable state but no registered in-memory task.
Unless it was stopped on purpose (Scenario 3), reload it with `admin_reloadSettlementTask`.
A completed job normally has no live task, so `hasLiveTask: false` is expected there.

An L1 RPC error never ends a task: L1 reads retry every error until L1 answers.
A definite answer from the endpoint (HTTP 4xx other than 408 and 429, or JSON-RPC `-32600`,
`-32601`, `-32602`) logs at error from the first retry, as
`L1 endpoint gave a definite error answer, likely misconfigured`.
It usually means a wrong URL, API key or method support, and affects every network on that endpoint.
Other L1 errors log at warning, then at error as `Error while executing retryable callback`
after 5 failures in a row.
A pending job with `hasLiveTask: true` and repeated error logs of either kind is waiting on L1,
not wedged.
Fix the L1 connection or configuration; the task resumes on its own.
A queued `admin_reloadSettlementTask` takes effect only once L1 answers.
To stop the task sooner, use `admin_abortSettlementTask`, which interrupts the wait.

Both reads are point-in-time and not transactional.
A job that completes during a read can briefly appear pending without a live task, and task
liveness can change immediately after it is sampled.
Re-read the detail before acting on a surprising value.
The list call scans every settlement job and performs per-job lookups; use it for operator
diagnosis rather than high-frequency polling.

### Scenario 2: abort, inspect, and respawn a wedged task

The following sequence is copy-pasteable after replacing `JOB_ID` with a value returned by the
list call:

```bash
ADMIN_RPC_URL="${ADMIN_RPC_URL:-http://127.0.0.1:9091/}"
JOB_ID='<job-id-from-list>'

curl -sS -X POST "$ADMIN_RPC_URL" \
  -H 'content-type: application/json' \
  -d '{"jsonrpc":"2.0","id":1,"method":"admin_listSettlementJobs","params":[]}'

curl -sS -X POST "$ADMIN_RPC_URL" \
  -H 'content-type: application/json' \
  -d "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"admin_getSettlementJob\",\"params\":[\"$JOB_ID\"]}"

curl -sS -X POST "$ADMIN_RPC_URL" \
  -H 'content-type: application/json' \
  -d "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"admin_abortSettlementTask\",\"params\":[\"$JOB_ID\"]}"

curl -sS -X POST "$ADMIN_RPC_URL" \
  -H 'content-type: application/json' \
  -d "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"admin_getSettlementJob\",\"params\":[\"$JOB_ID\"]}"

curl -sS -X POST "$ADMIN_RPC_URL" \
  -H 'content-type: application/json' \
  -d "{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"admin_reloadSettlementTask\",\"params\":[\"$JOB_ID\"]}"

curl -sS -X POST "$ADMIN_RPC_URL" \
  -H 'content-type: application/json' \
  -d "{\"jsonrpc\":\"2.0\",\"id\":6,\"method\":\"admin_getSettlementJob\",\"params\":[\"$JOB_ID\"]}"
```

The abort response is JSON `null` on success.
The first detail read after abort must show `status: "pending"` and
`hasLiveTask: false` before reload can safely respawn the task.
If it still shows a live task, teardown is in progress; wait and repeat the detail read.

Reload creates a fresh task and result watcher when no task is registered.
If reload overlaps abort teardown, it returns `Unavailable`; retry after the detail read reports
`hasLiveTask: false`.
The final detail read should show `hasLiveTask: true`, unless the respawned task already completed
the job, in which case `status: "completed"` is the successful outcome.

When a task is still live, reload instead queues an in-task reload command.
It does not interrupt an L1 wait, so a successful response is not a promptness guarantee.
Unknown job IDs return `NotFound`; completed jobs return `AlreadyCompleted` because their stored
terminal results remain authoritative.

### Scenario 3: release a wallet nonce pipeline

Call `admin_abortSettlementTask` with the job ID:

```json
["<job-id>"]
```

Abort is runtime-only and leaves the pending job in storage.
After the cause of the blockage is safe or corrected, wait for `hasLiveTask: false` and call
`admin_reloadSettlementTask` to spawn a fresh task without restarting the node.

A live certificate waiter observes the abort as a closed watcher and errors.
The certificate can therefore move to `InError` even though a later respawn settles the stored job
successfully on L1.
After recovery, compare the certificate state, stored settlement result, and L1 outcome, then
reconcile that divergence manually.

### Scenario 4: register or abandon an externally handled transaction

The node checks only a registered transaction's sender and nonce.
First check on L1 that its `to`, `value`, and `input` equal the job's `contractAddress`,
`ethValue`, and `calldata`.
If they differ or cannot be checked, do not register it.
Then register it with `admin_insertSettlementAttempt`:

```json
[
  "<job-id>",
  { "txHash": "0x<32-byte-transaction-hash>" }
]
```

`txHash` is the only always-required request field.
When the transaction is available from the configured L1 RPC, the service uses its sender and
nonce as authoritative values and resolves omitted fees.
If the node's L1 RPC does not know the transaction, pass both `senderWallet` and `nonce`, copied
from the transaction you checked; otherwise the request returns `NotFound`.
The node trusts both values then.
Optional fields are `submissionTimeUnixSecs`, `maxFeePerGas`, and
`maxPriorityFeePerGas`.
The store appends the attempt and assigns its `attemptNumber`; it never overwrites an existing
attempt.

To assert that a recorded attempt will never land, call
`admin_markSettlementAttemptDefinitelyFailed`:

```json
[
  "<job-id>",
  7,
  "wallet rotated and nonce is no longer usable"
]
```

The `reason` is mandatory and is stored in an `abandonedByAdmin` client-error result.
Make this assertion only after confirming that the transaction cannot land.
The one exception is the fee ceiling case below: there the mark only lets the task re-send on the
same sender and nonce, so at most one of the two transactions can land.
Once the task reloads the edit, it can stop waiting on that attempt and drive settlement
elsewhere.

#### Attempt stuck at the fee ceiling

A gas bump must raise `maxFeePerGas` and `maxPriorityFeePerGas` each to at least 110% of the
previous value, rounded down to whole wei.
When no such bump of the newest pending attempt for a sender and nonce fits under the fee
ceilings, the task waits for that attempt to be mined.
It can be mined only while the L1 base fee is at or below its `maxFeePerGas`, and never if L1
drops it from the mempool.
Versions after `1.0.2-rc.2` re-send a dropped attempt by themselves
([#1995](https://github.com/agglayer/agglayer/pull/1995)); on those, skip step 4 and read the job
again.
`GET /health` on `rpc.readrpc-port` returns the node's `version`.
The node reads the ceilings only at startup:
`admin_abortSettlementTask` and `admin_reloadSettlementTask` keep them, so they do not help here.
Steps 1 and 2 only read.

1. In `admin_getSettlementJob`, take the `senderWallet` and `nonce` of the job's newest attempt.
   Go on only if `senderWallet` is the node's signer, `Cert signer address` in its startup log.
   Among the attempts for that pair, take the highest `attemptNumber` with no `result`.
   Go on only if no bump of that attempt fits: 110% of its `maxFeePerGas`, rounded down, is above
   `max-fee-per-gas-ceiling`, or 110% of its `maxPriorityFeePerGas`, rounded down, is above
   `max-priority-fee-per-gas-ceiling`, both in `[settlement.pessimistic-proof-tx-config]`.
   Both ceilings default to `100gwei` (`cast to-wei 100 gwei` gives it in wei).
   If a bump fits, the task sends it by itself once the sender's earlier nonces are mined;
   if `cast nonce` in step 2 is lower than `nonce`, look at the earlier nonce first.
2. Set `L1_RPC_URL` to the node's own settlement RPC, `l1.node-url` in its config, set
   `SENDER_WALLET` and `NONCE` from step 1, and run:

   ```bash
   set -o pipefail; cast nonce --rpc-url "$L1_RPC_URL" "$SENDER_WALLET" 2>&1 \
     | sed -E 's#[[:alpha:]]+://[^[:space:]]+#<url>#g'
   set -o pipefail; cast rpc --rpc-url "$L1_RPC_URL" eth_getTransactionBySenderAndNonce \
     "$SENDER_WALLET" "$(cast to-hex "$NONCE")" 2>&1 \
     | sed -E 's#[[:alpha:]]+://[^[:space:]]+#<url>#g'
   set -o pipefail; cast base-fee --rpc-url "$L1_RPC_URL" 2>&1 \
     | sed -E 's#[[:alpha:]]+://[^[:space:]]+#<url>#g'
   ```

   The URL can carry an API key, and `cast` prints it in transport errors:
   `sed` hides any URL, and `pipefail` keeps the exit status of `cast`.
   If the lookup returns one of the job's attempts with a non-null `blockNumber`, it is mined:
   wait for its confirmations.
   Otherwise, go on only if `cast nonce` returns exactly `NONCE`.
   A lower value means an earlier nonce must land first.
   A higher one means this nonce is used: this case does not apply.
   Read the lookup result:
   - A transaction whose `hash` is the `txHash` of one of the job's attempts: L1 still holds it.
   - A transaction with any other `hash`: another transaction holds the nonce;
     this case does not apply.
   - `null`, or the `-32001 "not found"` error some gateways return: the endpoint does not see
     it.
     Repeat the lookup until it misses three times in a row, at least two minutes apart.
     Three misses show what this endpoint sees, not that no mempool holds the attempt.
3. Choose the fix:
   - Missed three times, and the base fee is at or below `max-fee-per-gas-ceiling`: step 4.
   - Otherwise wait and repeat step 2: a re-send would be capped at the ceiling, and a held
     attempt can be mined once the base fee is at or below its `maxFeePerGas`.
     Raise the ceilings (step 5) only if the job cannot wait.
4. Only on `1.0.2-rc.2` or earlier.
   Right before the mark, read the job and run the reads of step 2 again.
   Go on only if the job is still `pending` with `hasLiveTask: true`, the attempt is still the
   newest for the pair with no `result`, and the reads still lead to step 4:
   the task records a landed transaction only after its confirmations.
   Mark that attempt with `admin_markSettlementAttemptDefinitelyFailed`.
   Read the job again: if it shows `status: "completed"`, stop.
   Otherwise act on the `liveTask` that the mark call returned, as the
   [mutation response contract](#mutation-response-contract) says.
   If it is `queued`, wait for the task: an abort can leave the certificate `InError`
   (Scenario 3).
   With no attempt left without a `result` for the pair, the task re-sends on the same nonce at
   current fees, capped at the ceilings.
   If the marked transaction lands after all, the task still recognises its hash.
   Only one transaction from that sender can land at that nonce.
   If the job stays stuck on the same pair, repeat from step 1.
5. Raise each ceiling that blocks above 110% of the attempt's matching fee.
   Raise `max-fee-per-gas-ceiling` also to at least the base fee of step 2, or the replacement
   cannot be mined; add the priority fee to keep its full tip.
   Then restart the node.
   The task then sends a replacement on the same nonce, whether or not L1 still holds the
   attempt.
   Each fee is the previous one times its `*-multiplier-factor` (at least 110%), or the network
   estimate if higher, capped at the new ceiling.
   The new ceilings apply to every settlement job.
   A restart also resumes every pending job, including any stopped on purpose (Scenario 3):
   list the `pending` jobs with `hasLiveTask: false`, and any `unreadable` row, first.

### Scenario 5: correct a recorded result

To undo an attempt result, call `admin_removeSettlementAttemptResult`:

```json
[
  "<job-id>",
  7
]
```

The task treats that attempt as pending again and re-derives its outcome from L1.

#### Correct, then remove

To fix a wrongly completed job, first correct its attempt rows with the trailing literal
`"force=true"` while the terminal job result still blocks re-driving.
Only then call `admin_forceRemoveSettlementJobResult`.
That call removes the job result and immediately spawns a task, which re-derives the outcome from
the stored attempts.

Use the forced form appropriate to the correction.

Mark an attempt definitely failed:

```json
["<job-id>", 7, "attempt cannot land", "force=true"]
```

Remove an attempt result:

```json
["<job-id>", 7, "force=true"]
```

Insert a replacement attempt:

```json
[
  "<job-id>",
  { "txHash": "0x<32-byte-transaction-hash>" },
  "force=true"
]
```

Then un-complete and re-drive the job:

```json
["<job-id>"]
```

That last call is `admin_forceRemoveSettlementJobResult` and returns JSON `null`.
Unlike the three attempt mutations, it does not return an `attemptNumber` or `liveTask` field.

Do not reverse this order.
Once the job result is removed, the new task can immediately re-record a result from the still
incorrect attempt rows.
Outstanding callers that already hold the completed job's result watcher are not revoked.
Ensure certificate processing for the associated job is quiesced before force-removing the result,
or a certificate task can act on the removed result while the fresh settlement task re-drives the
job.

### Scenario 6: unlink a certificate from its reverted settlement job

The default recovery path is [automatic supersede on re-submission](#certificate-re-submitted-after-a-reverted-settlement).
The aggsender can re-send the same certificate with a fresh proof once the cause of the revert is corrected;
no admin call is required.
Use `admin_unlinkCertificateSettlementJob`
when an operator wants to remove the certificate's link to the reverted job before that re-submission.

First confirm the linked job really reverted, then unlink the certificate:

```bash
ADMIN_RPC_URL="${ADMIN_RPC_URL:-http://127.0.0.1:9091/}"
CERTIFICATE_ID='0x<certificate-id>'

curl -sS -X POST "$ADMIN_RPC_URL" \
  -H 'content-type: application/json' \
  -d "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"admin_unlinkCertificateSettlementJob\",\"params\":[\"$CERTIFICATE_ID\"]}"
```

The response carries the unlinked job id.
Only the certificate→job link is removed: the job, its attempts, its terminal result,
and its own link back to the certificate stay, so `admin_getSettlementJob` still shows the certificate on it.
The aggsender's next re-submission then gets a fresh settlement job.
It can settle once the cause of the original revert is corrected.

The call is refused unless the linked job terminally reverted:
`NotCompleted` while it has no terminal result, because it may still settle,
and `AlreadyCompleted` when it succeeded, because the certificate is settled through it.
In both cases a replacement's job would compete for the same height.
For the same reason, never revive an unlinked job with `admin_forceRemoveSettlementJobResult`
or `admin_reloadSettlementTask`.
Certificates without a settlement job return `NotFound`.

### Certificate re-submitted after a reverted settlement

A settlement job that terminally reverted on L1 leaves its certificate `InError`.
The aggsender may re-send that certificate with a fresh proof for the same state transition.
[`Certificate::hash`](../../../crates/agglayer-types/src/certificate/mod.rs) excludes `aggchain_data`
and the explicit L1 info tree leaf count, so updating those fields preserves the certificate id.
The [RPC replacement gate](../../../crates/agglayer-rpc/src/lib.rs) accepts the replacement
because the stored job's result is a terminal revert.
It refuses while that job has no terminal result or after it succeeded.

The node re-proves the certificate and creates a fresh settlement job for it.
The reverted job's calldata is frozen at creation
and may contain a proof whose public inputs no longer match L1 after an aggchain parameter or verification key change.
[`insert_settlement_job_with_certificate`](../../../crates/agglayer-storage/src/stores/state/settlement/mod.rs) lets the fresh job supersede the reverted one.
It writes the new job and moves the certificate's forward link in one atomic batch,
while preserving the reverted job, its terminal result, and its link back to the certificate.
`admin_getSettlementJob` therefore shows the certificate on both jobs.

Supersede relies on the terminal revert remaining valid across L1 reorgs,
the same assumption made by the RPC replacement gate.
Do not revive a superseded job with `admin_forceRemoveSettlementJobResult` or `admin_reloadSettlementTask`.
A revived job would compete with the fresh one for the same height,
leaving the settlement contract's replay protection as the double-settlement backstop.

## Mutation response contract

The three attempt mutations return this shape:

```json
{
  "attemptNumber": 7,
  "liveTask": "queued"
}
```

`liveTask` has three wire values:

| Value | Meaning | Operator action |
|---|---|---|
| `queued` | A reload command was queued for the live task. This is not a wake-up or promptness guarantee; the task handles it at a later run-loop control check. | Verify the job's subsequent behavior before relying on the edit. Use abort, wait for teardown, then reload when prompt application matters. |
| `absent` | The edit is durable, but no live task exists. This is expected for a forced edit of a completed job. | For a pending job, call `admin_reloadSettlementTask`, which now respawns dead tasks. For a completed job, make all corrections first, then call `admin_forceRemoveSettlementJobResult`. |
| `notify-failed` | The edit is durable, but the registered task was cancelled or could not accept the reload command and can act on stale memory. | Call `admin_reloadSettlementTask`; it respawns a dead task. If a live task is wedged, abort it, wait for `hasLiveTask: false`, then reload. |

`admin_abortSettlementTask`, `admin_reloadSettlementTask`, and
`admin_forceRemoveSettlementJobResult` return JSON `null` on success.

## Error contract for automation

Branch on the top-level numeric JSON-RPC error `code`.
Do not branch on `message`: it contains human-readable report context and is not a stable
interface.
The serialized tag in `data.classified.code` is useful for logs, but the numeric code is the
script contract.

`RpcErrorCode` in `agglayer-types` is the sole allocator for application error codes across the
node.
Each variant owns its numeric code and kebab-case tag.
An unclassified error fails closed as the standard JSON-RPC internal error `-32603`.

This table is rendered from `crates/agglayer-types/src/rpc_error_code.rs` and includes the
pre-existing public-API allocations because the enum is node-wide.
Codes `-10001` through `-10005` and `-10007` belonged to the removed
`interop_sendTx`/`interop_getTxStatus` flows (#1692);
they are retired and must not be reused.

| Variant | `code()` | `tag()` | Meaning |
|---|---:|---|---|
| `InvalidParams` | `-32602` | `invalid-params` | A supplied value conflicts with authoritative state. Structurally invalid JSON-RPC parameters also use standard code `-32602`. |
| `SendCertificate` | `-10006` | `send-certificate` | Certificate submission failed. |
| `NotFound` | `-10008` | `not-found` | The referenced job, attempt, attempt result, L1 transaction, or certificate header does not exist. |
| `MethodDisabled` | `-10009` | `method-disabled` | The method is permanently disabled. |
| `AlreadyCompleted` | `-10010` | `already-completed` | The job has a terminal result and the operation was not forced, or reload/abort targeted a completed job. |
| `NotCompleted` | `-10011` | `not-completed` | The operation requires a terminal job result, but none exists. |
| `NoLiveTask` | `-10012` | `no-live-task` | Abort targeted a pending job with no registered task. Use reload to respawn it. |
| `TaskStillLive` | `-10013` | `task-still-live` | The operation requires the task to be gone, but it is still live. Abort or wait for teardown first. |
| `Unavailable` | `-10014` | `unavailable` | A transient L1, storage-reload, task-teardown, or command-queue condition occurred; retry later. |

## Follow-on operations

Pause/resume and full quiesce, a durable admin audit log, and public read exposure remain out of
scope for now.
Per-job keying of the service admin-operation lock and list pagination are also possible
follow-ups as the operator surface grows.
