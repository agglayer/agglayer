use std::{sync::Arc, time::Duration};

use agglayer_certificate_orchestrator::{CertificationError, Certifier};
use agglayer_config::Config;
use agglayer_contracts::L1RpcError;
use agglayer_primitives::vkey_hash::VKeyHash;
use agglayer_storage::tests::{mocks::MockPendingStore, TempDBDir};
use agglayer_types::{Address, Height, LocalNetworkStateData, NetworkId, SettlementTxHash};
use alloy::{
    network::Ethereum,
    primitives::{Bytes, TxHash},
    rpc::types::TransactionReceipt,
};
use fail::FailScenario;
use mockall::predicate::{always, eq};
use pessimistic_proof::PessimisticProofOutput;
use pessimistic_proof_test_suite::forest::Forest;
use prover_config::{MockProverConfig, ProverType};
use prover_executor::sp1_blocking;
use serial_test::serial;
use sp1_sdk::{
    blocking::{EnvProver, Prover, ProverClient},
    Elf, ProvingKey, SP1ProofMode, SP1ProofWithPublicValues, SP1PublicValues, SP1VerificationError,
    SP1_CIRCUIT_VERSION,
};
use tower::{buffer::Buffer, util::BoxCloneService, ServiceExt as _};

use crate::{CertifierClient, ProverRouter, ELF};

#[test_log::test(tokio::test)]
#[serial]
async fn failpoint_mock_verifier_preserves_sp1_error_type() {
    let scenario = FailScenario::setup();

    fail::cfg(
        "notifier::certifier::certify::before_verifying_proof",
        "return()",
    )
    .unwrap();

    let (verifier, verifying_key, proof) = sp1_blocking(|| {
        let verifier = EnvProver::Mock(ProverClient::builder().mock().build());
        let proving_key = verifier.setup(Elf::Static(ELF)).unwrap();
        let verifying_key = proving_key.verifying_key().clone();
        let mut proof = SP1ProofWithPublicValues::create_mock_proof(
            &verifying_key,
            SP1PublicValues::new(),
            SP1ProofMode::Plonk,
            SP1_CIRCUIT_VERSION,
        );
        proof.public_values = SP1PublicValues::from(&[1_u8]);

        (verifier, verifying_key, proof)
    })
    .await
    .unwrap();

    let error = CertifierClient::<MockPendingStore, MockL1Rpc>::verify_proof(
        Arc::new(verifier),
        &verifying_key,
        &proof,
    )
    .await
    .unwrap_err();

    assert!(matches!(
        error.downcast::<SP1VerificationError>().unwrap(),
        SP1VerificationError::Plonk(_)
    ));

    scenario.teardown();
}

#[rstest::rstest]
#[test_log::test(tokio::test)]
#[serial]
async fn happy_path() {
    let scenario = FailScenario::setup();
    let base_path = TempDBDir::new();
    let config = Config::new(&base_path.path);

    let mut pending_store = MockPendingStore::new();
    let mut l1_rpc = MockL1Rpc::new();

    let (_vkey, prover) = prover_executor::Executor::create_prover(
        ProverType::MockProver(MockProverConfig::default()),
        ELF,
    )
    .await
    .unwrap();

    let buffer = Buffer::new(prover, config.prover_buffer_size);

    let local_state = LocalNetworkStateData::default();
    let network: NetworkId = 1.into();
    let height = Height::ZERO;

    let state = Forest::new(vec![]);

    let withdrawals = vec![];

    let certificate = state.clone().apply_events(&[], &withdrawals);
    let signer = state.get_signer();
    let certificate_id = certificate.hash();

    pending_store
        .expect_get_certificate()
        .once()
        .with(eq(network), eq(height))
        .return_once(|_, _| Ok(Some(certificate)));

    pending_store
        .expect_insert_generated_proof()
        .once()
        .with(eq(certificate_id), always())
        .return_once(|_, _| Ok(()));

    l1_rpc
        .expect_get_trusted_sequencer_address()
        .once()
        .returning(move |_, _| Ok(signer));

    l1_rpc
        .expect_get_rollup_contract_address()
        .once()
        .returning(|_| Ok(Address::ZERO));

    l1_rpc
        .expect_default_l1_info_tree_entry()
        .once()
        .returning(|| (0u32, [1u8; 32]));

    l1_rpc
        .expect_get_prev_pessimistic_root()
        .once()
        .returning(|_, _| Ok([0u8; 32]));

    fail::cfg(
        "notifier::certifier::certify::before_verifying_proof",
        "return()",
    )
    .unwrap();

    let certifier = CertifierClient::try_new(
        Arc::new(pending_store),
        Arc::new(l1_rpc),
        Arc::new(config),
        ProverRouter::from_default(buffer),
    )
    .await
    .unwrap();

    let result = certifier
        .certify(local_state.clone(), network, height)
        .await
        .unwrap();

    assert_eq!(result.new_state.get_roots(), local_state.get_roots());

    scenario.teardown();
}

