use std::{
    collections::{BTreeMap, BTreeSet, HashMap, VecDeque},
    path::Path,
    sync::{Arc, Mutex},
    time::SystemTime,
};

use agglayer_tries::{node::Node, smt::Smt};
use agglayer_types::{
    primitives::Digest, Certificate, CertificateHeader, CertificateId, CertificateIndex,
    CertificateStatus, EpochNumber, Height, LocalNetworkStateData, NetworkId, SettlementJobId,
    SettlementTxHash,
};
use pessimistic_proof::{
    local_balance_tree::LOCAL_BALANCE_TREE_DEPTH, nullifier_tree::NULLIFIER_TREE_DEPTH,
    unified_bridge::LocalExitTree,
};
use rocksdb::WriteBatch;
use tracing::{info, instrument, warn};

use self::LET::LocalExitTreePerNetworkColumn;
use super::{EpochStoreReader, MetadataReader, MetadataWriter, StateReader, StateWriter};
use crate::{
    backup::BackupClient,
    columns::{
        balance_tree_per_network::BalanceTreePerNetworkColumn,
        certificate_header::CertificateHeaderColumn,
        certificate_per_network::{self, CertificatePerNetworkColumn},
        latest_settled_certificate_per_network::{
            LatestSettledCertificatePerNetworkColumn, SettledCertificate,
        },
        local_exit_tree_per_network as LET,
        metadata::MetadataColumn,
        network_info::NetworkInfoColumn,
        nullifier_tree_per_network::NullifierTreePerNetworkColumn,
        settlement_job_id_per_certificate_id::SettlementJobIdPerCertificateIdColumn,
    },
    error::Error,
    network_metrics::NetworkStage,
    schema::ColumnSchema,
    storage::{DBMigrationErrorDetails, DB},
    stores::interfaces::writer::{
        NetworkSettlement, UpdateEvenIfAlreadyPresent, UpdateStatusToCandidate,
    },
    types::{MetadataKey, MetadataValue, SmtKey, SmtKeyType, SmtValue},
    NetworkMetrics,
};

pub(crate) mod cf_definitions;
mod network_info;
mod settlement;
#[cfg(any(test, feature = "testutils"))]
mod testutils;

#[cfg(test)]
mod tests;

/// A logical store for the state.
pub struct StateStore {
    db: Arc<DB>,
    backup_client: BackupClient,
    settlement_write_locks: Mutex<HashMap<SettlementJobId, Arc<Mutex<()>>>>,
    network_metrics: NetworkMetrics,
    submission: parking_lot::Mutex<()>,
}

impl StateStore {
    /// Open the state database, migrating it if needed.
    ///
    /// The V3 migration step fills the network info column from the latest
    /// certificate indexes, which needs the pending database and a read-only
    /// epoch store. Without them, that step panics on a database holding
    /// certificates: recording it with an empty column could never be
    /// repaired. A database created empty, or one already migrated, opens
    /// fine without them. A failed backfill fails the open and leaves the
    /// step unrecorded.
    pub fn init_db(
        path: &Path,
        sources: Option<(&DB, &dyn EpochStoreReader)>,
    ) -> Result<DB, crate::storage::DBOpenError> {
        // V0 is the eight-CF schema that pre-dates `disabled_networks_cf`
        // and the settlement family. Legacy production snapshots still
        // have only those CFs; running the current binary against them
        // would fail the migration framework's schema gate without this
        // path. Each `ensure_cfs` call is a recorded migration step, so new
        // catch-up CFs must be added in a new step instead of changing an
        // already-recorded target list.
        //
        // The V3 `add_cfs` step drops the network info CF, creates it again,
        // and backfills it, exactly once: it is recorded only after the whole
        // backfill is written, and a rerun starts again from an empty column.
        // The record stores step numbers only, so a step released before this
        // one lands must go ahead of it; otherwise databases migrated by that
        // release would skip the backfill and later run it again.
        DB::builder(path, cf_definitions::STATE_DB_V0)?
            .ensure_cfs(cf_definitions::STATE_DB_V1_ADDED_CFS)?
            .ensure_cfs(cf_definitions::STATE_DB_V2_ADDED_CFS)?
            .add_cfs(cf_definitions::STATE_DB_V3_RESET_CFS, |access| {
                let rows = match sources {
                    Some((pending, epochs)) => {
                        Self::network_info_backfill(access.db(), pending, epochs)
                            .map_err(|error| DBMigrationErrorDetails::Custom(error.into()))?
                    }
                    None => {
                        assert!(
                            access
                                .db()
                                .keys::<CertificateHeaderColumn>()?
                                .next()
                                .is_none(),
                            "the state database holds certificates, so migrating it needs the \
                             pending and epoch stores to backfill network info"
                        );
                        Vec::new()
                    }
                };
                access
                    .put_all::<NetworkInfoColumn>(rows.iter().map(|(key, value)| (key, value)))?;
                info!(rows = rows.len(), "Recreated the network info column");
                Ok(())
            })?
            .finalize(cf_definitions::STATE_DB)
    }

