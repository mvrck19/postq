use std::sync::{Arc, Mutex};
use std::time::{SystemTime, UNIX_EPOCH};

use anyhow::{anyhow, Context, Result};
use base64::engine::general_purpose::URL_SAFE_NO_PAD;
use base64::Engine;
use iroh::endpoint::presets;
use iroh::{Endpoint, EndpointAddr};
use tokio::sync::broadcast;

use crate::mls::MlsEngine;
use crate::protocol::{
    read_frame, write_frame, ChatPayload, InviteBundle, WireMessage, POSTQ_ALPN,
};
use crate::storage::{ContactRecord, MessageRecord, Storage};

const INVITE_PREFIX: &str = "postq1:";

#[derive(Debug, Clone)]
pub enum NodeEvent {
    PeerPaired(ContactRecord),
    MessageReceived(MessageRecord),
}

struct NodeInner {
    display_name: String,
    endpoint: Endpoint,
    mls: Mutex<MlsEngine>,
    storage: Mutex<Storage>,
    events_tx: broadcast::Sender<NodeEvent>,
}

#[derive(Clone)]
pub struct PostQNode {
    inner: Arc<NodeInner>,
}

impl PostQNode {
    /// Start a PostQ peer-to-peer node backed by Iroh + OpenMLS (post-quantum) + SQLite.
    /// Set `use_relays = true` for real internet/mobile use (N0 relays + hole punching),
    /// or `false` for local/offline testing.
    pub async fn start(display_name: String, db_path: &str, use_relays: bool) -> Result<Self> {
        let endpoint = if use_relays {
            Endpoint::builder(presets::N0)
                .alpns(vec![POSTQ_ALPN.to_vec()])
                .bind()
                .await
                .context("bind Iroh endpoint (N0)")?
        } else {
            Endpoint::builder(presets::Minimal)
                .alpns(vec![POSTQ_ALPN.to_vec()])
                .bind()
                .await
                .context("bind Iroh endpoint (Minimal)")?
        };

        let my_id = endpoint.id().to_string();
        let mls = MlsEngine::new(my_id.into_bytes())?;
        let storage = Storage::open(db_path)?;
        let (events_tx, _) = broadcast::channel(128);

        let node = Self {
            inner: Arc::new(NodeInner {
                display_name,
                endpoint,
                mls: Mutex::new(mls),
                storage: Mutex::new(storage),
                events_tx,
            }),
        };

        node.spawn_accept_loop();
        Ok(node)
    }

    pub fn peer_id(&self) -> String {
        self.inner.endpoint.id().to_string()
    }

    pub fn display_name(&self) -> String {
        self.inner.display_name.clone()
    }

    pub fn subscribe(&self) -> broadcast::Receiver<NodeEvent> {
        self.inner.events_tx.subscribe()
    }

    /// Generate a compact, reusable shareable invite string (for QR code or link)
    /// containing only our display name and Iroh address.
    pub fn create_invite_code(&self) -> Result<String> {
        let bundle = InviteBundle {
            display_name: self.inner.display_name.clone(),
            endpoint_addr: self.inner.endpoint.addr(),
        };

        let json = serde_json::to_vec(&bundle).context("serialize InviteBundle")?;
        Ok(format!("{INVITE_PREFIX}{}", URL_SAFE_NO_PAD.encode(json)))
    }