#[rstest::rstest]
#[test_log::test(tokio::test)]
#[timeout(Duration::from_secs(60))]
#[serial]
async fn prover_timeout() {
    let scenario = FailScenario::setup();
    let base_path = TempDBDir::new();
    let config = Config::new(&base_path.path);

    let mut pending_store = MockPendingStore::new();
    let mut l1_rpc = MockL1Rpc::new();

    let local_state = LocalNetworkStateData::default();
    let network = NetworkId::new(1);
    let height = Height::ZERO;

    let state = Forest::new(vec![]);

    let withdrawals = vec![];

    let certificate = state.clone().apply_events(&[], &withdrawals);

    let signer = state.get_signer();
    let certificate_id = certificate.hash();

    pending_store
        .expect_get_certificate()
        .once()
        .with(eq(network), eq(height))
        .return_once(|_, _| Ok(Some(certificate)));

    pending_store
        .expect_insert_generated_proof()
        .never()
        .with(eq(certificate_id), always())
        .return_once(|_, _| Ok(()));

    l1_rpc
        .expect_get_trusted_sequencer_address()
        .once()
        .returning(move |_, _| Ok(signer));

    l1_rpc
        .expect_get_rollup_contract_address()
        .once()
        .returning(|_| Ok(Address::ZERO));

    l1_rpc
        .expect_default_l1_info_tree_entry()
        .once()
        .returning(|| (0u32, [1u8; 32]));

    l1_rpc
        .expect_get_prev_pessimistic_root()
        .once()
        .returning(|_, _| Ok([0u8; 32]));

    fail::cfg(
        "notifier::certifier::certify::prover_service_timeout",
        "return",
    )
    .expect("Failed to configure failpoint");

    fail::cfg(
        "notifier::certifier::certify::before_verifying_proof",
        "return()",
    )
    .unwrap();

    let (_vkey, prover) = prover_executor::Executor::create_prover(
        ProverType::MockProver(MockProverConfig::default()),
        ELF,
    )
    .await
    .unwrap();

    let buffer = Buffer::new(prover, config.prover_buffer_size);

    let certifier = CertifierClient::try_new(
        Arc::new(pending_store),
        Arc::new(l1_rpc),
        Arc::new(config),
        ProverRouter::from_default(buffer),
    )
    .await
    .unwrap();

    let result = certifier
        .certify(local_state.clone(), network, height)
        .await;

    assert!(result.is_err());

    scenario.teardown();
}