    pub fn new(db: Arc<DB>, backup_client: BackupClient) -> Self {
        Self::new_with_metrics(db, backup_client, NetworkMetrics::unregistered())
    }

    pub fn new_with_metrics(
        db: Arc<DB>,
        backup_client: BackupClient,
        network_metrics: NetworkMetrics,
    ) -> Self {
        Self {
            db,
            backup_client,
            settlement_write_locks: Mutex::new(HashMap::new()),
            submission: Default::default(),
            network_metrics,
        }
    }

    /// Open the state store without the network info backfill sources, like
    /// [`Self::init_db`] without them.
    pub fn new_with_path(
        path: &Path,
        backup_client: BackupClient,
    ) -> Result<Self, crate::storage::DBOpenError> {
        Ok(Self::new(
            Arc::new(Self::init_db(path, None)?),
            backup_client,
        ))
    }

    /// Open the state store without the network info backfill sources, like
    /// [`Self::init_db`] without them.
    pub fn new_with_path_and_metrics(
        path: &Path,
        backup_client: BackupClient,
        network_metrics: NetworkMetrics,
    ) -> Result<Self, crate::storage::DBOpenError> {
        Ok(Self::new_with_metrics(
            Arc::new(Self::init_db(path, None)?),
            backup_client,
            network_metrics,
        ))
    }
}

impl StateStore {
    fn certificate_header(
        certificate: &Certificate,
        status: CertificateStatus,
    ) -> CertificateHeader {
        CertificateHeader {
            certificate_id: certificate.hash(),
            network_id: certificate.network_id,
            height: certificate.height,
            epoch_number: None,
            certificate_index: None,
            prev_local_exit_root: certificate.prev_local_exit_root,
            new_local_exit_root: certificate.new_local_exit_root,
            status,
            metadata: certificate.metadata,
            settlement_tx_hash: None,
        }
    }

    fn stage_pending_certificate_pointer(
        &self,
        network_id: NetworkId,
        height: Height,
        certificate_id: CertificateId,
        batch: &mut WriteBatch,
    ) -> Result<(), Error> {
        use crate::types::network_info::v0::{
            network_info_value::Value, LatestPendingCertificateHeight, LatestPendingCertificateId,
            LatestPendingCertificateInfo,
        };
        self.stage_network_info(
            network_id,
            Value::LatestPendingCertificateInfo(LatestPendingCertificateInfo {
                height: Some(LatestPendingCertificateHeight {
                    height: height.as_u64(),
                }),
                id: Some(LatestPendingCertificateId {
                    id: certificate_id.as_digest().as_slice().to_vec().into(),
                }),
            }),
            batch,
        )
    }
}

