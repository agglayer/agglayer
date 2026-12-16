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
- `metadata_cf`
- `local_exit_tree_per_network_cf`
- `balance_tree_per_network_cf`
- `nullifier_tree_per_network_cf`
- `network_info_cf`
- `disabled_networks_cf`

Pending DB (`stores/pending/cf_definitions.rs`):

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

## Network info

`network_info_cf` holds each network's latest certificate pointers, its network type,
and its latest settled claim.
It is the only place those pointers live, for readers and writers alike;
see [Reader cutover](#reader-cutover).
The legacy latest-certificate indexes that used to hold them are gone:
see [Legacy index removal](#legacy-index-removal).

Submission goes through one state store operation, for normal RPC submission and admin force-push alike.
It refuses a certificate whose header is settled,
and one below the height the network's pending pointer row records;
the same height is accepted and replaces the pending certificate.
Then it writes the certificate body to the pending DB,
and the header and the pending pointer together in one state DB batch.
That batch creates a missing header or preserves its metadata while updating its status.
The state store requests any submission backup after the batch succeeds.
Both refusals happen before anything is written.

The state store holds its metric mutation lock from those checks to the gauge updates.
That one lock serializes submissions across networks, so two of them cannot interleave
and the pending height cannot move backwards;
no separate submission mutex exists.
L1 requests, initial replacement validation, debug writes, and orchestrator notifications run outside it.
The height check reads the pointer row, not the header it names:
a pointer whose header is gone does not block the submission that replaces it.

The explicit pending and proven overrides each write one cache row.
They can move a pointer backwards, and they do not change any header status.
Admin operations require exclusive operational access.
Proof completion uses the sequential network task and a storage async adapter.
Changing an arbitrary header's status to `Proven` does not advance the proven pointer.
Settlement also writes the network type; pending and proven writes leave it untouched.

Persisted header identity and proof-completion inputs are trusted.
Status, error, height, epoch, index, and local exit root remain certificate-header facts.
Only pending height/id and proven id are written to their respective cache rows.

The state and pending databases cannot share a transaction.
Success means all writes for the requested operation completed.
Submission returns database errors immediately as `eyre::Error` with write-stage context.
It does not retry, roll back, or repair a partial publication on a later write:
a body whose state batch failed stays in the pending DB without a header.
Crash recovery between consecutive writes is outside this writer's scope.
On proof completion, the network task logs a publication error and continues processing.
Normal RPC submission retains its original one-time certificate replacement validation,
including settlement jobs and L1 receipts.
It does not revalidate the storage snapshot after L1/signature validation;
concurrent same-height requests retain the preexisting replacement race.
Admin force-push bypasses normal replacement validation but still refuses changes to settled certificates.
The standalone header-insertion helper is available only to tests and fixtures.

The native network metrics follow the same writes.
The state store updates the pending and proven height gauges and the pending error series
right after the batch that moves the pointer, under the same lock,
from the status of the header the pointer now names.
The proven gauge takes its height from the header, like the readers do.
A failed write leaves the gauges unchanged, and startup hydrates them from the cache.

`getNetworkInfo` determines network existence from the cache alone:
a network with any cached row is known, in the same snapshot that serves its fields.
A missing network type does not make a pending-only or proven-only network unknown.
Cache read failures propagate as errors, including a cached pointer without its header.
Unknown networks retain the existing JSON-RPC error conversion and gRPC `NotFound` mapping.

A settled row's claim is complete by construction.
A settled row without a claim row means that no imported bridge exit
was settled through that certificate.
No completion flag records this.

### Reader cutover

Every runtime reader of a latest certificate pointer uses `network_info_cf`:
the `getNetworkInfo`, latest-known, latest-pending, and latest-settled certificate header requests,
the orchestrator's startup discovery of networks with a proven certificate
and each network task's settled height,
and the native network metrics at startup.
Active-network discovery is a test and benchmark helper on the concrete state store;
it lists the networks with a settled row.

A per-network read takes one database snapshot,
reads the network's rows in one multi-get,
and reads the headers of the certificates its pointers name in one more.
Certificate-owned facts come from those headers:
height, epoch, index, status, and error, and the settled local exit root.
The cached pending height is not authoritative for readers;
only the submission height check uses it.
A cached pointer whose header is missing is inconsistent storage and fails the read:
the writers publish a pointer with or after its header.
A read resolves only the stages it serves, so only their pointers can fail it:
`getNetworkInfo` reads the pending and settled headers,
the latest-pending and latest-settled requests read their own stage,
the latest-known request reads all three,
and the network task reads the settled header.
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
or the state and pending backups are restored as a pair.
The scan lists every network with any row it knows, so a pending-only or proven-only network is found,
and only interprets the pointer rows' values.
A row kind this binary does not know, which a newer binary may have written, is skipped with a warning.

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
It hands the state store one settlement input with all of that, plus the height for the height gauge;
the store derives nothing from the header, the live exit tree, or history.

One state DB batch writes the network type, the complete settled row
(certificate ID, local exit root, pessimistic root, leaf count), and the claim row
when the certificate carries a claim.
Every settlement writes every field of the settled row,
so a root backfilled by an earlier release is replaced rather than cleared or carried over.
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

### Legacy index removal

The pointers used to live in three legacy indexes:
`latest_settled_certificate_per_network_cf` in the state DB,
and `latest_pending_certificate_per_network_cf` and `latest_proven_certificate_per_network_cf`
in the pending DB.
The fourth state DB migration step and the second pending DB migration step drop them.
`certificate_per_network_cf`, the `(network, height)` history index, is not one of them and stays.

Nothing reads those indexes any more, so the two databases are opened and migrated independently.
The node opens the state DB first, so that a state DB it refuses (see the next section)
leaves the pending indexes in place.
A step is recorded only once it has finished, and a drop tolerates a column family that is already gone:
if the node stops in the middle of a drop, the next start finishes it.

Rollback: once a drop step is recorded,
a binary that declares fewer migration steps refuses to open the database.
An interrupted drop may already have removed an index before its step is recorded,
so rolling the binary back is not safe at that point either.
The only way back is to restore the state and pending backups taken before the upgrade, as a pair,
together with the epoch databases of that moment.
Backup rotation soon deletes the pre-upgrade backups, so copy them aside before upgrading.

### Network info migration step

The third state DB migration step creates `network_info_cf`.
Releases that still had the legacy indexes, starting with 0.6.4-rc.1,
also filled the column from them in that step, exactly once.
Every environment has run that backfill, so its code is gone:
after the step is recorded, only the runtime writers update the column.

A state DB that holds certificates and has not recorded that step cannot be filled by this version.
Starting on it with an empty column would report every network as having no certificate,
so the step fails instead and the node does not start.
This happens with a state DB, or a state backup, last written by a release older than 0.6.4-rc.1.
Neither database has been changed at that point:
start the storage once with a release that has the backfill, then upgrade again.
A state DB without any certificate has nothing to fill and opens normally.
