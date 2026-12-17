# Node operations

This runbook covers node incidents outside a single settlement job.
For a certificate that does not settle, see [Settlement operations](settlement-operations.md).
For an L1 endpoint that keeps failing, see its Scenario 1: the settlement task waits and resumes
on its own.

The admin methods below use the same private listener as the settlement methods:
`rpc.admin-port`, `9091` by default, with no authentication.
`interop_*` methods are on the public JSON-RPC port, `rpc.readrpc-port`, `9090` by default.

## Epochs stop ending

This case applies to the default block clock, `[epoch.block-clock]`.
It ends an epoch every `epoch-duration` L1 blocks (default `6`) and logs at info
`Epoch ended, broadcasting event`, with `finished_epoch_number`.
The gauges `current_block_height` and `current_epoch` follow it.
The time clock, `[epoch.time-clock]`, logs neither and sets no gauge.
Both clocks log `Epoch synchronization completed` once, at startup.

The clock follows L1 heads over the websocket `l1.ws-node-url`.
The node logs that URL at startup, and it can carry an API key.

1. Check when `Epoch ended, broadcasting event` was last logged, and whether
   `current_block_height` still grows.
   Epochs have stopped if neither moved for several epochs: three times `epoch-duration` L1
   blocks is about four minutes with the default.
   While the L1 head is below `[epoch.block-clock] genesis-block`, the clock waits for it: that
   is not a stall.
2. Look for these logs:
   - `Failed to connect to L1 WebSocket` (warning) and `Attempting to reconnect to L1 WebSocket`
     (info): the clock is reconnecting.
   - `Block clock error` (error), after `Failed to receive block from stream`:
     the subscription ended, and the clock asked the node to shut down.
   - `Failed to start BlockClock` (error): the node could not reach the websocket at startup and
     did not start.
   - `Error during epoch rollover` (error): the clock runs, but the next epoch did not open.
     Report it; the steps below do not cover it.
3. Fix the websocket endpoint first.
   After a reconnect, the clock goes on with the missed blocks by itself.
   Restart the node only if it stopped, or if the endpoint sends new heads and
   `current_block_height` still does not grow.
   A restart also resumes every pending settlement job, including any stopped on purpose
   ([Scenario 3](settlement-operations.md#scenario-3-release-a-wallet-nonce-pipeline)).
   If the node still runs, list the `pending` jobs with `hasLiveTask: false`, and any
   `unreadable` row, first.
   If it stopped, the list cannot be read: say so before the restart.

## Aggsender reports pending and settled certificates out of order

Aggsender stops at its startup check when the node's latest pending certificate is at the same
height as the latest settled one, or below it.
It logs `error checking initial status` with
`settled (...) and pending (...) certs are different for same height` or
`settled cert height ... is higher than pending cert height ...`, and retries the check every
`AggSender.DelayBetweenRetries` (default `30s`).

The node keeps a pointer to each network's latest pending certificate.
`interop_getLatestPendingCertificateHeader` serves that pointer's header unless it is `Settled`.
A pointer left on an older, unsettled certificate gives the states above.
Moving the pointer to the settled certificate hides it, so the network has no pending
certificate and the check passes.
Once the pointer is at the settled height, the node refuses new certificates below it.
At that height, the usual replacement checks apply.
Do not remove the older certificate with `admin_removePendingCertificate`: that call acts on
whatever is stored at a height, not on a given certificate ID.

1. Read both pointers, with `NETWORK_ID` set:

   ```sh
   cast rpc --rpc-url "$RPC_URL" interop_getLatestSettledCertificateHeader "$NETWORK_ID"
   cast rpc --rpc-url "$RPC_URL" interop_getLatestPendingCertificateHeader "$NETWORK_ID"
   ```

   Go on only if the settled header has `status: "Settled"`, the pending header is not `null`,
   and its `height` is equal to or below the settled one.
   Go on only if no other submitter for the network is active: an aggsender held at its startup
   check sends nothing.
2. Right before the write, read both pointers again, from the same node as `ADMIN_RPC_URL`.
   Go on only if each still names the same `certificate_id`.
   Then point the pending pointer at the settled certificate, with `SETTLED_CERTIFICATE_ID` set
   to the settled `certificate_id`:

   ```sh
   cast rpc --rpc-url "$ADMIN_RPC_URL" admin_setLatestPendingCertificate "$SETTLED_CERTIFICATE_ID"
   ```

   This method checks nothing beyond the ID being known: it moves the pointer to that
   certificate's network and height.
3. Read both pointers again.
   `interop_getLatestPendingCertificateHeader` must return `null`, or a new certificate above the
   settled height if aggsender already sent one.
   At its next retry, aggsender logs `Initial status checked successfully`.
   If it logs another error instead, report it.
   If aggsender then sends no new certificate and keeps logging
   `Skipping certificate sending because there are pending certificates`, report it with any
   error logged before it.