impl StateWriter for StateStore {
    fn submit_pending_certificate<P: super::PendingCertificateWriter>(
        &self,
        pending: &P,
        certificate: &Certificate,
    ) -> eyre::Result<()> {
        let _submission = self.submission.lock();
        let network_id = certificate.network_id;
        if self.is_network_disabled(&network_id)? {
            return Err(Error::NetworkDisabled { network_id }.into());
        }
        super::certificate_updater::submit(pending, self, certificate, &CertificateStatus::Pending)
    }

    fn publish_pending_certificate(
        &self,
        certificate: &Certificate,
        status: &CertificateStatus,
    ) -> Result<(), Error> {
        let id = certificate.hash();
        let network_id = certificate.network_id;
        let mut metrics = self.network_metrics.mutation();
        let stored = self.db.get::<CertificateHeaderColumn>(&id)?;
        let created = stored.is_none();
        let mut header =
            stored.unwrap_or_else(|| Self::certificate_header(certificate, status.clone()));
        header.status = status.clone();
        let mut batch = WriteBatch::default();
        self.db
            .multi_insert_batch::<CertificateHeaderColumn>([(&id, &header)], &mut batch)?;
        if *status == CertificateStatus::Settled {
            self.db.multi_insert_batch::<CertificatePerNetworkColumn>(
                [(
                    &certificate_per_network::Key {
                        network_id: network_id.to_u32(),
                        height: certificate.height,
                    },
                    &id,
                )],
                &mut batch,
            )?;
        }
        self.stage_pending_certificate_pointer(network_id, certificate.height, id, &mut batch)?;
        self.db.write_batch(batch)?;
        metrics.header_written(network_id, id, &header.status);
        if created
            || matches!(
                status,
                CertificateStatus::Pending | CertificateStatus::Proven
            )
        {
            self.request_backup();
        }
        Ok(())
    }

    fn set_latest_pending_certificate_pointer(
        &self,
        network_id: NetworkId,
        height: Height,
        certificate_id: CertificateId,
    ) -> Result<(), Error> {
        let mut batch = WriteBatch::default();
        self.stage_pending_certificate_pointer(network_id, height, certificate_id, &mut batch)?;
        Ok(self.db.write_batch(batch)?)
    }

    fn set_latest_proven_certificate_pointer(
        &self,
        network_id: NetworkId,
        certificate_id: CertificateId,
    ) -> Result<(), Error> {
        use crate::types::network_info::v0::{
            network_info_value::Value, LatestProvenCertificateInfo,
        };
        let mut batch = WriteBatch::default();
        self.stage_network_info(
            network_id,
            Value::LatestProvenCertificateInfo(LatestProvenCertificateInfo {
                id: certificate_id.as_digest().as_slice().to_vec().into(),
            }),
            &mut batch,
        )?;
        Ok(self.db.write_batch(batch)?)
    }

    fn disable_network(
        &self,
        network_id: &NetworkId,
        disabled_by: agglayer_types::network_info::DisabledBy,
    ) -> Result<(), Error> {
        // Hold the same lock as `submit_pending_certificate`, so disabling
        // cannot land between its flag check and its pending writes.
        let _submission = self.submission.lock();
        Ok(self
            .db
            .put::<crate::columns::disabled_networks::DisabledNetworksColumn>(
                network_id,
                &crate::types::network_info::v0::DisabledNetwork {
                    disabled_at: Some(SystemTime::now().into()),
                    disabled_by: disabled_by as i32,
                },
            )?)
    }

    fn enable_network(&self, network_id: &NetworkId) -> Result<(), Error> {
        Ok(self
            .db
            .delete::<crate::columns::disabled_networks::DisabledNetworksColumn>(network_id)?)
    }

