use std::{sync::Arc, time::Duration};

use agglayer_config::{epoch::TimeClockConfig, Config, Epoch};
use agglayer_storage::{
    backup::BackupClient,
    storage::DBOpenError,
    stores::{state::StateStore, StateReader as _},
    tests::{
        init_pending_db_before_legacy_index_removal, init_state_db_before_legacy_index_removal,
        init_state_db_before_network_info_backfill, TempDBDir,
    },
};
use agglayer_types::{Certificate, CertificateStatus, Height, NetworkId};
use tokio_util::sync::CancellationToken;

use super::Node;

fn config(tmp: &TempDBDir) -> Config {
    let mut config = Config::new(&tmp.path);
    config.epoch = Epoch::TimeClock(TimeClockConfig {
        epoch_duration: Duration::from_secs(60),
    });
    config
}

/// Start a node without an L1, which fails at some point after storage.
async fn start(config: Config) -> eyre::Report {
    let cancellation_token = CancellationToken::new();
    let start = Node::builder()
        .config(Arc::new(config))
        .cancellation_token(cancellation_token.clone())
        .registry(prometheus::Registry::new())
        .version("test".to_string())
        .start();
    let error = tokio::time::timeout(Duration::from_secs(120), start)
        .await
        .expect("startup without an L1 must fail promptly")
        .err()
        .expect("startup without an L1 must fail");
    cancellation_token.cancel();
    error
}

/// A state database of `certificate`, pending, opened by `init`.
fn seed_state(
    config: &Config,
    init: fn(&std::path::Path) -> Result<agglayer_storage::storage::DB, DBOpenError>,
    certificate: &Certificate,
) {
    StateStore::new(
        Arc::new(init(&config.storage.state_db_path).unwrap()),
        BackupClient::noop(),
    )
    .insert_certificate_header(certificate, CertificateStatus::Pending)
    .unwrap();
}

/// The first start of the current binary on databases that still have the
/// legacy latest-certificate indexes drops them and keeps the certificates.
#[test_log::test(tokio::test)]
async fn first_start_drops_the_legacy_indexes() {
    let tmp = TempDBDir::new();
    let config = config(&tmp);
    let certificate = Certificate::new_for_test(NetworkId::new(1), Height::ZERO);
    seed_state(
        &config,
        init_state_db_before_legacy_index_removal,
        &certificate,
    );
    drop(init_pending_db_before_legacy_index_removal(&config.storage.pending_db_path).unwrap());

    let (state_db_path, pending_db_path) = (
        config.storage.state_db_path.clone(),
        config.storage.pending_db_path.clone(),
    );
    let error = start(config).await;
    assert!(
        !error
            .chain()
            .any(|cause| cause.to_string().contains("network info")),
        "storage must open: {error:?}"
    );

    // Both drops are recorded: the builds that still had the indexes refuse
    // the databases.
    assert!(matches!(
        init_state_db_before_legacy_index_removal(&state_db_path),
        Err(DBOpenError::FewerStepsDeclared { .. })
    ));
    assert!(matches!(
        init_pending_db_before_legacy_index_removal(&pending_db_path),
        Err(DBOpenError::FewerStepsDeclared { .. })
    ));
    let state = StateStore::new_with_path(&state_db_path, BackupClient::noop()).unwrap();
    assert!(state
        .get_certificate_header(&certificate.hash())
        .unwrap()
        .is_some());
}

/// A state database with certificates whose network info was never
/// backfilled stops startup while opening storage, before the clock,
/// settlement, the orchestrator, and the RPC servers.
#[test_log::test(tokio::test)]
async fn state_without_backfilled_network_info_stops_startup_at_storage() {
    let tmp = TempDBDir::new();
    let config = config(&tmp);
    let certificate = Certificate::new_for_test(NetworkId::new(1), Height::ZERO);
    seed_state(
        &config,
        init_state_db_before_network_info_backfill,
        &certificate,
    );
    drop(init_pending_db_before_legacy_index_removal(&config.storage.pending_db_path).unwrap());
    let (state_db_path, pending_db_path) = (
        config.storage.state_db_path.clone(),
        config.storage.pending_db_path.clone(),
    );

    let error = start(config).await;

    assert!(
        error
            .chain()
            .any(|cause| cause.to_string().contains("never backfilled")),
        "unexpected error: {error:?}"
    );
    // Both databases are left as they were, for a release with the backfill.
    drop(init_state_db_before_network_info_backfill(&state_db_path).unwrap());
    drop(init_pending_db_before_legacy_index_removal(&pending_db_path).unwrap());
}