    /// Accept a friend's invite code: connects over Iroh, sends a fresh post-quantum
    /// OpenMLS KeyPackage, receives the Welcome reply, joins the PQ MLS group, and saves the contact.
    pub async fn accept_invite(&self, invite_code: &str) -> Result<ContactRecord> {
        let encoded = invite_code
            .trim()
            .strip_prefix(INVITE_PREFIX)
            .ok_or_else(|| anyhow!("invalid invite code prefix"))?;
        let json = URL_SAFE_NO_PAD
            .decode(encoded)
            .context("decode invite base64")?;
        let bundle: InviteBundle =
            serde_json::from_slice(&json).context("deserialize InviteBundle")?;

        let kp_bytes = {
            let mls = self
                .inner
                .mls
                .lock()
                .map_err(|_| anyhow!("mls lock poisoned"))?;
            mls.create_key_package_bytes()?
        };

        let conn = self
            .inner
            .endpoint
            .connect(bundle.endpoint_addr.clone(), POSTQ_ALPN)
            .await
            .context("connect to peer over Iroh")?;

        let (mut send, mut recv) = conn.open_bi().await.context("open bi pairing stream")?;
        let req = WireMessage::PairRequest {
            sender_name: self.inner.display_name.clone(),
            sender_addr: self.inner.endpoint.addr(),
            key_package_bytes: kp_bytes,
        };
        write_frame(&mut send, &req).await?;

        let reply = read_frame(&mut recv).await.context("read PairWelcome")?;
        let (peer_name, peer_addr, welcome_bytes) = match reply {
            WireMessage::PairWelcome {
                sender_name,
                sender_addr,
                group_id: _,
                welcome_bytes,
            } => (sender_name, sender_addr, welcome_bytes),
            _ => return Err(anyhow!("unexpected pairing reply from peer")),
        };

        let (group_id, safety_number) = {
            let mut mls = self
                .inner
                .mls
                .lock()
                .map_err(|_| anyhow!("mls lock poisoned"))?;
            let gid = mls.join_group_from_welcome(&welcome_bytes)?;
            let safety = mls.safety_number(&gid)?;
            (gid, safety)
        };

        let contact = ContactRecord {
            peer_id: peer_addr.id.to_string(),
            display_name: peer_name,
            endpoint_addr_json: serde_json::to_string(&peer_addr)?,
            group_id_hex: hex::encode(&group_id),
            safety_number,
        };

        {
            let storage = self
                .inner
                .storage
                .lock()
                .map_err(|_| anyhow!("storage lock poisoned"))?;
            storage.upsert_contact(&contact)?;
        }

        let _ = self
            .inner
            .events_tx
            .send(NodeEvent::PeerPaired(contact.clone()));
        Ok(contact)
    }

    pub fn list_contacts(&self) -> Result<Vec<ContactRecord>> {
        let storage = self
            .inner
            .storage
            .lock()
            .map_err(|_| anyhow!("storage lock poisoned"))?;
        storage.list_contacts()
    }

    pub fn get_messages(&self, peer_id: &str) -> Result<Vec<MessageRecord>> {
        let storage = self
            .inner
            .storage
            .lock()
            .map_err(|_| anyhow!("storage lock poisoned"))?;
        storage.get_messages(peer_id)
    }

    pub fn update_message_transcript(&self, id: &str, text: &str, lang: &str) -> Result<()> {
        let storage = self
            .inner
            .storage
            .lock()
            .map_err(|_| anyhow!("storage lock poisoned"))?;
        storage.update_message_transcript(id, text, lang)
    }

    pub fn get_safety_number(&self, peer_id: &str) -> Result<String> {
        let storage = self
            .inner
            .storage
            .lock()
            .map_err(|_| anyhow!("storage lock poisoned"))?;
        let contact = storage
            .get_contact(peer_id)?
            .ok_or_else(|| anyhow!("unknown peer: {peer_id}"))?;
        Ok(contact.safety_number)
    }

    /// Encrypt and send a text message to a paired peer.
    pub async fn send_text(&self, peer_id: &str, text: String) -> Result<MessageRecord> {
        let now = now_ms();
        let id = format!("msg-{now}-{}", rand_suffix());
        let payload = ChatPayload::Text {
            id: id.clone(),
            text: text.clone(),
            timestamp_ms: now,
        };

        self.send_chat_payload(peer_id, &payload).await?;

        let record = MessageRecord {
            id,
            peer_id: peer_id.to_string(),
            is_outgoing: true,
            kind: "text".to_string(),
            text,
            lang: None,
            duration_ms: None,
            audio_mime: None,
            audio_bytes: None,
            timestamp_ms: now,
        };

        {
            let storage = self
                .inner
                .storage
                .lock()
                .map_err(|_| anyhow!("storage lock poisoned"))?;
            storage.insert_message(&record)?;
        }
        Ok(record)
    }