    #[instrument(skip(self))]
    fn update_settlement_tx_hash(
        &self,
        certificate_id: &CertificateId,
        tx_hash: SettlementTxHash,
        force: UpdateEvenIfAlreadyPresent,
        set_status: UpdateStatusToCandidate,
    ) -> Result<(), Error> {
        // TODO: make lockguard for certificate_id
        let mut metrics = self.network_metrics.mutation();
        let certificate_header = self.db.get::<CertificateHeaderColumn>(certificate_id)?;

        if let Some(mut certificate_header) = certificate_header {
            if certificate_header.settlement_tx_hash.is_some()
                && force != UpdateEvenIfAlreadyPresent::Yes
            {
                return Err(Error::UnprocessedAction(
                    "Tried to update settlement tx hash for a certificate that already has a \
                     settlement tx hash"
                        .to_string(),
                ));
            }

            if certificate_header.status == CertificateStatus::Settled {
                return Err(Error::UnprocessedAction(
                    "Tried to update settlement tx hash for a certificate that is already settled"
                        .to_string(),
                ));
            }

            certificate_header.settlement_tx_hash = Some(tx_hash);
            if set_status == UpdateStatusToCandidate::Yes {
                certificate_header.status = CertificateStatus::Candidate;
            }

            self.db
                .put::<CertificateHeaderColumn>(certificate_id, &certificate_header)?;
            metrics.header_written(
                certificate_header.network_id,
                *certificate_id,
                &certificate_header.status,
            );

            self.request_backup();
        } else {
            info!(
                "Certificate header not found for certificate_id: {}",
                certificate_id
            )
        }

        Ok(())
    }

    #[instrument(skip(self))]
    fn remove_settlement_tx_hash(&self, certificate_id: &CertificateId) -> Result<(), Error> {
        // TODO: make lockguard for certificate_id
        let mut metrics = self.network_metrics.mutation();
        let certificate_header = self.db.get::<CertificateHeaderColumn>(certificate_id)?;

        if let Some(mut certificate_header) = certificate_header {
            if certificate_header.settlement_tx_hash.is_none() {
                return Err(Error::UnprocessedAction(
                    "Tried to remove settlement tx hash for a certificate that does not have a \
                     settlement tx hash"
                        .to_string(),
                ));
            }

            if certificate_header.status == CertificateStatus::Settled {
                return Err(Error::UnprocessedAction(
                    "Tried to remove settlement tx hash for a certificate that is already settled"
                        .to_string(),
                ));
            }

            certificate_header.settlement_tx_hash = None;

            self.db
                .put::<CertificateHeaderColumn>(certificate_id, &certificate_header)?;
            metrics.header_written(
                certificate_header.network_id,
                *certificate_id,
                &certificate_header.status,
            );

            self.request_backup();
        } else {
            info!(
                "Certificate header not found for certificate_id: {}",
                certificate_id
            )
        }

        Ok(())
    }

    fn assign_certificate_to_epoch(
        &self,
        certificate_id: &CertificateId,
        epoch_number: &EpochNumber,
        certificate_index: &CertificateIndex,
    ) -> Result<(), Error> {
        // TODO: make lockguard for certificate_id
        let mut metrics = self.network_metrics.mutation();
        let certificate_header = self.db.get::<CertificateHeaderColumn>(certificate_id)?;

        if let Some(mut certificate_header) = certificate_header {
            if certificate_header.epoch_number.is_some()
                || certificate_header.certificate_index.is_some()
            {
                return Err(Error::UnprocessedAction(
                    "Tried to assign a certificate to an epoch that is already assigned"
                        .to_string(),
                ));
            }

            certificate_header.status = CertificateStatus::Settled;
            certificate_header.epoch_number = Some(*epoch_number);
            certificate_header.certificate_index = Some(*certificate_index);

            self.db
                .put::<CertificateHeaderColumn>(certificate_id, &certificate_header)?;
            metrics.header_written(
                certificate_header.network_id,
                *certificate_id,
                &certificate_header.status,
            );
        }

        Ok(())
    }

