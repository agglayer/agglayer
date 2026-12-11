---
name: node-incident
description: >
  Investigate and recover an incident on a running agglayer node by following its runbooks.
  Use when a certificate does not settle, a settlement job looks stuck, L1 errors repeat,
  epochs stop ending, or aggsender reports pending and settled certificates out of order.
---

# Node incident

The runbooks are the source of truth; this skill says how an agent applies them:

- `docs/knowledge-base/src/settlement-operations.md`: settlement jobs, attempts, and results.
- `docs/knowledge-base/src/node-operations.md`: epochs and the pending certificate pointer.

Read the runbook section for the case before you act on it.

## Rules

- Classify every call before you run it:
  1. Read: `admin_get*`, `admin_list*`, `interop_get*`, `GET /health`, `cast` reads of L1, logs,
     and metrics.
     Run these on your own.
  2. Write: every other call, including the other `admin_*` methods, `interop_send*`, any L1
     transaction, a config change, and restarting the node or aggsender.
     Several writes make the node send, stop, or re-send an L1 transaction.
- Before a write, show the operator the evidence and the exact call.
  Run it only after they approve that call; one approval never covers another call.
- Prefer the fix the runbook gives without a node restart.
  A restart resumes every `pending` job with `hasLiveTask: false`.
  Before proposing one on a running node, list these jobs and any `unreadable` row, and name
  them in the approval.
  If the node is down, say in the approval that these jobs are unknown.
- Reads are point-in-time: read again right before each decision.
- Report what every check returned.
  Mark anything you did not check as unverified.

## Access

The admin listener has no authentication; it must be reachable only from the node's network.
Ask the operator for the admin and public RPC URLs when they are not given.
The L1 URLs can carry an API key: `cast` prints them in transport errors, and the node logs
`l1.ws-node-url` at startup.
Ask the operator to export `L1_RPC_URL` before starting your session.
Never print it.
Run every L1 read the way step 2 of the fee ceiling case in the settlement runbook does:
`set -o pipefail;` before `cast`, and `2>&1 | sed -E 's#[[:alpha:]]+://[^[:space:]]+#<url>#g'`
after it.
Pass node logs through the same `sed` before you show or report them.

```sh
ADMIN_RPC_URL="${ADMIN_RPC_URL:-http://127.0.0.1:9091/}"
RPC_URL="${RPC_URL:-http://127.0.0.1:9090/}"

cast rpc --rpc-url "$ADMIN_RPC_URL" admin_listSettlementJobs
cast rpc --rpc-url "$ADMIN_RPC_URL" admin_getSettlementJob "$JOB_ID"
cast rpc --rpc-url "$RPC_URL" interop_getLatestSettledCertificateHeader "$NETWORK_ID"
cast rpc --rpc-url "$RPC_URL" interop_getLatestPendingCertificateHeader "$NETWORK_ID"
curl -s "${RPC_URL%/}/health"
```

## Operator loop

1. Get the scope: network ID, certificate ID or job ID, and the symptom.
   For a settlement case, find the job: a certificate's jobs are the rows of
   `admin_listSettlementJobs` with its `certificateId`; superseded and unlinked jobs keep it.
   Take the `pending` one.
   If none is pending, the newest row (job IDs sort by creation) is history: read it, and
   confirm the job with the operator before any write.
   If more than one is pending, or no row matches, ask the operator.
2. Read the state and match the first case below.
3. Follow the runbook section; read again before each decision.
4. Propose each write as the rules say.
5. After a write, read again and check the end state the runbook gives.
6. Report: the case, every read with its time and result, every write with its approval and
   response, and the end state.

## Triage

Pick the first case that matches:

1. Aggsender logs `error checking initial status` with `certs are different for same height` or
   `settled cert height ... is higher than pending cert height`:
   node runbook, "Aggsender reports pending and settled certificates out of order".
2. The node uses `[epoch.block-clock]` and has not logged `Epoch ended, broadcasting event` for
   several epochs: node runbook, "Epochs stop ending".
3. The certificate is `InError` and its job is `completed` with `jobResult.outcome: "revert"`:
   read `cast receipt` of its `jobResult.txHash`.
   If it shows `status` `0 (failed)`: settlement runbook, Scenario 6 and
   "Certificate re-submitted after a reverted settlement".
   Otherwise, or if there is no receipt, stop and hand over.
4. The operator says a transaction was sent or replaced outside the node: Scenario 4.
   Run its L1 check before proposing an insert; if it fails, hand over.
   If the job is `pending` with `hasLiveTask: false`, follow case 5 before any reload.
5. The job is `pending` with `hasLiveTask: false`: no task runs it.
   Ask the operator whether it was stopped on purpose (Scenario 3).
   If not, read it again and propose `admin_reloadSettlementTask` (Scenario 1).
6. The job is `pending`, `hasLiveTask: true`, and L1 error logs repeat: the task waits on L1.
   Follow the L1 error part of Scenario 1.
7. The job is `pending`, `hasLiveTask: true`, and its newest attempt has a
   `submissionTimeUnixSecs` older than `retry-on-not-included-on-l1.max-interval`
   (10 minutes by default): check the [fee ceiling case](#fee-ceiling-case).
   A mined transaction waiting for its confirmations looks the same; its step 2 tells them apart.
8. A recorded attempt or job result is wrong: Scenario 5.
9. Anything else: find the case in the settlement runbook table "Choose the recovery path".
   If none matches, report the evidence and hand over to the operator.

## Fee ceiling case

Settlement runbook: "Attempt stuck at the fee ceiling", under Scenario 4.
Abort and reload cannot fix it: the node keeps its ceilings until a restart.
Follow its steps; hand over where it says the case does not apply.

- Steps 1 and 2 only read: run them, then pick the fix as step 3 says.
  Show the job ID, `attemptNumber`, `senderWallet`, `nonce`, both fees, both ceilings, and every
  `cast` output with its time.
- Step 4, the mark: in the approval, give the node's `version` from `/health`, say the attempt
  is missing from this L1 endpoint, not from every mempool, and that only one transaction can
  land at that nonce.
  Propose this call:

  ```sh
  cast rpc --rpc-url "$ADMIN_RPC_URL" admin_markSettlementAttemptDefinitelyFailed \
    "$JOB_ID" "$ATTEMPT_NUMBER" "missed by the settlement RPC three times at the fee ceiling"
  ```

- When step 3 says to wait, report that and read again later.
  Propose step 5 only if the operator says the job cannot wait: new values for the ceilings that
  block, a config change, and a node restart.
- After step 4 or 5, on each read of the job: if it shows `status: "completed"`, report its
  `jobResult.outcome`; if it has a `certificateId`, read `interop_getCertificateHeader` for it
  and report its `status`; then stop: only `success` means the job settled.
  The task saves a new attempt before it broadcasts it, so a new attempt alone is only progress.
  If new attempts keep getting a client error `result`, report the evidence and hand over.

## Stop and hand over

Stop, report the evidence, and hand over to the operator when:

- a read right before a write no longer shows what the decision rests on;
- a write returns an error the runbook does not cover, or the state after it differs from what
  the runbook says;
- two reads of the same fact disagree, for example two L1 endpoints;
- no runbook case matches.
