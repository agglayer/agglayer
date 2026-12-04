//! Certificate submission and the admin pointer overrides.

use std::{
    sync::{mpsc, Arc},
    time::Duration,
};

use agglayer_types::{Certificate, CertificateStatus, Height, NetworkId};

use crate::{
    backup::BackupClient,
    error::Error,
    stores::{
        pending::PendingStore, state::StateStore, NetworkInfoReader as _,
        PendingCertificateReader as _, PendingCertificateWriter as _, StateReader as _,
        StateWriter as _,
    },
    tests::{mocks::MockPendingStore, TempDBDir},
};

const PENDING: &CertificateStatus = &CertificateStatus::Pending;

fn stores() -> (TempDBDir, PendingStore, StateStore) {
    let tmp = TempDBDir::new();
    let pending = PendingStore::new_with_path(&tmp.path.join("pending")).unwrap();
    let state = StateStore::new_with_path(&tmp.path.join("state"), BackupClient::noop()).unwrap();
    (tmp, pending, state)
}

fn assert_failure(result: eyre::Result<()>, context: &str, message: &str) {
    let error = result.unwrap_err();
    assert_eq!(error.to_string(), context);
    assert!(
        matches!(error.downcast_ref::<Error>(), Some(Error::Unexpected(cause)) if cause == message)
    );
}

#[test]
fn submission_tags_failed_body_write_without_continuing() {
    let (_tmp, _pending, state) = stores();
    let certificate = Certificate::new_for_test(NetworkId::new(1), Height::ZERO);
    let mut pending = MockPendingStore::new();
    pending
        .expect_insert_pending_certificate()
        .once()
        .return_once(|_, _, _| Err(Error::Unexpected("pending insert".into())));

    let result = state.submit_certificate(&pending, &certificate, PENDING);

    assert_failure(result, "certificate body", "pending insert");
    assert!(state
        .get_certificate_header(&certificate.hash())
        .unwrap()
        .is_none());
    assert_eq!(
        state
            .get_latest_pending_certificate_id(certificate.network_id)
            .unwrap(),
        None
    );
}

#[test]
fn resubmission_of_an_unsettled_certificate_writes_its_body_again() {
    let (_tmp, _pending, state) = stores();
    let certificate = Certificate::new_for_test(NetworkId::new(1), Height::ZERO);
    state
        .insert_certificate_header(&certificate, CertificateStatus::Proven)
        .unwrap();
    let mut pending = MockPendingStore::new();
    pending
        .expect_insert_pending_certificate()
        .once()
        .return_once(|_, _, _| Ok(()));

    state
        .submit_certificate(&pending, &certificate, PENDING)
        .unwrap();

    assert_eq!(
        state
            .get_certificate_header(&certificate.hash())
            .unwrap()
            .unwrap()
            .status,
        CertificateStatus::Pending
    );
}

#[test]
fn submission_and_overrides_publish_pointers_without_type() {
    let (_tmp, pending, state) = stores();
    let network = NetworkId::new(1);
    let first = Certificate::new_for_test(network, Height::ZERO);
    let next = Certificate::new_for_test(network, Height::new(1));
    for certificate in [&first, &next] {
        state
            .submit_certificate(&pending, certificate, PENDING)
            .unwrap();
        assert_eq!(
            pending
                .get_certificate(network, certificate.height)
                .unwrap()
                .unwrap()
                .hash(),
            certificate.hash()
        );
        assert_eq!(
            state.get_latest_pending_certificate_id(network).unwrap(),
            Some(certificate.hash())
        );
        assert_eq!(
            state
                .get_certificate_header(&certificate.hash())
                .unwrap()
                .unwrap()
                .status,
            CertificateStatus::Pending
        );
        assert_eq!(
            state
                .get_network_info(network)
                .unwrap()
                .unwrap()
                .network_type,
            agglayer_types::NetworkType::Unspecified
        );
    }

    assert!(matches!(
        state
            .submit_certificate(&pending, &first, PENDING)
            .unwrap_err()
            .downcast_ref::<Error>(),
        Some(Error::InvalidPendingHeight(..))
    ));
    // Explicit admin overrides may move backwards, unlike submission.
    state
        .set_latest_pending_certificate_pointer(network, first.height, first.hash())
        .unwrap();
    state
        .set_latest_proven_certificate_pointer(network, first.hash())
        .unwrap();
    assert_eq!(
        state.get_latest_pending_certificate_id(network).unwrap(),
        Some(first.hash())
    );
    assert_eq!(
        state.get_latest_pending_height(network).unwrap(),
        Some(first.height)
    );
    assert_eq!(
        state.get_latest_proven_certificate_id(network).unwrap(),
        Some(first.hash())
    );
    // The overrides leave the header statuses alone.
    for certificate in [&first, &next] {
        assert_eq!(
            state
                .get_certificate_header(&certificate.hash())
                .unwrap()
                .unwrap()
                .status,
            CertificateStatus::Pending
        );
    }
}