    /// Encrypt and send a voice note + its on-device transcript to a paired peer.
    pub async fn send_voice(
        &self,
        peer_id: &str,
        transcript: String,
        lang: String,
        duration_ms: u32,
        audio_mime: String,
        audio_bytes: Vec<u8>,
    ) -> Result<MessageRecord> {
        let now = now_ms();
        let id = format!("voice-{now}-{}", rand_suffix());
        let payload = ChatPayload::Voice {
            id: id.clone(),
            transcript: transcript.clone(),
            lang: lang.clone(),
            duration_ms,
            audio_mime: audio_mime.clone(),
            audio_bytes: audio_bytes.clone(),
            timestamp_ms: now,
        };

        self.send_chat_payload(peer_id, &payload).await?;

        let record = MessageRecord {
            id,
            peer_id: peer_id.to_string(),
            is_outgoing: true,
            kind: "voice".to_string(),
            text: transcript,
            lang: Some(lang),
            duration_ms: Some(duration_ms),
            audio_mime: Some(audio_mime),
            audio_bytes: Some(audio_bytes),
            timestamp_ms: now,
        };

        {
            let storage = self
                .inner
                .storage
                .lock()
                .map_err(|_| anyhow!("storage lock poisoned"))?;
            storage.insert_message(&record)?;
        }
        Ok(record)
    }

    async fn send_chat_payload(&self, peer_id: &str, payload: &ChatPayload) -> Result<()> {
        let contact = {
            let storage = self
                .inner
                .storage
                .lock()
                .map_err(|_| anyhow!("storage lock poisoned"))?;
            storage
                .get_contact(peer_id)?
                .ok_or_else(|| anyhow!("unknown peer: {peer_id}"))?
        };

        let group_id = hex::decode(&contact.group_id_hex).context("decode group_id hex")?;
        let peer_addr: EndpointAddr =
            serde_json::from_str(&contact.endpoint_addr_json).context("parse peer EndpointAddr")?;

        let mls_bytes = {
            let mut mls = self
                .inner
                .mls
                .lock()
                .map_err(|_| anyhow!("mls lock poisoned"))?;
            mls.encrypt_payload(&group_id, payload)?
        };

        let wire = WireMessage::MlsApplication {
            group_id,
            mls_message_bytes: mls_bytes,
        };

        self.send_wire(&peer_addr, &wire).await
    }

    async fn send_wire(&self, peer_addr: &EndpointAddr, msg: &WireMessage) -> Result<()> {
        let conn = self
            .inner
            .endpoint
            .connect(peer_addr.clone(), POSTQ_ALPN)
            .await
            .context("connect to peer over Iroh")?;

        let mut send = conn.open_uni().await.context("open uni stream")?;
        write_frame(&mut send, msg).await?;
        let _ = send.stopped().await;
        Ok(())
    }

    fn spawn_accept_loop(&self) {
        let inner = Arc::clone(&self.inner);
        tokio::spawn(async move {
            while let Some(incoming) = inner.endpoint.accept().await {
                let inner_conn = Arc::clone(&inner);
                tokio::spawn(async move {
                    if let Ok(conn) = incoming.await {
                        // Spawn handler for bidirectional pairing streams (PairRequest -> PairWelcome)
                        let inner_bi = Arc::clone(&inner_conn);
                        let conn_bi = conn.clone();
                        tokio::spawn(async move {
                            while let Ok((mut send, mut recv)) = conn_bi.accept_bi().await {
                                if let Ok(wire) = read_frame(&mut recv).await {
                                    if let Ok(Some(reply)) =
                                        handle_incoming_bi(&inner_bi, wire)
                                    {
                                        let _ = write_frame(&mut send, &reply).await;
                                        let _ = send.stopped().await;
                                    }
                                }
                            }
                        });

                        // Handle unidirectional message streams (MlsApplication)
                        while let Ok(mut recv) = conn.accept_uni().await {
                            if let Ok(wire) = read_frame(&mut recv).await {
                                let _ = handle_incoming_uni(&inner_conn, wire);
                            }
                        }
                    }
                });
            }
        });
    }