/// The prover returns a valid proof with other public values than the local
/// execution: certification fails and the proof is not stored.
#[rstest::rstest]
#[test_log::test(tokio::test)]
#[serial]
async fn prover_public_values_mismatch() {
    let scenario = FailScenario::setup();
    let base_path = TempDBDir::new();
    let config = Config::new(&base_path.path);

    let mut pending_store = MockPendingStore::new();
    let mut l1_rpc = MockL1Rpc::new();

    let (vkey, prover) = prover_executor::Executor::create_prover(
        ProverType::MockProver(MockProverConfig::default()),
        ELF,
    )
    .await
    .unwrap();

    // Rebuild the mock proof with another new pessimistic root, so that the
    // proof itself is still valid.
    let other_root = agglayer_types::Digest([0xAB; 32]);
    let prover = BoxCloneService::new(prover.map_response(move |response| {
        let mut output: PessimisticProofOutput = PessimisticProofOutput::bincode_codec()
            .deserialize(response.proof.public_values.as_slice())
            .unwrap();
        output.new_pessimistic_root = other_root;
        let public_values = PessimisticProofOutput::bincode_codec()
            .serialize(&output)
            .unwrap();
        prover_executor::Response {
            proof: SP1ProofWithPublicValues::create_mock_proof(
                &vkey,
                SP1PublicValues::from(public_values.as_slice()),
                SP1ProofMode::Plonk,
                SP1_CIRCUIT_VERSION,
            ),
        }
    }));
    let buffer = Buffer::new(prover, config.prover_buffer_size);

    let local_state = LocalNetworkStateData::default();
    let network = NetworkId::new(1);
    let height = Height::ZERO;

    let state = Forest::new(vec![]);
    let certificate = state.clone().apply_events(&[], &[]);
    let signer = state.get_signer();

    pending_store
        .expect_get_certificate()
        .once()
        .with(eq(network), eq(height))
        .return_once(|_, _| Ok(Some(certificate)));

    pending_store.expect_insert_generated_proof().never();

    l1_rpc
        .expect_get_trusted_sequencer_address()
        .once()
        .returning(move |_, _| Ok(signer));

    l1_rpc
        .expect_get_rollup_contract_address()
        .once()
        .returning(|_| Ok(Address::ZERO));

    l1_rpc
        .expect_default_l1_info_tree_entry()
        .once()
        .returning(|| (0u32, [1u8; 32]));

    l1_rpc
        .expect_get_prev_pessimistic_root()
        .once()
        .returning(|_, _| Ok([0u8; 32]));

    fail::cfg(
        "notifier::certifier::certify::before_verifying_proof",
        "return()",
    )
    .unwrap();

    let certifier = CertifierClient::try_new(
        Arc::new(pending_store),
        Arc::new(l1_rpc),
        Arc::new(config),
        ProverRouter::from_default(buffer),
    )
    .await
    .unwrap();

    let error = certifier
        .certify(local_state, network, height)
        .await
        .unwrap_err();

    match error {
        CertificationError::MismatchProverPublicValues { expected, got } => {
            assert_eq!(got.new_pessimistic_root, other_root);
            assert_ne!(expected.new_pessimistic_root, other_root);
        }
        other => panic!("unexpected error: {other:?}"),
    }

    scenario.teardown();
}

mockall::mock! {
    L1Rpc {}
    #[async_trait::async_trait]
    impl agglayer_contracts::RollupContract for L1Rpc {
        async fn get_trusted_sequencer_address(
            &self,
            rollup_id: u32,
            proof_signers: std::collections::HashMap<u32, agglayer_types::Address>,
        ) -> Result<agglayer_types::Address, L1RpcError>;

        async fn get_rollup_contract_address(&self, rollup_id: u32) -> Result<agglayer_types::Address, L1RpcError>;

        async fn get_l1_info_root(&self, l1_leaf_count: u32) -> Result<[u8; 32], L1RpcError>;
        fn default_l1_info_tree_entry(&self) -> (u32, [u8; 32]);
        async fn get_prev_pessimistic_root(&self, rollup_id: u32, before_tx: Option<TxHash>) -> Result<[u8; 32], L1RpcError>;
        async fn get_verifier_type(&self, rollup_id: u32) -> Result<agglayer_contracts::rollup::VerifierType, L1RpcError>;
        fn get_rollup_manager_address(&self) -> agglayer_types::Address;
    }

    #[async_trait::async_trait]
    impl agglayer_contracts::AggchainContract for L1Rpc {
        async fn get_aggchain_vkey_hash(
            &self,
            rollup_address: agglayer_types::Address,
            aggchain_vkey_selector: u16,
        ) -> Result<VKeyHash, L1RpcError>;

        async fn get_aggchain_hash(
            &self,
            rollup_address: agglayer_types::primitives::Address,
            aggchain_data: Bytes,
            before_tx_hash: Option<TxHash>,
        ) -> Result<[u8; 32], L1RpcError>;

        async fn get_multisig_context(
            &self,
            rollup_address: agglayer_types::Address,
        ) -> Result<(Vec<agglayer_types::Address>, usize), L1RpcError>;
    }

    #[async_trait::async_trait]
    impl agglayer_contracts::L1TransactionFetcher for L1Rpc {
        type Provider = alloy::providers::RootProvider<Ethereum>;

        async fn fetch_transaction_receipt(&self, tx_hash: SettlementTxHash) -> Result<Option<TransactionReceipt>, L1RpcError>;

        fn get_provider(&self) -> &<Self as agglayer_contracts::L1TransactionFetcher>::Provider;
    }

}