#[test]
fn submission_rejects_backward_height_before_any_write() {
    let (_tmp, pending, state) = stores();
    let network = NetworkId::new(1);
    let old = Certificate::new_for_test(network, Height::new(10));
    let backwards = Certificate::new_for_test(network, Height::new(9));
    state.submit_certificate(&pending, &old, PENDING).unwrap();

    // A force-pushed status is checked like a normal submission.
    for status in [PENDING, &CertificateStatus::Proven] {
        assert!(matches!(
            state
                .submit_certificate(&pending, &backwards, status)
                .unwrap_err()
                .downcast_ref::<Error>(),
            Some(Error::InvalidPendingHeight(_, requested, latest))
                if *requested == backwards.height && *latest == old.height
        ));
        assert!(pending
            .get_certificate(network, backwards.height)
            .unwrap()
            .is_none());
        assert!(state
            .get_certificate_header(&backwards.hash())
            .unwrap()
            .is_none());
        assert_eq!(
            state.get_latest_pending_certificate_id(network).unwrap(),
            Some(old.hash())
        );
    }
}

#[test]
fn submission_at_the_pending_height_replaces_the_pending_certificate() {
    let (_tmp, pending, state) = stores();
    let network = NetworkId::new(1);
    let old = Certificate::new_for_test(network, Height::new(10));
    let mut replacement = Certificate::new_for_test(network, Height::new(10));
    replacement.new_local_exit_root = agglayer_types::Digest([7; 32]).into();
    assert_ne!(old.hash(), replacement.hash());
    state.submit_certificate(&pending, &old, PENDING).unwrap();

    state
        .submit_certificate(&pending, &replacement, PENDING)
        .unwrap();

    assert_eq!(
        state.get_latest_pending_certificate_id(network).unwrap(),
        Some(replacement.hash())
    );
    assert_eq!(
        pending
            .get_certificate(network, replacement.height)
            .unwrap()
            .unwrap()
            .hash(),
        replacement.hash()
    );
}

/// A pending pointer whose header is gone does not block the submission
/// that replaces it.
#[test]
fn submission_replaces_a_pending_pointer_without_header() {
    let (_tmp, pending, state) = stores();
    let network = NetworkId::new(1);
    let dangling = Certificate::new_for_test(network, Height::ZERO);
    state
        .set_latest_pending_certificate_pointer(network, dangling.height, dangling.hash())
        .unwrap();
    let next = Certificate::new_for_test(network, Height::new(1));

    state.submit_certificate(&pending, &next, PENDING).unwrap();

    assert_eq!(
        state
            .get_network_info(network)
            .unwrap()
            .unwrap()
            .latest_pending_certificate_id,
        Some(next.hash())
    );
}

#[test]
fn failed_new_submission_batch_keeps_header_absent_and_returns_without_retry() {
    use crate::storage::{DBError, DB};
    let (tmp, pending, state) = stores();
    let network = NetworkId::new(1);
    let first = Certificate::new_for_test(network, Height::ZERO);
    let next = Certificate::new_for_test(network, Height::new(1));
    state.submit_certificate(&pending, &first, PENDING).unwrap();
    drop(state);
    let state = StateStore::new(
        Arc::new(
            DB::open_cf_readonly(
                &tmp.path.join("state"),
                crate::stores::state::cf_definitions::STATE_DB,
            )
            .unwrap(),
        ),
        BackupClient::noop(),
    );

    let error = state
        .submit_certificate(&pending, &next, PENDING)
        .unwrap_err();

    assert_eq!(error.to_string(), "state pending cache");
    assert!(matches!(
        error.downcast_ref::<Error>(),
        Some(Error::DBError(DBError::ReadOnlyMode))
    ));
    assert!(state
        .get_certificate_header(&next.hash())
        .unwrap()
        .is_none());
    assert_eq!(
        state.get_latest_pending_certificate_id(network).unwrap(),
        Some(first.hash())
    );
    // The body write is not rolled back.
    assert_eq!(
        pending
            .get_certificate(network, next.height)
            .unwrap()
            .unwrap()
            .hash(),
        next.hash()
    );
}

