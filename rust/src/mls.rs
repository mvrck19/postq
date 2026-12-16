use std::collections::HashMap;

use anyhow::{anyhow, Context, Result};
use openmls::prelude::tls_codec::{Deserialize as TlsDeserialize, Serialize as TlsSerialize};
use openmls::prelude::*;
use openmls_basic_credential::SignatureKeyPair;
use openmls_rust_crypto::OpenMlsRustCrypto;

use crate::protocol::ChatPayload;

/// Hybrid Post-Quantum ciphersuite:
/// ML-KEM-768 + X25519 (X-Wing), AES-256-GCM, SHA-384, Ed25519.
pub const POSTQ_CIPHERSUITE: Ciphersuite =
    Ciphersuite::MLS_128_MLKEM768X25519_AES256GCM_SHA384_Ed25519;

pub struct MlsEngine {
    provider: OpenMlsRustCrypto,
    credential_with_key: CredentialWithKey,
    signer: SignatureKeyPair,
    groups: HashMap<Vec<u8>, MlsGroup>,
}

impl MlsEngine {
    /// Initialize a new OpenMLS engine with a freshly generated Ed25519 identity.
    pub fn new(identity_bytes: Vec<u8>) -> Result<Self> {
        let provider = OpenMlsRustCrypto::default();
        let credential = BasicCredential::new(identity_bytes);
        let signature_keys = SignatureKeyPair::new(POSTQ_CIPHERSUITE.signature_algorithm())
            .context("generate MLS signature keypair")?;
        signature_keys
            .store(provider.storage())
            .map_err(|e| anyhow!("store signature keys: {e:?}"))?;

        let credential_with_key = CredentialWithKey {
            credential: credential.into(),
            signature_key: signature_keys.public().into(),
        };

        Ok(Self {
            provider,
            credential_with_key,
            signer: signature_keys,
            groups: HashMap::new(),
        })
    }

    /// Generate a fresh post-quantum KeyPackage to include in an invite bundle.
    pub fn create_key_package_bytes(&self) -> Result<Vec<u8>> {
        let bundle = KeyPackage::builder()
            .build(
                POSTQ_CIPHERSUITE,
                &self.provider,
                &self.signer,
                self.credential_with_key.clone(),
            )
            .map_err(|e| anyhow!("build key package: {e:?}"))?;

        let kp_in: KeyPackageIn = bundle.key_package().clone().into();
        kp_in
            .tls_serialize_detached()
            .context("serialize key package")
    }

    /// Create a 1-on-1 MLS group with a peer using their KeyPackage bytes.
    /// Returns `(group_id_bytes, welcome_message_bytes)`.
    pub fn create_group_with_peer(&mut self, peer_kp_bytes: &[u8]) -> Result<(Vec<u8>, Vec<u8>)> {
        let peer_kp_in = KeyPackageIn::tls_deserialize_exact(peer_kp_bytes)
            .context("deserialize peer KeyPackage")?;
        let peer_kp = peer_kp_in
            .validate(self.provider.crypto(), ProtocolVersion::Mls10)
            .map_err(|e| anyhow!("validate peer KeyPackage: {e:?}"))?;

        let create_config = MlsGroupCreateConfig::builder()
            .ciphersuite(POSTQ_CIPHERSUITE)
            .use_ratchet_tree_extension(true)
            .build();

        let mut group = MlsGroup::new(
            &self.provider,
            &self.signer,
            &create_config,
            self.credential_with_key.clone(),
        )
        .map_err(|e| anyhow!("create MLS group: {e:?}"))?;

        let (_commit_out, welcome_out, _group_info) = group
            .add_members(&self.provider, &self.signer, &[peer_kp])
            .map_err(|e| anyhow!("add peer to MLS group: {e:?}"))?;

        group
            .merge_pending_commit(&self.provider)
            .map_err(|e| anyhow!("merge pending commit: {e:?}"))?;

        let group_id = group.group_id().as_slice().to_vec();
        let welcome_bytes = welcome_out
            .tls_serialize_detached()
            .context("serialize Welcome message")?;

        self.groups.insert(group_id.clone(), group);
        Ok((group_id, welcome_bytes))
    }

