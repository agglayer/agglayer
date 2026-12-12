use std::{panic::AssertUnwindSafe, sync::Arc};

use agglayer_certificate_orchestrator::{CertificationError, Certifier, CertifierOutput};
use agglayer_config::Config;
use agglayer_contracts::{aggchain::AggchainContract, RollupContract};
use agglayer_sp1::{AcceptancePolicy, ProofError, ProofExt as _, ProofMode};
use agglayer_storage::stores::{
    async_api::{AsyncPendingCertificateReaderExt, AsyncPendingCertificateWriterExt},
    PendingCertificateReader, PendingCertificateWriter,
};
use agglayer_types::{
    aggchain_proof::AggchainData, Certificate, Digest, Height, LocalNetworkStateData, NetworkId,
    Proof,
};
use eyre::{eyre, Context as _};
use pessimistic_proof::{
    core::{commitment::StateCommitment, generate_pessimistic_proof, AggchainHashValues},
    local_state::LocalNetworkState,
    multi_batch_header::MultiBatchHeader,
    unified_bridge::{
        AggchainProofPublicValues, ImportedBridgeExitCommitmentValues,
        ImportedBridgeExitCommitmentVersion,
    },
    NetworkState, PessimisticProofOutput,
};
use prover_executor::{sp1_blocking, sp1_fast};
use sp1_sdk::{
    blocking::{EnvProver, Prover, ProverClient},
    Elf, ProvingKey, SP1ProofWithPublicValues, SP1Stdin, SP1VerificationError, SP1VerifyingKey,
};
use tower::{Service, ServiceExt};
use tracing::{debug, error, info, instrument, warn};

use crate::{ProverRouter, ELF};

mod l1_context;

#[cfg(test)]
mod tests;

#[derive(Clone)]
pub struct CertifierClient<PendingStore, L1Rpc> {
    /// The pending store to fetch and store certificates and proofs.
    pending_store: Arc<PendingStore>,
    /// The local CPU verifier to verify the generated proofs.
    verifier: Arc<EnvProver>,
    /// The verifying key of the SP1 proof system.
    verifying_key: SP1VerifyingKey,
    /// The prover service to generate pessimistic-proofs.
    prover: ProverRouter,
    /// The L1 RPC client.
    l1_rpc: Arc<L1Rpc>,
    config: Arc<Config>,
}

impl<PendingStore, L1Rpc> CertifierClient<PendingStore, L1Rpc> {
    pub async fn try_new(
        pending_store: Arc<PendingStore>,
        l1_rpc: Arc<L1Rpc>,
        config: Arc<Config>,
        prover: ProverRouter,
    ) -> eyre::Result<Self> {
        debug!("Initializing the CertifierClient verifier...");
        let (verifier, verifying_key) = sp1_blocking({
            let mock_verifier = config.mock_verifier;
            move || -> eyre::Result<(EnvProver, SP1VerifyingKey)> {
                let verifier = if mock_verifier {
                    EnvProver::Mock(ProverClient::builder().mock().build())
                } else {
                    EnvProver::Light(ProverClient::builder().light().build())
                };
                let proving_key = verifier.setup(Elf::Static(ELF)).map_err(|e| eyre!(e))?;
                let verifying_key = proving_key.verifying_key().clone();
                Ok((verifier, verifying_key))
            }
        })
        .await
        .context("Failed setting up SP1 verifier")??;
        debug!("CertifierClient verifier successfully initialized!");

        Ok(Self {
            pending_store,
            verifier: Arc::new(verifier),
            verifying_key,
            l1_rpc,
            prover,
            config,
        })
    }

    async fn verify_proof(
        verifier: Arc<EnvProver>,
        verifying_key: &SP1VerifyingKey,
        proof: &SP1ProofWithPublicValues,
    ) -> eyre::Result<()> {
        #[cfg(any(test, feature = "testutils"))]
        fail::fail_point!(
            "notifier::certifier::certify::before_verifying_proof",
            |_| testutils::verify_mock_proof_inputs(verifying_key, proof)
                .map_err(eyre::Error::from)
        );

        let verifying_key = verifying_key.clone();
        let proof = proof.clone();

        Ok(sp1_blocking(AssertUnwindSafe(move || {
            verifier.verify(&proof, &verifying_key, None)
        }))
        .await
        .context("Failed verifying sp1 proof")??)
    }