#[test]
fn submission_requests_backup_only_after_successful_body_write() {
    for pending_succeeds in [true, false] {
        let tmp = TempDBDir::new();
        let (backup_client, mut backups) = BackupClient::observable();
        let state = StateStore::new_with_path(&tmp.path.join("state"), backup_client).unwrap();
        let certificate = Certificate::new_for_test(NetworkId::new(1), Height::ZERO);
        let mut pending = MockPendingStore::new();
        pending
            .expect_insert_pending_certificate()
            .once()
            .return_once(move |_, _, _| {
                if pending_succeeds {
                    Ok(())
                } else {
                    Err(Error::Unexpected("pending failure".into()))
                }
            });

        let result = state.submit_certificate(&pending, &certificate, PENDING);
        if pending_succeeds {
            assert!(result.is_ok());
            assert!(backups.state.try_recv().is_ok());
        } else {
            assert_failure(result, "certificate body", "pending failure");
            assert!(state
                .get_certificate_header(&certificate.hash())
                .unwrap()
                .is_none());
            assert!(backups.state.try_recv().is_err());
        }
        assert!(backups.state.try_recv().is_err());
    }
}

#[test]
fn settled_submission_is_rejected_before_body_and_pointer_writes() {
    let (_tmp, pending, state) = stores();
    let certificate = Certificate::new_for_test(NetworkId::new(1), Height::ZERO);
    state
        .insert_certificate_header(&certificate, CertificateStatus::Settled)
        .unwrap();
    assert!(matches!(
        state
            .submit_certificate(&pending, &certificate, PENDING)
            .unwrap_err()
            .downcast_ref::<Error>(),
        Some(Error::UnprocessedAction(_))
    ));
    assert!(pending
        .get_certificate(certificate.network_id, certificate.height)
        .unwrap()
        .is_none());
    assert_eq!(
        state
            .get_latest_pending_certificate_id(certificate.network_id)
            .unwrap(),
        None
    );
}

/// A pending store whose body write signals `written`, then waits for
/// `release` before it returns.
fn paused_pending(
    pending: Arc<PendingStore>,
) -> (MockPendingStore, mpsc::Receiver<()>, mpsc::Sender<()>) {
    let (written, written_rx) = mpsc::channel();
    let (release, release_rx) = mpsc::channel();
    let mut paused = MockPendingStore::new();
    paused
        .expect_insert_pending_certificate()
        .once()
        .return_once(move |network, height, certificate| {
            pending.insert_pending_certificate(network, height, certificate)?;
            written.send(()).unwrap();
            release_rx.recv_timeout(Duration::from_secs(5)).unwrap();
            Ok(())
        });
    (paused, written_rx, release)
}

#[test]
fn submissions_serialize_both_database_writes() {
    let (_tmp, pending, state) = stores();
    let pending = Arc::new(pending);
    let state = Arc::new(state);
    let network = NetworkId::new(1);
    let first = Certificate::new_for_test(network, Height::ZERO);
    let next = Certificate::new_for_test(network, Height::new(1));
    let first_id = first.hash();
    let next_id = next.hash();
    let (paused_pending, body_written_rx, release) = paused_pending(pending.clone());
    let first_state = state.clone();
    let writer = std::thread::spawn(move || {
        first_state.submit_certificate(&paused_pending, &first, PENDING)
    });
    body_written_rx
        .recv_timeout(Duration::from_secs(5))
        .unwrap();
    assert_eq!(
        state.get_latest_pending_certificate_id(network).unwrap(),
        None
    );

    let (started, started_rx) = mpsc::channel();
    let (validated, validated_rx) = mpsc::channel();
    let next_state = state.clone();
    let next_pending = pending.clone();
    let observed_state = state.clone();
    let mut observed_pending = MockPendingStore::new();
    observed_pending
        .expect_insert_pending_certificate()
        .once()
        .return_once(move |network, height, certificate| {
            let published = observed_state.get_latest_pending_certificate_id(network)?;
            validated.send(published).unwrap();
            next_pending.insert_pending_certificate(network, height, certificate)
        });
    let second = std::thread::spawn(move || {
        started.send(()).unwrap();
        next_state.submit_certificate(&observed_pending, &next, PENDING)
    });
    started_rx.recv_timeout(Duration::from_secs(5)).unwrap();
    let prematurely_written = validated_rx.recv_timeout(Duration::from_millis(50));
    release.send(()).unwrap();
    writer.join().unwrap().unwrap();
    second.join().unwrap().unwrap();
    assert!(matches!(
        prematurely_written,
        Err(mpsc::RecvTimeoutError::Timeout)
    ));
    assert_eq!(
        validated_rx.recv_timeout(Duration::from_secs(5)).unwrap(),
        Some(first_id)
    );
    assert_eq!(
        state.get_latest_pending_certificate_id(network).unwrap(),
        Some(next_id)
    );
}

