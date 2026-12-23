# Storage

Agglayer storage is implemented on RocksDB with a strict separation
between physical database mechanics and logical domain stores.

## Database topology

Storage configuration exposes multiple paths,
either inferred from a common `db-path` or configured explicitly.
At runtime,
the node currently opens pending/state/epochs databases,
and optionally debug storage in debug mode.

| Database | Default subpath | Primary purpose |
|---|---|---|
| Pending DB | `pending/` | Pending queue and proof material |
| State DB | `state/` | Canonical per-network state |
| Epochs DB root | `epochs/` | Root directory for per-epoch RocksDB instances |
| Debug DB | `debug/` | Debug-only certificate traces (opened only in debug mode) |

See `crates/agglayer-config/src/storage.rs` for configuration details.

Note:

- `metadata_db_path` exists in config today,
  but node startup currently does not open a dedicated metadata RocksDB.
  Metadata is stored via the `metadata_cf` column family in the state DB.

## Physical vs logical layers

- **Physical layer** (`crates/agglayer-storage/src/storage/`):
  typed column-family access,
  serialization codecs,
  batched writes,
  iterators,
  and RocksDB open/migration mechanics.
- **Logical layer** (`crates/agglayer-storage/src/stores/`):
  domain stores with business-oriented APIs (`StateStore`, `PendingStore`,
  `EpochStore`, `DebugStore`).

Keep domain policy in logical stores.
Keep encoding and persistence mechanics in the physical layer.

## Column families by store

State DB (`stores/state/cf_definitions.rs`):

- `certificate_header_cf`
- `certificate_per_network_cf`
- `latest_settled_certificate_per_network_cf`
- `metadata_cf`
- `local_exit_tree_per_network_cf`
- `balance_tree_per_network_cf`
- `nullifier_tree_per_network_cf`
- `network_info_cf`
- `disabled_networks_cf`

Pending DB (`stores/pending/cf_definitions.rs`):

- `latest_proven_certificate_per_network_cf`
- `latest_pending_certificate_per_network_cf`
- `pending_queue_cf`
- `proof_per_certificate_cf`

Per-epoch DB (`stores/per_epoch/cf_definitions.rs`):

- `per_epoch_certificates_cf`
- `per_epoch_metadata_cf`
- `per_epoch_proofs_cf`
- `per_epoch_start_checkpoint_cf`
- `per_epoch_end_checkpoint_cf`

Debug DB (`stores/debug/cf_definitions.rs`):

- `debug_certificates`

Migration bookkeeping also uses a dedicated migration column family.

## Migrations, backups, and safety

- Migration logic lives under `crates/agglayer-storage/src/storage/migration/`
  and includes checks for unexpected/default column-family content.
- Storage protobuf schemas under `proto/agglayer/storage/v0/`
  define compatibility boundaries for stored structures.
- Backups are managed via storage backup configuration
  and CLI backup commands.

Backups are requested by the write paths themselves,
so a restored database stays usable without operator action.
The state and pending DBs are backed up together when:

- A certificate is accepted as pending,
  which is when its header is inserted with the `Pending` status.
  The acceptance path writes the certificate body to the pending DB
  before inserting the header, so the snapshot contains both.
  This backup is what keeps a submitted but unprocessed certificate
  recoverable, since nothing outside the live databases references it
  until the orchestrator picks it up.
- A certificate is proven.
  Settlement is submitted from a spawned task shortly after,
  so this is the last write still ordered ahead of the certificate reaching L1.
  Its generated proof, which lives in the pending DB, is already persisted.
- A settlement tx hash is recorded on or removed from a certificate header.
- A local network state is written, which happens on settlement.

An epoch DB is backed up separately when that epoch is packed.
Requests never block the write that triggered them,
and travel on two separate queues so state requests cannot crowd out epoch requests:

- State+pending requests coalesce into a single queue slot.
  Extra requests are dropped, which is safe because a backup snapshots
  the databases when it runs, not when it is requested,
  so the queued backup also covers the write that got its request dropped.
- Epoch requests are queued unbounded and never dropped:
  an epoch is packed exactly once,
  so a dropped request would mean that epoch is never backed up.

On shutdown, the backup engine drains both queues before exiting,
so requests that were already queued still produce backups.

Request volume, queue wait and backup duration are exported as metrics;
see [Observability](./observability.md).

When changing storage schemas or keys:

1. Define the migration path up front.
2. Keep reads backward-compatible where possible.
3. Add tests covering upgrade and rollback behavior.

## Network info backfill