    /// Join a 1-on-1 MLS group from a Welcome message received over Iroh.
    pub fn join_group_from_welcome(&mut self, welcome_bytes: &[u8]) -> Result<Vec<u8>> {
        let mls_msg_in = MlsMessageIn::tls_deserialize_exact(welcome_bytes)
            .context("deserialize Welcome MlsMessageIn")?;

        let welcome = match mls_msg_in.extract() {
            MlsMessageBodyIn::Welcome(w) => w,
            _ => return Err(anyhow!("expected Welcome message body")),
        };

        let join_config = MlsGroupJoinConfig::builder()
            .use_ratchet_tree_extension(true)
            .build();

        let staged = StagedWelcome::new_from_welcome(&self.provider, &join_config, welcome, None)
            .map_err(|e| anyhow!("stage Welcome: {e:?}"))?;

        let group = staged
            .into_group(&self.provider)
            .map_err(|e| anyhow!("join MLS group from Welcome: {e:?}"))?;

        let group_id = group.group_id().as_slice().to_vec();
        self.groups.insert(group_id.clone(), group);
        Ok(group_id)
    }

    /// Encrypt a ChatPayload for the specified MLS group.
    pub fn encrypt_payload(&mut self, group_id: &[u8], payload: &ChatPayload) -> Result<Vec<u8>> {
        let group = self
            .groups
            .get_mut(group_id)
            .ok_or_else(|| anyhow!("unknown MLS group"))?;

        let plaintext = serde_json::to_vec(payload).context("serialize ChatPayload")?;
        let msg_out = group
            .create_message(&self.provider, &self.signer, &plaintext)
            .map_err(|e| anyhow!("encrypt MLS message: {e:?}"))?;

        msg_out
            .tls_serialize_detached()
            .context("serialize MlsMessageOut")
    }

    /// Decrypt an incoming OpenMLS message and return the ChatPayload if it's an application message.
    pub fn decrypt_message(
        &mut self,
        group_id: &[u8],
        mls_message_bytes: &[u8],
    ) -> Result<Option<ChatPayload>> {
        let group = self
            .groups
            .get_mut(group_id)
            .ok_or_else(|| anyhow!("unknown MLS group"))?;

        let mls_msg_in = MlsMessageIn::tls_deserialize_exact(mls_message_bytes)
            .context("deserialize MlsMessageIn")?;

        let protocol_msg: ProtocolMessage = mls_msg_in
            .try_into_protocol_message()
            .map_err(|e| anyhow!("not a protocol message: {e:?}"))?;

        let processed = group
            .process_message(&self.provider, protocol_msg)
            .map_err(|e| anyhow!("process MLS message: {e:?}"))?;

        match processed.into_content() {
            ProcessedMessageContent::ApplicationMessage(app_msg) => {
                let payload: ChatPayload = serde_json::from_slice(&app_msg.into_bytes())
                    .context("deserialize ChatPayload")?;
                Ok(Some(payload))
            }
            ProcessedMessageContent::StagedCommitMessage(staged_commit) => {
                group
                    .merge_staged_commit(&self.provider, *staged_commit)
                    .map_err(|e| anyhow!("merge staged commit: {e:?}"))?;
                Ok(None)
            }
            ProcessedMessageContent::ProposalMessage(proposal) => {
                group
                    .store_pending_proposal(self.provider.storage(), *proposal)
                    .map_err(|e| anyhow!("store pending proposal: {e:?}"))?;
                Ok(None)
            }
            ProcessedMessageContent::ExternalJoinProposalMessage(_)
            | ProcessedMessageContent::OwnPendingCommit
            | ProcessedMessageContent::OwnPrivateMessage => Ok(None),
        }
    }

    /// Derive a Signal-style 60-digit safety number (12 blocks of 5 digits)
    /// from the post-quantum MLS group's exported secret. Both peers derive the exact same number.
    pub fn safety_number(&self, group_id: &[u8]) -> Result<String> {
        let group = self
            .groups
            .get(group_id)
            .ok_or_else(|| anyhow!("unknown MLS group"))?;

        let secret = group
            .export_secret(self.provider.crypto(), "postq-safety-number-v1", &[], 24)
            .map_err(|e| anyhow!("export safety number secret: {e:?}"))?;

        let mut blocks = Vec::with_capacity(12);
        for chunk in secret.chunks_exact(2) {
            let val = u16::from_be_bytes([chunk[0], chunk[1]]) as u32 % 100_000;
            blocks.push(format!("{val:05}"));
        }
        Ok(blocks.join(" "))
    }
}