/// A submission that passed the height check holds the lock until its
/// pointer is committed: a concurrent lower submission is checked against
/// that pointer, so the pending height cannot move backwards.
#[test]
fn concurrent_submissions_cannot_move_the_pending_height_backwards() {
    let (_tmp, pending, state) = stores();
    let pending = Arc::new(pending);
    let state = Arc::new(state);
    let network = NetworkId::new(1);
    let higher = Certificate::new_for_test(network, Height::new(5));
    let lower = Certificate::new_for_test(network, Height::new(1));
    let higher_id = higher.hash();
    let (lower_height, lower_id) = (lower.height, lower.hash());
    let (paused_pending, body_written_rx, release) = paused_pending(pending.clone());
    let higher_state = state.clone();
    let writer = std::thread::spawn(move || {
        higher_state.submit_certificate(&paused_pending, &higher, PENDING)
    });
    body_written_rx
        .recv_timeout(Duration::from_secs(5))
        .unwrap();

    let (started, started_rx) = mpsc::channel();
    let lower_state = state.clone();
    let second = std::thread::spawn(move || {
        started.send(()).unwrap();
        // The rejected submission must not write its body.
        lower_state.submit_certificate(&MockPendingStore::new(), &lower, PENDING)
    });
    started_rx.recv_timeout(Duration::from_secs(5)).unwrap();
    std::thread::sleep(Duration::from_millis(50));
    release.send(()).unwrap();
    writer.join().unwrap().unwrap();

    let error = second.join().unwrap().unwrap_err();
    assert!(matches!(
        error.downcast_ref::<Error>(),
        Some(Error::InvalidPendingHeight(_, requested, latest))
            if *requested == lower_height && *latest == Height::new(5)
    ));
    assert_eq!(
        state.get_latest_pending_certificate_id(network).unwrap(),
        Some(higher_id)
    );
    assert_eq!(
        state.get_latest_pending_height(network).unwrap(),
        Some(Height::new(5))
    );
    assert!(state.get_certificate_header(&lower_id).unwrap().is_none());
    assert!(pending
        .get_certificate(network, lower_height)
        .unwrap()
        .is_none());
}

/// A pending pointer row that does not decode fails the submission before
/// anything is written, rather than passing as "no pointer".
#[test]
fn undecodable_pending_pointer_fails_the_submission_before_any_write() {
    use crate::{
        columns::network_info::NetworkInfoColumn,
        types::network_info::{
            v0::network_info_value::{Value, ValueDiscriminants},
            Key,
        },
    };

    let tmp = TempDBDir::new();
    let db = Arc::new(StateStore::init_db(&tmp.path).unwrap());
    let state = StateStore::new(db.clone(), BackupClient::noop());
    let certificate = Certificate::new_for_test(NetworkId::new(1), Height::ZERO);
    // A network type value stored under the pending pointer's key.
    let (_, wrong_kind) =
        StateStore::network_info_row(certificate.network_id, Value::NetworkType(1));
    db.put::<NetworkInfoColumn>(
        &Key {
            network_id: 1,
            kind: ValueDiscriminants::LatestPendingCertificateInfo,
        },
        &wrong_kind,
    )
    .unwrap();

    // The mock accepts no call: the body must not be written.
    let error = state
        .submit_certificate(&MockPendingStore::new(), &certificate, PENDING)
        .unwrap_err();

    assert_eq!(error.to_string(), "latest pending pointer");
    assert!(state
        .get_certificate_header(&certificate.hash())
        .unwrap()
        .is_none());
}