    pub async fn close(&self) {
        self.inner.endpoint.close().await;
    }
}

fn handle_incoming_bi(inner: &NodeInner, wire: WireMessage) -> Result<Option<WireMessage>> {
    match wire {
        WireMessage::PairRequest {
            sender_name,
            sender_addr,
            key_package_bytes,
        } => {
            let (group_id, welcome_bytes, safety_number) = {
                let mut mls = inner.mls.lock().map_err(|_| anyhow!("mls lock poisoned"))?;
                let (gid, welcome) = mls.create_group_with_peer(&key_package_bytes)?;
                let safety = mls.safety_number(&gid)?;
                (gid, welcome, safety)
            };

            let contact = ContactRecord {
                peer_id: sender_addr.id.to_string(),
                display_name: sender_name,
                endpoint_addr_json: serde_json::to_string(&sender_addr)?,
                group_id_hex: hex::encode(&group_id),
                safety_number,
            };

            {
                let storage = inner
                    .storage
                    .lock()
                    .map_err(|_| anyhow!("storage lock poisoned"))?;
                storage.upsert_contact(&contact)?;
            }

            let _ = inner.events_tx.send(NodeEvent::PeerPaired(contact));

            Ok(Some(WireMessage::PairWelcome {
                sender_name: inner.display_name.clone(),
                sender_addr: inner.endpoint.addr(),
                group_id,
                welcome_bytes,
            }))
        }
        _ => Ok(None),
    }
}

fn handle_incoming_uni(inner: &NodeInner, wire: WireMessage) -> Result<()> {
    if let WireMessage::MlsApplication {
        group_id,
        mls_message_bytes,
    } = wire
    {
        let maybe_payload = {
            let mut mls = inner.mls.lock().map_err(|_| anyhow!("mls lock poisoned"))?;
            mls.decrypt_message(&group_id, &mls_message_bytes)?
        };

        if let Some(payload) = maybe_payload {
            let group_id_hex = hex::encode(&group_id);
            let peer_id = {
                let storage = inner
                    .storage
                    .lock()
                    .map_err(|_| anyhow!("storage lock poisoned"))?;
                storage
                    .find_peer_by_group_id(&group_id_hex)?
                    .unwrap_or_else(|| group_id_hex.clone())
            };

            let record = match payload {
                ChatPayload::Text {
                    id,
                    text,
                    timestamp_ms,
                } => MessageRecord {
                    id,
                    peer_id,
                    is_outgoing: false,
                    kind: "text".to_string(),
                    text,
                    lang: None,
                    duration_ms: None,
                    audio_mime: None,
                    audio_bytes: None,
                    timestamp_ms,
                },
                ChatPayload::Voice {
                    id,
                    transcript,
                    lang,
                    duration_ms,
                    audio_mime,
                    audio_bytes,
                    timestamp_ms,
                } => MessageRecord {
                    id,
                    peer_id,
                    is_outgoing: false,
                    kind: "voice".to_string(),
                    text: transcript,
                    lang: Some(lang),
                    duration_ms: Some(duration_ms),
                    audio_mime: Some(audio_mime),
                    audio_bytes: Some(audio_bytes),
                    timestamp_ms,
                },
            };

            {
                let storage = inner
                    .storage
                    .lock()
                    .map_err(|_| anyhow!("storage lock poisoned"))?;
                storage.insert_message(&record)?;
            }

            let _ = inner.events_tx.send(NodeEvent::MessageReceived(record));
        }
    }
    Ok(())
}

fn now_ms() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as i64)
        .unwrap_or(0)
}

