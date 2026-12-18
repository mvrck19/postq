use std::sync::OnceLock;

use anyhow::{anyhow, Result};
use tokio::sync::RwLock;

use crate::audio;
use crate::frb_generated::StreamSink;
use crate::node::{NodeEvent, PostQNode};
use crate::storage::{ContactRecord, MessageRecord};
use crate::stt;

static NODE: OnceLock<RwLock<Option<PostQNode>>> = OnceLock::new();

fn node_cell() -> &'static RwLock<Option<PostQNode>> {
    NODE.get_or_init(|| RwLock::new(None))
}

async fn get_node() -> Result<PostQNode> {
    let guard = node_cell().read().await;
    guard
        .as_ref()
        .cloned()
        .ok_or_else(|| anyhow!("PostQ node is not initialized yet"))
}

#[derive(Debug, Clone)]
pub struct UiContact {
    pub peer_id: String,
    pub display_name: String,
    pub safety_number: String,
}

impl From<ContactRecord> for UiContact {
    fn from(c: ContactRecord) -> Self {
        Self {
            peer_id: c.peer_id,
            display_name: c.display_name,
            safety_number: c.safety_number,
        }
    }
}

#[derive(Debug, Clone)]
pub struct UiMessage {
    pub id: String,
    pub peer_id: String,
    pub is_outgoing: bool,
    pub kind: String,
    pub text: String,
    pub lang: Option<String>,
    pub duration_ms: Option<u32>,
    pub audio_mime: Option<String>,
    pub audio_bytes: Option<Vec<u8>>,
    pub timestamp_ms: i64,
}

impl From<MessageRecord> for UiMessage {
    fn from(m: MessageRecord) -> Self {
        Self {
            id: m.id,
            peer_id: m.peer_id,
            is_outgoing: m.is_outgoing,
            kind: m.kind,
            text: m.text,
            lang: m.lang,
            duration_ms: m.duration_ms,
            audio_mime: m.audio_mime,
            audio_bytes: m.audio_bytes,
            timestamp_ms: m.timestamp_ms,
        }
    }
}

#[derive(Debug, Clone)]
pub struct UiEvent {
    pub event_type: String, // "peer_paired" or "message_received"
    pub contact: Option<UiContact>,
    pub message: Option<UiMessage>,
}

/// Start the local P2P + post-quantum OpenMLS node. Returns this device's Peer ID.
pub async fn init_node(display_name: String, db_path: String, use_relays: bool) -> Result<String> {
    let node = PostQNode::start(display_name, &db_path, use_relays).await?;
    let peer_id = node.peer_id();
    let mut guard = node_cell().write().await;
    if let Some(old) = guard.take() {
        old.close().await;
    }
    *guard = Some(node);
    Ok(peer_id)
}

/// Generate a shareable invite string (QR / link) containing our Iroh address + PQ KeyPackage.
pub async fn get_invite_code() -> Result<String> {
    let node = get_node().await?;
    node.create_invite_code()
}

/// Pair with a friend by pasting or scanning their invite code.
pub async fn accept_invite(invite_code: String) -> Result<UiContact> {
    let node = get_node().await?;
    let contact = node.accept_invite(&invite_code).await?;
    Ok(contact.into())
}

pub async fn list_contacts() -> Result<Vec<UiContact>> {
    let node = get_node().await?;
    Ok(node.list_contacts()?.into_iter().map(Into::into).collect())
}

pub async fn get_messages(peer_id: String) -> Result<Vec<UiMessage>> {
    let node = get_node().await?;
    Ok(node
        .get_messages(&peer_id)?
        .into_iter()
        .map(Into::into)
        .collect())
}

pub async fn update_message_transcript(
    message_id: String,
    transcript: String,
    lang: String,
) -> Result<()> {
    let node = get_node().await?;
    node.update_message_transcript(&message_id, &transcript, &lang)
}

pub async fn get_safety_number(peer_id: String) -> Result<String> {
    let node = get_node().await?;
    node.get_safety_number(&peer_id)
}

pub async fn send_text_message(peer_id: String, text: String) -> Result<UiMessage> {
    let node = get_node().await?;
    let msg = node.send_text(&peer_id, text).await?;
    Ok(msg.into())
}

pub async fn send_voice_message(
    peer_id: String,
    transcript: String,
    lang: String,
    duration_ms: u32,
    audio_mime: String,
    audio_bytes: Vec<u8>,
) -> Result<UiMessage> {
    let node = get_node().await?;
    let msg = node
        .send_voice(&peer_id, transcript, lang, duration_ms, audio_mime, audio_bytes)
        .await?;
    Ok(msg.into())
}

/// Subscribe to real-time incoming P2P events (new paired contacts and decrypted messages).
pub async fn subscribe_events(sink: StreamSink<UiEvent>) -> Result<()> {
    let node = get_node().await?;
    let mut rx = node.subscribe();
    tokio::spawn(async move {
        while let Ok(evt) = rx.recv().await {
            let ui_evt = match evt {
                NodeEvent::PeerPaired(c) => UiEvent {
                    event_type: "peer_paired".to_string(),
                    contact: Some(c.into()),
                    message: None,
                },
                NodeEvent::MessageReceived(m) => UiEvent {
                    event_type: "message_received".to_string(),
                    contact: None,
                    message: Some(m.into()),
                },
            };
            if sink.add(ui_evt).is_err() {
                break;
            }
        }
    });
    Ok(())
}

#[derive(Debug, Clone)]
pub struct UiRecordedAudio {
    pub wav_bytes: Vec<u8>,
    pub duration_ms: u32,
}

/// Start recording 16kHz mono PCM WAV audio in memory using Rust cpal.
pub fn start_voice_recording() -> Result<()> {
    audio::start_recording()
}

/// Get current normalized microphone level (0.0..1.0) for live waveform bars.
#[flutter_rust_bridge::frb(sync)]
pub fn get_voice_recording_level() -> f32 {
    audio::get_recording_level()
}

/// Stop recording and return 16kHz mono PCM WAV bytes + duration.
pub fn stop_voice_recording() -> Result<UiRecordedAudio> {
    let rec = audio::stop_recording()?;
    Ok(UiRecordedAudio {
        wav_bytes: rec.wav_bytes,
        duration_ms: rec.duration_ms,
    })
}

/// Cancel an active recording and discard captured audio.
pub fn cancel_voice_recording() -> Result<()> {
    audio::cancel_recording()
}

/// Transcribe 16kHz mono WAV bytes locally using whisper.cpp (GGML).
pub fn transcribe_wav_bytes(
    model_path: String,
    wav_bytes: Vec<u8>,
    lang: String,
) -> Result<String> {
    stt::transcribe_wav(&model_path, &wav_bytes, &lang)
}