    #[instrument(skip(self))]
    fn update_certificate_header_status(
        &self,
        certificate_id: &CertificateId,
        status: &CertificateStatus,
    ) -> Result<(), Error> {
        // TODO: make lockguard for certificate_id
        let mut metrics = self.network_metrics.mutation();
        let certificate_header = self.db.get::<CertificateHeaderColumn>(certificate_id)?;

        if let Some(mut certificate_header) = certificate_header {
            certificate_header.status = status.clone();
            self.db
                .put::<CertificateHeaderColumn>(certificate_id, &certificate_header)?;
            metrics.header_written(
                certificate_header.network_id,
                *certificate_id,
                &certificate_header.status,
            );

            if let CertificateStatus::Settled = status {
                self.db.put::<CertificatePerNetworkColumn>(
                    &certificate_per_network::Key {
                        network_id: certificate_header.network_id.to_u32(),
                        height: certificate_header.height,
                    },
                    &certificate_header.certificate_id,
                )?;
            }

            // A `Proven` certificate is submitted to L1 from a spawned task
            // shortly after, so this is the last status write still
            // ordered ahead of the settlement tx. Its proof is
            // already persisted by now.
            if let CertificateStatus::Proven = status {
                self.request_backup();
            }
        }

        Ok(())
    }

    fn set_latest_settled_certificate_for_network(
        &self,
        network_id: &NetworkId,
        settlement: &NetworkSettlement,
    ) -> Result<(), Error> {
        use crate::types::network_info::v0::{
            network_info_value::Value, NetworkType as ProtoNetworkType,
        };
        let prometheus_height = NetworkMetrics::prometheus_height(settlement.height);
        let mut metrics = self.network_metrics.mutation();

        let mut batch = WriteBatch::default();

        let cursor = SettledCertificate(
            settlement.certificate_id,
            settlement.height,
            settlement.epoch_number,
            settlement.certificate_index,
        );
        self.db
            .multi_insert_batch::<LatestSettledCertificatePerNetworkColumn>(
                [(network_id, &cursor)],
                &mut batch,
            )?;

        // The type follows settlement: the first settled certificate of a new
        // type switches it.
        let network_type = ProtoNetworkType::from(settlement.network_type.clone());
        self.stage_network_info(
            *network_id,
            Value::NetworkType(network_type as i32),
            &mut batch,
        )?;

        // Every field comes from this settlement, so a backfilled root is
        // replaced rather than cleared or carried over.
        self.stage_network_info(
            *network_id,
            Self::settled_certificate_value(
                settlement.certificate_id,
                settlement.new_local_exit_root,
                Some(settlement.new_pp_root),
                Some(settlement.settled_let_leaf_count),
            ),
            &mut batch,
        )?;

        // A certificate without an imported bridge exit leaves the stored claim
        // in place: it is still the latest one settled.
        if let Some(claim) = &settlement.settled_claim {
            self.stage_network_info(*network_id, Self::settled_claim_value(claim), &mut batch)?;
        }

        self.db.write_batch(batch)?;
        metrics.height_written(*network_id, NetworkStage::Settled, prometheus_height);

        Ok(())
    }

