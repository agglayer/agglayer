use crate::{
    columns::{
        pending_queue::{PendingQueueColumn, PendingQueueProtoColumn},
        proof_per_certificate::ProofPerCertificateColumn,
        LATEST_PENDING_CERTIFICATE_PER_NETWORK_CF, LATEST_PROVEN_CERTIFICATE_PER_NETWORK_CF,
    },
    schema::ColumnDescriptor,
};

/// Legacy definitions for the pending queue storage.
pub const PENDING_DB_V0: &[ColumnDescriptor] = &[
    ColumnDescriptor::dropped(LATEST_PROVEN_CERTIFICATE_PER_NETWORK_CF),
    ColumnDescriptor::dropped(LATEST_PENDING_CERTIFICATE_PER_NETWORK_CF),
    ColumnDescriptor::new::<PendingQueueColumn>(),
    ColumnDescriptor::new::<ProofPerCertificateColumn>(),
];

/// The legacy latest-certificate indexes, dropped by the second migration.
/// The state database's network info column holds these pointers.
pub const PENDING_DB_V2_DROPPED_CFS: &[ColumnDescriptor] = &[
    ColumnDescriptor::dropped(LATEST_PROVEN_CERTIFICATE_PER_NETWORK_CF),
    ColumnDescriptor::dropped(LATEST_PENDING_CERTIFICATE_PER_NETWORK_CF),
];

/// Definitions for the pending queue storage.
pub const PENDING_DB: &[ColumnDescriptor] = &[
    ColumnDescriptor::new::<PendingQueueColumn>(),
    ColumnDescriptor::new::<PendingQueueProtoColumn>(),
    ColumnDescriptor::new::<ProofPerCertificateColumn>(),
];