    /// A valid proof is not enough: it must be in the requested mode, and it
    /// must commit to the same public values as the local execution.
    fn check_proof_matches_local_execution(
        proof: &SP1ProofWithPublicValues,
        expected_mode: ProofMode,
        local_execution: PessimisticProofOutput,
    ) -> Result<(), CertificationError> {
        let got = ProofMode::from(&proof.proof);
        if got != expected_mode {
            return Err(CertificationError::UnexpectedProofMode {
                expected: expected_mode,
                got,
            });
        }

        let prover: PessimisticProofOutput = PessimisticProofOutput::bincode_codec()
            .deserialize(proof.public_values.as_slice())
            .map_err(|source| CertificationError::DeserializeProverPublicValues { source })?;
        if prover != local_execution {
            return Err(CertificationError::MismatchProverPublicValues {
                local_execution: Box::new(local_execution),
                prover: Box::new(prover),
            });
        }

        Ok(())
    }
}

#[cfg(any(test, feature = "testutils"))]
mod testutils {
    use anyhow::{anyhow, Result};
    use sp1_sdk::{
        HashableKey, SP1Proof, SP1ProofWithPublicValues, SP1VerificationError, SP1VerifyingKey,
    };

    fn verify_mock_public_inputs(
        verifying_key: &SP1VerifyingKey,
        proof: &SP1ProofWithPublicValues,
        public_inputs: &[String; 5],
    ) -> Result<()> {
        let expected_vkey_hash = verifying_key.hash_bn254().to_string();
        if public_inputs[0] != expected_vkey_hash {
            return Err(anyhow!(
                "vkey hash mismatch: expected {}, got {}",
                expected_vkey_hash,
                public_inputs[0]
            ));
        }

        let expected_public_values_hash = proof.public_values.hash_bn254().to_string();
        if public_inputs[1] != expected_public_values_hash {
            return Err(anyhow!(
                "public values hash mismatch: expected {}, got {}",
                expected_public_values_hash,
                public_inputs[1]
            ));
        }

        Ok(())
    }

    pub(super) fn verify_mock_proof_inputs(
        verifying_key: &SP1VerifyingKey,
        proof: &SP1ProofWithPublicValues,
    ) -> Result<(), SP1VerificationError> {
        match &proof.proof {
            SP1Proof::Plonk(plonk) => {
                verify_mock_public_inputs(verifying_key, proof, &plonk.public_inputs)
                    .map_err(SP1VerificationError::Plonk)
            }
            SP1Proof::Groth16(groth16) => {
                verify_mock_public_inputs(verifying_key, proof, &groth16.public_inputs)
                    .map_err(SP1VerificationError::Groth16)
            }
            _ => Ok(()),
        }
    }
}