`network_info_cf` caches each network's latest certificate pointers, its network type, and its latest settled claim.
It is the runtime source of those pointers; see [Reader cutover](#reader-cutover).
The legacy latest-certificate indexes hold the same pointers:
`latest_settled_certificate_per_network_cf` in the state DB,
and the latest pending and proven indexes in the pending DB.
The writers keep both up to date for an operational bake period,
after which a schema migration can drop the legacy indexes.
Submission
and explicit pending/proven overrides write both representations through the [shared certificate updater][certificate-updater].
The state store serializes normal submissions through the disabled-network check,
the height check and both database writes.
One storage-owned submission mutex covers this short sequence across networks;
L1 requests, initial replacement validation, debug writes, and orchestrator notifications run outside it.
The existing height check remains inside the pending write.
Disabling a network sets its flag under the same mutex.
While the flag is set, no normal submission for that network can become pending.
Admin certificate repairs bypass the submission mutex and require exclusive operational access.
Proof completion uses the sequential network task and a storage async adapter,
without a submission lock.
Changing an arbitrary header's status to `Proven` does not advance the proven pointer.
Settlement also writes the network type; pending and proven writes leave it untouched.

Submission reuses the pending store's height check and rejects changes to settled certificates.
Persisted header identity and proof-completion inputs are trusted.
It uses the existing insertion order: legacy pending pointer, certificate body, then header
and cached pending pointer together in one state DB batch.
That batch creates a missing header or preserves its metadata while updating its status.
The state store requests any submission backup after the batch succeeds.
The legacy pending pointer lands before the body and the header;
only the legacy writer's own height check reads it.
Explicit overrides retain the ability to move a pointer backwards.
Admin force-push uses the same submission updater,
including initial header creation for a certificate that has no header yet.
Status, error, height, epoch, index, and local exit root remain certificate-header facts.
Only pending height/id and proven id are written to their respective cache rows.

The state and pending databases cannot share a transaction.
Explicit pointer overrides write the cache before the legacy pointer.
Success means all writes for the requested operation completed.
The updater returns database errors immediately as `eyre::Error` with write-stage context.
It does not retry, roll back, or repair a partial publication on a later write.
A failure between writes can leave the legacy and cached pointers out of sync;
operators must repair that state before relying on it.
Crash recovery between consecutive writes is outside this writer's scope.
On proof completion, the network task logs a publication error and continues processing.
Normal RPC submission retains its original one-time certificate replacement validation,
including settlement jobs and L1 receipts.
It does not revalidate the storage snapshot after L1/signature validation;
concurrent same-height requests retain the preexisting replacement race.
Admin force-push bypasses normal replacement validation but still refuses changes to settled certificates.
The standalone header-insertion helper is available only to tests and fixtures.

`getNetworkInfo` determines network existence from the cache alone:
a network with any cached row is known, in the same snapshot that serves its fields.
Legacy pointers skipped as junk by backfill do not make a network known.
A missing network type does not make a pending-only or proven-only network unknown.
Cache read failures propagate as errors, including a cached pointer without its header.
Unknown networks retain the existing JSON-RPC error conversion and gRPC `NotFound` mapping.

[certificate-updater]: ../../../crates/agglayer-storage/src/stores/certificate_updater.rs

A settled row's claim is complete by construction.
A settled row without a claim row means that no imported bridge exit
was settled through that certificate.
No completion flag records this.

### Reader cutover

Every runtime reader of a latest certificate pointer uses `network_info_cf`:
the `getNetworkInfo`, latest-known, latest-pending, and latest-settled certificate header requests,
the orchestrator's startup discovery of networks with a proven certificate
and each network task's settled height,
and the native network metrics at startup and after an admin pending override.
None of them reads the legacy indexes, and nothing at runtime compares the two or repairs one from the other.
Active-network discovery is a test and benchmark helper on the concrete state store;
it lists the networks with a settled row.
The backfill migration is the only remaining reader of the legacy indexes,
besides tests and the legacy pending writer's own height check.

A per-network read takes one database snapshot,
reads the network's rows in one multi-get,
and reads the headers of the certificates its pointers name in one more.
Certificate-owned facts come from those headers:
height, epoch, index, status, and error, and the settled local exit root.
The cached pending height is not authoritative.
A cached pointer whose header is missing is inconsistent storage and fails the read:
the writers publish a pointer with or after its header,
and the backfill skips a legacy pending or proven pointer without one and fails on a settled one.
A read resolves only the stages it serves, so only their pointers can fail it:
`getNetworkInfo` reads the pending and settled headers,
the latest-pending and latest-settled requests read their own stage,
the latest-known request reads all three,
the network task reads the settled header,
and the metric refresh after an admin pending override reads the pending header.
A cached pending pointer whose header has settled since is not served as pending.

Bulk reads scan the whole column once, deduplicate networks by id,
and join each network's pointers with their headers from the same snapshot.
They are O(number of networks), not O(1).
They fail on the first undecodable pointer row,
which is a column this binary cannot read rather than one network's problem.
A network with a pointer whose header is missing, of any stage, is left out with an error log,
so that one network's inconsistent storage does not keep the others from starting:
its metrics are not seeded and its network task is not spawned at startup.
The reads that serve the dangling stage keep failing.
A later certificate submission spawns the task, which reads only the settled pointer,
and the writers publish the network's gauges again;
a rewritten pending or proven pointer heals its stage,
while a dangling settled pointer keeps failing until the data is fixed offline
or the state and pending backups are restored as a pair, as after a failed backfill.
The scan lists every network with any row it knows, so a pending-only or proven-only network is found,
and only interprets the pointer rows' values.
A row kind this binary does not know, which a newer binary may have written, is skipped with a warning.

The legacy reads remain on the concrete stores only,
not on the store traits that the RPC, orchestrator, and metrics are generic over,
so a new call site cannot pick them up by accident.

The legacy pending writer still resets the pending error series,
and the admin pending override refreshes it from the cache afterwards.
Gauge and cache consistency under concurrent admin overrides of one network
is not covered while both writers exist;
the legacy index removal tracked in [agglayer/issues#273](https://github.com/agglayer/issues/issues/273)
moves the metric updates onto the cache publication and restores that coverage.

### Settlement writer

The sequential network task is the sole runtime owner of its network's settled pointer,
settled row, network type, and settled claim.
Fresh certification and recovery publish through the same path,
and the task awaits the write before it processes the next certificate.
The certificate task carries the new pessimistic root to the network task,
decoded from the public values of the stored proof, the ones settlement submits to L1:
after fresh certification, and when a certificate that already has a settlement job
is resumed after a restart.
The network task reads the certificate's local exit root, type, and last imported bridge exit
once, when the certificate task starts, and takes the leaf count from the local state
it persists for that settlement.
It hands the state store one settlement input with all of that,
plus the height, epoch, and index of the legacy pointer;
the store derives nothing from the header, the live exit tree, or history.

One state DB batch writes the legacy settled pointer, the network type, the complete settled row
(certificate ID, local exit root, pessimistic root, leaf count), and the claim row
when the certificate carries a claim.
Every settlement writes every field of the settled row,
so a backfilled root is replaced rather than cleared or carried over.
A certificate without a claim leaves the claim row untouched,
with no read of the previous claim.
Pending and proven rows are not part of the batch, so their writers stay independent.
A failed batch publishes none of these changes, and the task fails as before.
Epoch assignment, local state, and header writes stay separate stages ahead of this batch,
in their existing order.

Only cancellation drops the task future while the blocking transition runs,
and cancellation shuts the orchestrator down rather than replacing the task,
so no second writer for the network starts while the detached transition finishes.
Admin repair requires exclusive operational access with that processing quiesced.
Nothing at runtime compares the cache with the legacy pointer or repairs preexisting divergence.

### Backfill migration step

The third state DB migration step fills `network_info_cf` from the legacy indexes,
exactly once.
It drops and recreates the column first,
because rows written before that step may lack the claim history behind them.
It reads everything before writing anything,
and it writes the whole backfill in one batch before the step is recorded.
A failure leaves the step unrecorded,
and the next start recreates the column and runs the whole backfill again.
After the step is recorded, nothing reads the legacy indexes to repair the column:
only the runtime writers update it.

The node opens the state DB, and so runs the step,
before the clock, settlement, the orchestrator, and the RPC servers start.
The first start opens the per-epoch databases of settled certificates:
each settled network's latest epoch, for its certificate and proof,
and one per certificate the claim scan reads,
which can take a while for a network whose latest claim is far back.
It also loads the nullifier tree of each settled network
whose latest certificate carries no claim.
The health endpoint is not bound yet while it runs,
so relax liveness and startup probes for the first start:
a probe that kills it makes every restart run the whole backfill again.
Opening a database that holds certificates without the pending database and the epoch store
panics in the migration step, so the step can never be recorded with an empty column by mistake.
The first open by a binary with this step logs a migration-framework warning
that it drops the existing column, even on a fresh database: this is expected.

For each network in the legacy indexes:

- A pending or proven pointer belongs to the network it is stored under;
  the network id repeated in a proven value is not trusted.
  A pointer whose header is missing, belongs to another network,
  or sits at another height is skipped with a warning.
- The settled row is rebuilt with its claim.
  The latest settled certificate's own claim is used when it has one.
  Otherwise a stored empty nullifier tree proves that no claim was ever settled,
  so no history is read.
  Otherwise, including when no tree is stored because the network last settled
  before local state was persisted, the settled history is scanned backwards,
  one epoch per certificate, until a certificate with an imported bridge exit.
- The network type comes from the latest settled certificate, read from its epoch:
  a network can change type, and only settlement shows a type L1 accepted.
  A network that never settled gets no type.
- The settled row always stores the settled certificate's local exit root.
  Its pessimistic root stays unset when the proof is gone
  or the current codec cannot decode it,
  and its leaf count stays unset when no exit tree is stored
  or the stored one already moved past the settled root.

The settled pointer and claim history are checked strictly.
A settled pointer whose header is missing or does not match,
a settled certificate without an epoch assignment, missing from its epoch, or replaced there,
a malformed nullifier tree, an unreadable epoch or local exit tree,
or a gap in the history the scan reads fails the migration,
and the node does not start.
The previous binary still opens the database after a failed backfill,
so redeploying it is the immediate recovery.
Then fix the data offline, or restore the state and pending backups as a pair,
and restart.

Once recorded, the step is not reversible.
A binary that declares fewer migration steps refuses to open the database,
so rolling back needs a pre-upgrade backup.
Backup rotation soon deletes the pre-upgrade backups,
so copy them aside before upgrading.