    fn write_local_network_state(
        &self,
        network_id: &NetworkId,
        new_state: &LocalNetworkStateData,
        new_leaves: &[Digest],
    ) -> Result<(), Error> {
        let network_id: u32 = (*network_id).into();

        let mut atomic_batch = WriteBatch::default();
        // Store the LET
        {
            let new_leaf_count = new_state.exit_tree.leaf_count();
            let start_leaf_count = new_leaf_count - new_leaves.len() as u32;

            if let Some(stored_exit_tree) = Self::read_local_exit_tree(&self.db, network_id.into())?
            {
                if stored_exit_tree.leaf_count() != start_leaf_count {
                    return Err(Error::InconsistentState {
                        network_id: network_id.into(),
                    });
                }
            }

            // Collect the exit tree writes
            let exit_tree_writes = {
                let mut writes = BTreeMap::new();

                // Write new leaf count
                writes.insert(
                    LET::Key {
                        network_id,
                        key_type: LET::KeyType::LeafCount,
                    },
                    LET::Value::LeafCount(new_leaf_count),
                );

                // Write new leaves
                (start_leaf_count..new_leaf_count)
                    .zip(new_leaves.iter())
                    .for_each(|(index, leaf)| {
                        writes.insert(
                            LET::Key {
                                network_id,
                                key_type: LET::KeyType::Leaf(index),
                            },
                            LET::Value::Leaf(*leaf.as_bytes()),
                        );
                    });

                // Write frontier
                (0..32).for_each(|layer| {
                    writes.insert(
                        LET::Key {
                            network_id,
                            key_type: LET::KeyType::Frontier(layer),
                        },
                        LET::Value::Frontier(*new_state.exit_tree.frontier()[layer as usize]),
                    );
                });

                writes
            };

            self.db
                .multi_insert_batch::<LocalExitTreePerNetworkColumn>(
                    exit_tree_writes.iter(),
                    &mut atomic_batch,
                )?;
        }

        // Collect the balance tree writes
        self.write_smt::<BalanceTreePerNetworkColumn, LOCAL_BALANCE_TREE_DEPTH>(
            network_id,
            &new_state.balance_tree,
            &mut atomic_batch,
        )?;

        // Collect nullifier tree writes
        self.write_smt::<NullifierTreePerNetworkColumn, NULLIFIER_TREE_DEPTH>(
            network_id,
            &new_state.nullifier_tree,
            &mut atomic_batch,
        )?;

        // Atomic write across the 3 cfs
        self.db.write_batch(atomic_batch)?;

        self.request_backup();

        Ok(())
    }
}

impl StateStore {
    /// Requests a best-effort backup of the state and pending databases.
    fn request_backup(&self) {
        if let Err(error) = self.backup_client.backup_state() {
            // A full queue coalesces silently, so the queue is closed:
            // the shutdown drain, or a dead engine.
            warn!("Unable to trigger backup for the state database: {}", error);
        }
    }

    fn write_smt<C, const DEPTH: usize>(
        &self,
        network_id: u32,
        smt: &Smt<DEPTH>,
        batch: &mut WriteBatch,
    ) -> Result<(), Error>
    where
        C: ColumnSchema<Key = SmtKey, Value = SmtValue>,
    {
        let mut kv = BTreeMap::new();
        smt.tree.iter().for_each(|(&node_hash, node)| {
            // Write the node
            kv.insert(
                SmtKey {
                    network_id,
                    key_type: if node_hash == smt.root {
                        SmtKeyType::Root
                    } else {
                        SmtKeyType::Node(node_hash)
                    },
                },
                SmtValue::Node(node.left, node.right),
            );

            // Write the children as leaves if they are
            [node.left, node.right]
                .iter()
                .filter(|&maybe_leaf| !smt.tree.contains_key(maybe_leaf))
                .for_each(|&leaf| {
                    kv.insert(
                        SmtKey {
                            network_id,
                            key_type: SmtKeyType::Node(leaf),
                        },
                        SmtValue::Leaf(leaf),
                    );
                });
        });

        self.db.multi_insert_batch::<C>(&kv, batch)?;

        Ok(())
    }

    fn read_local_exit_tree(
        db: &DB,
        network_id: NetworkId,
    ) -> Result<Option<LocalExitTree>, Error> {
        let leaf_count = if let Some(leaf_count_value) =
            db.get::<LocalExitTreePerNetworkColumn>(&LET::Key {
                network_id: network_id.into(),
                key_type: LET::KeyType::LeafCount,
            })? {
            match leaf_count_value {
                LET::Value::LeafCount(leaf_count) => leaf_count,
                _ => return Err(Error::InconsistentFrontier),
            }
        } else {
            return Ok(None);
        };

        let retrieved_frontier: Vec<_> = db
            .multi_get::<LocalExitTreePerNetworkColumn>((0..32).map(|layer| LET::Key {
                network_id: network_id.into(),
                key_type: LET::KeyType::Frontier(layer),
            }))?
            .iter()
            .map(|v| match v {
                Some(LET::Value::Frontier(hash)) => Ok(*hash),
                _ => Err(Error::InconsistentFrontier),
            })
            .collect::<Result<_, _>>()?;

        let mut frontier = [[0u8; 32].into(); 32];
        for (i, l) in retrieved_frontier.iter().enumerate() {
            frontier[i] = Digest(*l);
        }

        Ok(Some(LocalExitTree::from_parts(leaf_count, frontier)))
    }