#[async_trait::async_trait]
impl<PendingStore, L1Rpc> Certifier for CertifierClient<PendingStore, L1Rpc>
where
    PendingStore: PendingCertificateReader + PendingCertificateWriter + 'static,
    L1Rpc: RollupContract + AggchainContract + Send + Sync + 'static,
{
    fn rollup_manager_address(&self) -> agglayer_types::Address {
        self.l1_rpc.get_rollup_manager_address()
    }

    async fn verifier_type(
        &self,
        rollup_id: u32,
    ) -> Result<agglayer_contracts::rollup::VerifierType, CertificationError> {
        self.l1_rpc
            .get_verifier_type(rollup_id)
            .await
            .map_err(|error| {
                CertificationError::InternalError(format!("Failed to get verifier type: {error}"))
            })
    }

    fn default_l1_info_tree_leaf_count(&self) -> u32 {
        self.l1_rpc.default_l1_info_tree_entry().0
    }

    #[instrument(skip(self, state, height), fields(certificate_id, %network_id), level = "info")]
    async fn certify(
        &self,
        state: LocalNetworkStateData,
        network_id: NetworkId,
        height: Height,
    ) -> Result<CertifierOutput, CertificationError> {
        debug!("Certifying the certificate of network {network_id} at height {height}");

        // Fetch certificate from storage
        let certificate = self
            .pending_store
            .get_certificate_async(network_id, height)
            .await?
            .ok_or(CertificationError::CertificateNotFound(network_id, height))?;

        let certificate_id = certificate.hash();
        tracing::Span::current().record("certificate_id", certificate_id.to_string());

        let pending_store = self.pending_store.clone();
        let verifier = self.verifier.clone();
        let verifying_key = self.verifying_key.clone();

        let mut state = state;
        let (multi_batch_header, initial_state, pv_native) = self
            .witness_generation(&certificate, &mut state, None)
            .await?;

        let prev_pp_root = pv_native.prev_pessimistic_root;
        let new_pp_root = pv_native.new_pessimistic_root;
        info!(
            %prev_pp_root,
            %new_pp_root,
            "Successfully generated the witness for the PP for certificate",
        );

        let network_state = pessimistic_proof::NetworkState::from(initial_state);
        let stdin = sp1_fast(|| {
            let mut stdin = SP1Stdin::new();
            stdin.write(&network_state);
            stdin.write(&multi_batch_header);
            stdin
        })
        .map_err(CertificationError::Other)?;

        // Writing the proof to the stdin if needed
        // At this point, we have the proof and the verifying key coming from
        // the chain The witness execution already checked that the vk
        // in the proof is valid and the multibatch header is configured
        // to use the hash from L1
        let aggchain_proof = match &certificate.aggchain_data {
            AggchainData::ECDSA { .. } | AggchainData::MultisigOnly { .. } => None,
            AggchainData::Generic { proof, .. } => Some(proof.clone()),
            AggchainData::MultisigAndAggchainProof { aggchain_proof, .. } => {
                Some(aggchain_proof.proof.clone())
            }
        };

        let stdin = if let Some(proof) = aggchain_proof {
            // This operation is unwind safe: if it errors, we will discard
            // stdin and stark_proof anyway.
            sp1_blocking(AssertUnwindSafe(move || {
                let mut stdin = stdin;
                let stark_proof = proof.executable_sp1(&AcceptancePolicy::DEFAULT)?;
                stdin.write_proof(stark_proof.proof, stark_proof.vkey.vk);
                Ok::<_, ProofError>(stdin)
            }))
            .await
            .map_err(CertificationError::Other)?
            .map_err(|source| CertificationError::Other(eyre!(source)))?
        } else {
            stdin
        };

        // SP1 native execution which includes the aggchain proof stark
        // verification
        let (pv_sp1_execute, _report) = {
            // Do not verify the deferred proof if we are in mock mode
            let deferred_proof_verification = !self.config.mock_verifier;
            let (pv, report) = sp1_blocking(AssertUnwindSafe({
                let verifier = self.verifier.clone();
                let stdin = stdin.clone();
                move || {
                    verifier
                        .execute(Elf::Static(ELF), stdin)
                        .deferred_proof_verification(deferred_proof_verification)
                        .run()
                }
            }))
            .await
            .map_err(CertificationError::Other)?
            .map_err(|e| CertificationError::Sp1ExecuteFailed(eyre!(e)))?;

            let pv_sp1_execute: PessimisticProofOutput = PessimisticProofOutput::bincode_codec()
                .deserialize(pv.as_slice())
                .map_err(|source| CertificationError::Deserialize { source })?;

            (pv_sp1_execute, report)
        };

        if pv_sp1_execute != pv_native {
            return Err(CertificationError::MismatchPessimisticProofPublicValues {
                native_execution: Box::new(pv_native),
                sp1_zkvm_execution: Box::new(pv_sp1_execute),
            });
        }

        info!(
            public_inputs = ?pv_sp1_execute,
            "Successfully executed the PP program locally"
        );

        let request = prover_executor::Request {
            stdin,
            proof_type: prover_executor::ProofType::Plonk,
        };
        let expected_mode = match request.proof_type {
            prover_executor::ProofType::Plonk => ProofMode::Plonk,
            prover_executor::ProofType::Stark => ProofMode::Compressed,
        };
        info!("Sending the Proof generation request to the agglayer-prover service...");
        // Check if fail points are active and log warnings
        if fail::eval(
            "notifier::certifier::certify::prover_service_timeout",
            |_| true,
        )
        .unwrap_or(false)
        {
            warn!("FAIL POINT ACTIVE: Simulating ProverService timeout");
            return Err(CertificationError::ProverFailed("Timeout".to_string()));
        }
        let mut prover = self.prover.for_network(certificate.network_id);
        let prover_response = prover
            .ready()
            .await
            .map_err(|error| {
                warn!("Prover executor isn't ready: {:?}", error);
                CertificationError::ProverReturnedUnspecifiedError
            })?
            .call(request)
            .await
            .map_err(|source_error| {
                debug!("Failed to generate the p-proof: {:?}", source_error);
                if let Some(error) = source_error.downcast_ref::<prover_executor::Error>() {
                    error!("Failed to generate proof: {}", error);

                    CertificationError::ProverFailed(error.to_string())
                } else {
                    error!("Failed to generate proof: {:?}", source_error);

                    CertificationError::InternalError(source_error.to_string())
                }
            })?;

        let proof = Proof::SP1(prover_response.proof);
        debug!("Proof successfully generated!");

        let Proof::SP1(ref proof_to_verify) = proof;

        debug!("Verifying the generated p-proof...");

        if let Err(error) = Self::verify_proof(verifier, &verifying_key, proof_to_verify).await {
            error!("Failed to verify the p-proof: {:?}", error);
            match error.downcast::<SP1VerificationError>() {
                Ok(error) => Err(CertificationError::ProofVerificationFailed {
                    source: error.into(),
                }),
                Err(error) => Err(CertificationError::Other(error)),
            }
        } else {
            Self::check_proof_matches_local_execution(
                proof_to_verify,
                expected_mode,
                pv_sp1_execute,
            )
            .inspect_err(|error| error!(?error, "Rejected the verified proof from the prover"))?;

            info!("Successfully generated and verified the p-proof!");

            // TODO: Check if the key already exists
            pending_store
                .insert_generated_proof_async(certificate_id, proof)
                .await?;

            // Prune the SMTs of the state
            state
                .prune_stale_nodes()
                .map_err(|e| CertificationError::InternalError(e.to_string()))?;

            Ok(CertifierOutput {
                certificate,
                height,
                new_state: state,
                network: multi_batch_header.origin_network,
                new_pp_root,
            })
        }
    }

    async fn witness_generation(
        &self,
        certificate: &Certificate,
        state: &mut LocalNetworkStateData,
        certificate_tx_hash: Option<Digest>,
    ) -> Result<(MultiBatchHeader, LocalNetworkState, PessimisticProofOutput), CertificationError>
    {
        // Fetch all the necessary context from the L1
        let ctx_from_l1 = self
            .fetch_l1_context(certificate, certificate_tx_hash)
            .await?;

        debug!("Context fetched from the L1: {ctx_from_l1:?}");

        let initial_state = LocalNetworkState::from(state.clone());

        let multi_batch_header = state
            .apply_certificate(certificate, ctx_from_l1)
            .map_err(|source| CertificationError::Types { source })?;

        let aggchain_hash_values = AggchainHashValues::from(&multi_batch_header.aggchain_data);

        debug!(
            "Unrolled aggchain data values: {:?}",
            multi_batch_header.aggchain_data
        );
        debug!("Unrolled aggchain hash values: {:?}", aggchain_hash_values);
        debug!(
            "Aggchain hash computed by the agglayer node and PP: {:?}",
            aggchain_hash_values.hash()
        );

        let targets_witness_generation: StateCommitment = {
            let ns: LocalNetworkState = state.clone().into();
            NetworkState::from(ns).get_state_commitment()
        };

        // Perform the native PP execution without the STARK verification in
        // order to cross check the target roots.
        let (pv, targets_native_execution) = tokio::task::spawn_blocking({
            let initial_state = initial_state.clone();
            let multi_batch_header = multi_batch_header.clone();
            move || generate_pessimistic_proof(initial_state.into(), &multi_batch_header)
        })
        .await
        .map_err(|e| CertificationError::InternalError(e.to_string()))?
        .map_err(|source| CertificationError::NativeExecutionFailed { source })?;

        // Check the certificate aggchain hash matches the one stored in L1
        if !matches!(certificate.aggchain_data, AggchainData::ECDSA { .. }) {
            let rollup_address = self
                .l1_rpc
                .get_rollup_contract_address(certificate.network_id.to_u32())
                .await
                .map_err(CertificationError::RollupContractAddressNotFound)?;

            let l1_aggchain_hash = self
                .l1_rpc
                .get_aggchain_hash(
                    rollup_address,
                    certificate.custom_chain_data.clone().into(),
                    certificate_tx_hash.map(|digest| digest.0.into()),
                )
                .await
                .map_err(CertificationError::UnableToFindAggchainHash)?
                .into();

            let computed_aggchain_hash = multi_batch_header.aggchain_data.aggchain_hash();
            if l1_aggchain_hash != computed_aggchain_hash {
                return Err(CertificationError::AggchainHashMismatch {
                    from_l1: l1_aggchain_hash,
                    from_certificate: computed_aggchain_hash,
                });
            }
        }

        // Verify that the public values used in the aggchain proof match the
        // ones computed during witness generation.
        let pv_params_from_proof = match &certificate.aggchain_data {
            AggchainData::Generic {
                public_values,
                aggchain_params,
                ..
            } => public_values
                .as_ref()
                .map(|v| (v.as_ref(), aggchain_params)),
            AggchainData::MultisigAndAggchainProof { aggchain_proof, .. } => aggchain_proof
                .public_values
                .as_ref()
                .map(|v| (v.as_ref(), &aggchain_proof.aggchain_params)),
            AggchainData::ECDSA { .. } => None,
            AggchainData::MultisigOnly { .. } => None,
        };

        if let Some((pv_from_proof, aggchain_params)) = pv_params_from_proof {
            debug!("Public values expected by the certificate's aggchain-proof: {pv_from_proof:?}");

            let pv_from_pp_witness = AggchainProofPublicValues {
                prev_local_exit_root: initial_state.exit_tree.get_root(),
                new_local_exit_root: targets_native_execution.exit_root.into(),
                l1_info_root: multi_batch_header.l1_info_root,
                origin_network: multi_batch_header.origin_network,
                commit_imported_bridge_exits: ImportedBridgeExitCommitmentValues {
                    claims: multi_batch_header
                        .imported_bridge_exits
                        .iter()
                        .map(|(exit, _)| exit.to_indexed_exit_hash())
                        .collect(),
                }
                .commitment(ImportedBridgeExitCommitmentVersion::V3),
                aggchain_params: *aggchain_params,
            };

            if pv_from_proof != &pv_from_pp_witness {
                error!("Mismatch on the aggchain proof public values.");
                return Err(CertificationError::AggchainProofPublicValuesMismatch {
                    from_proof: Box::new(pv_from_proof.clone()),
                    from_witness: Box::new(pv_from_pp_witness),
                });
            }
        }

        if targets_witness_generation != targets_native_execution {
            return Err(CertificationError::StateCommitmentMismatch {
                witness_generation: Box::new(targets_witness_generation),
                native_execution: Box::new(targets_native_execution),
            });
        }

        Ok((multi_batch_header, initial_state, pv))
    }
}