fn rand_suffix() -> u32 {
    let nanos = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.subsec_nanos())
        .unwrap_or(42);
    nanos ^ 0xA5A5_5A5A
}

#[cfg(test)]
mod tests {
    use super::*;
    use tokio::time::{timeout, Duration};

    #[tokio::test]
    async fn two_peers_pair_and_exchange_pq_encrypted_text_and_voice() {
        let alice = PostQNode::start("Alice".into(), ":memory:", false)
            .await
            .expect("start Alice");
        let bob = PostQNode::start("Bob".into(), ":memory:", false)
            .await
            .expect("start Bob");

        let mut alice_events = alice.subscribe();
        let mut bob_events = bob.subscribe();

        // 1. Alice creates a compact invite code (small enough for an easy-to-scan QR code!)
        let invite = alice.create_invite_code().expect("create invite");
        assert!(
            invite.len() < 600,
            "invite code should stay compact for QR codes, got {} bytes",
            invite.len()
        );

        // 2. Bob accepts the invite -> exchanges PQ KeyPackage over Iroh bi-stream & joins MLS group
        let bob_contact = bob.accept_invite(&invite).await.expect("Bob accepts invite");
        assert_eq!(bob_contact.display_name, "Alice");

        // 3. Alice receives PairRequest, creates the PQ MLS group, and emits PeerPaired
        let alice_paired = timeout(Duration::from_secs(10), alice_events.recv())
            .await
            .expect("timed out waiting for Alice PairRequest")
            .expect("alice event");
        let alice_contact = match alice_paired {
            NodeEvent::PeerPaired(c) => c,
            other => panic!("expected PeerPaired, got {other:?}"),
        };
        assert_eq!(alice_contact.display_name, "Bob");

        // 4. Both peers must derive the exact same 60-digit post-quantum safety number!
        assert_eq!(alice_contact.safety_number, bob_contact.safety_number);
        assert_eq!(alice_contact.safety_number.split(' ').count(), 12);

        // 5. Bob sends a PQ-encrypted text message to Alice
        bob.send_text(&bob_contact.peer_id, "Hello from quantum-safe P2P!".into())
            .await
            .expect("Bob sends text");

        let alice_msg_evt = timeout(Duration::from_secs(10), alice_events.recv())
            .await
            .expect("timed out waiting for Alice text")
            .expect("alice text event");
        match alice_msg_evt {
            NodeEvent::MessageReceived(m) => {
                assert_eq!(m.kind, "text");
                assert_eq!(m.text, "Hello from quantum-safe P2P!");
                assert!(!m.is_outgoing);
            }
            other => panic!("expected MessageReceived, got {other:?}"),
        }

        // 6. Alice replies with a PQ-encrypted voice note + on-device transcript
        let fake_opus = vec![0x4F, 0x67, 0x67, 0x53, 0x00, 0x02];
        alice
            .send_voice(
                &alice_contact.peer_id,
                "Καλημέρα! Testing Greek voice transcription.".into(),
                "el-GR".into(),
                3200,
                "audio/ogg".into(),
                fake_opus.clone(),
            )
            .await
            .expect("Alice sends voice");

        // Drain Bob's own PeerPaired event first
        let _ = bob_events.recv().await;
        let bob_voice_evt = timeout(Duration::from_secs(10), bob_events.recv())
            .await
            .expect("timed out waiting for Bob voice")
            .expect("bob voice event");
        match bob_voice_evt {
            NodeEvent::MessageReceived(m) => {
                assert_eq!(m.kind, "voice");
                assert_eq!(m.text, "Καλημέρα! Testing Greek voice transcription.");
                assert_eq!(m.lang.as_deref(), Some("el-GR"));
                assert_eq!(m.duration_ms, Some(3200));
                assert_eq!(m.audio_bytes.as_deref(), Some(fake_opus.as_slice()));
            }
            other => panic!("expected MessageReceived voice, got {other:?}"),
        }

        alice.close().await;
        bob.close().await;
    }
}