    fn read_smt<C, const DEPTH: usize>(
        db: &DB,
        network_id: NetworkId,
    ) -> Result<Option<Smt<DEPTH>>, Error>
    where
        C: ColumnSchema<Key = SmtKey, Value = SmtValue>,
    {
        let root_node: Node = if let Some(root_node_value) = db.get::<C>(&SmtKey {
            network_id: network_id.into(),
            key_type: SmtKeyType::Root,
        })? {
            match root_node_value {
                SmtValue::Node(left, right) => Node {
                    left: Digest(*left.as_bytes()),
                    right: Digest(*right.as_bytes()),
                },
                _ => return Err(Error::WrongValueType),
            }
        } else {
            return Ok(None);
        };

        let mut keys = VecDeque::new();
        keys.push_back(SmtKeyType::Node(root_node.left));
        keys.push_back(SmtKeyType::Node(root_node.right));

        let mut nodes: Vec<Node> = Vec::new();
        nodes.push(root_node);

        let mut queued = BTreeSet::new();
        while let Some(key) = keys.pop_front() {
            let value = db
                .get::<C>(&SmtKey {
                    network_id: network_id.into(),
                    key_type: key.clone(),
                })?
                .ok_or(Error::SmtNodeNotFound)?;

            match value {
                SmtValue::Node(left, right) => {
                    nodes.push(Node {
                        left: Digest(*left.as_bytes()),
                        right: Digest(*right.as_bytes()),
                    });
                    if queued.insert(left) {
                        keys.push_back(SmtKeyType::Node(left));
                    }
                    if queued.insert(right) {
                        keys.push_back(SmtKeyType::Node(right));
                    }
                }
                SmtValue::Leaf(_) => {} // nothing to do
            }
        }

        Ok(Some(Smt::<DEPTH>::new_with_nodes(
            root_node.hash(),
            nodes.as_slice(),
        )))
    }
}

impl StateReader for StateStore {
    fn get_disabled_networks(&self) -> Result<Vec<NetworkId>, Error> {
        Ok(self
            .db
            .keys::<crate::columns::disabled_networks::DisabledNetworksColumn>()?
            .filter_map(|v| v.ok())
            .collect())
    }

    fn get_certificate_header(
        &self,
        certificate_id: &CertificateId,
    ) -> Result<Option<CertificateHeader>, Error> {
        Ok(self.db.get::<CertificateHeaderColumn>(certificate_id)?)
    }

    fn get_certificate_settlement_job_id(
        &self,
        certificate_id: &CertificateId,
    ) -> Result<Option<SettlementJobId>, Error> {
        Ok(self
            .db
            .get::<SettlementJobIdPerCertificateIdColumn>(certificate_id)?)
    }

    fn get_certificate_header_by_cursor(
        &self,
        network_id: NetworkId,
        height: Height,
    ) -> Result<Option<CertificateHeader>, Error> {
        self.db
            .get::<CertificatePerNetworkColumn>(&certificate_per_network::Key {
                network_id: network_id.to_u32(),
                height,
            })?
            .map_or(Ok(None), |certificate_id| {
                let result = self.get_certificate_header(&certificate_id);

                if let Ok(None) = result {
                    warn!(
                        "Certificate header not found for certificate_id: {} while having a \
                         reference in the CertificatePerNetworkColumn",
                        certificate_id
                    );
                }

                result
            })
    }

    fn read_local_network_state(
        &self,
        network_id: NetworkId,
    ) -> Result<Option<LocalNetworkStateData>, Error> {
        let local_exit_tree = Self::read_local_exit_tree(&self.db, network_id)?;
        let balance_tree = Self::read_smt::<BalanceTreePerNetworkColumn, LOCAL_BALANCE_TREE_DEPTH>(
            &self.db, network_id,
        )?;
        let nullifier_tree = Self::read_smt::<NullifierTreePerNetworkColumn, NULLIFIER_TREE_DEPTH>(
            &self.db, network_id,
        )?;

        match (local_exit_tree, balance_tree, nullifier_tree) {
            (None, None, None) => Ok(None), // consistent empty state
            (Some(exit_tree), Some(balance_tree), Some(nullifier_tree)) => {
                Ok(Some(LocalNetworkStateData {
                    exit_tree,
                    balance_tree,
                    nullifier_tree,
                }))
            }
            _ => Err(Error::InconsistentState { network_id }),
        }
    }

    fn is_network_disabled(&self, network_id: &NetworkId) -> Result<bool, Error> {
        Ok(self
            .db
            .get::<crate::columns::disabled_networks::DisabledNetworksColumn>(network_id)
            .map(|v| v.is_some())?)
    }
}

/// Reads of the legacy latest-settled index, dual-written for operational
/// comparison until it is dropped. The network info column is the runtime
/// source of the settled pointer.
#[cfg(any(test, feature = "testutils"))]
impl StateStore {
    pub fn get_latest_settled_certificate_per_network(
        &self,
        network_id: &NetworkId,
    ) -> Result<Option<(NetworkId, SettledCertificate)>, Error> {
        Ok(self
            .db
            .get::<LatestSettledCertificatePerNetworkColumn>(network_id)
            .map(|v| v.map(|v| (*network_id, v)))?)
    }
}

/// The active-network listing, which only tests and a benchmark call.
#[cfg(any(test, feature = "testutils"))]
impl StateStore {
    /// The networks with a settled certificate that are not disabled.
    ///
    /// O(number of network info rows): one scan of the column, which is fine
    /// for a helper nothing at runtime calls.
    /// Benchmark: `latest_certificate_bench.rs`
    pub fn get_active_networks(&self) -> Result<Vec<NetworkId>, Error> {
        use crate::types::network_info::v0::network_info_value::ValueDiscriminants;
        let disabled_networks = self
            .db
            .keys::<crate::columns::disabled_networks::DisabledNetworksColumn>()?
            .filter_map(|v| v.ok())
            .collect::<BTreeSet<NetworkId>>();

        Ok(self
            .db
            .keys::<NetworkInfoColumn>()?
            .filter_map(|v| v.ok())
            .filter(|key| key.kind == ValueDiscriminants::SettledCertificate)
            .map(|key| NetworkId::new(key.network_id))
            .filter(|network_id| !disabled_networks.contains(network_id))
            .collect())
    }
}

impl MetadataWriter for StateStore {
    fn set_latest_settled_epoch(&self, value: EpochNumber) -> Result<(), Error> {
        if let Some(current_latest_settled_epoch) = self.get_latest_settled_epoch()? {
            if current_latest_settled_epoch >= value {
                return Err(Error::UnprocessedAction(
                    "Tried to set a lower value for latest settled epoch".to_string(),
                ));
            }
        }

        Ok(self.db.put::<MetadataColumn>(
            &MetadataKey::LatestSettledEpoch,
            &MetadataValue::LatestSettledEpoch(value),
        )?)
    }
}

impl MetadataReader for StateStore {
    fn get_latest_settled_epoch(&self) -> Result<Option<EpochNumber>, Error> {
        self.db
            .get::<MetadataColumn>(&MetadataKey::LatestSettledEpoch)
            .map_err(Into::into)
            .and_then(|v| {
                v.map_or(Ok(None), |v| match v {
                    MetadataValue::LatestSettledEpoch(value) => Ok(Some(value)),
                    _ => Err(Error::Unexpected(
                        "Wrong value type decoded, was expecting LastSettledEpoch, decoded \
                         another type"
                            .to_string(),
                    )),
                })
            })
    }
}
