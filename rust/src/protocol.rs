use anyhow::{bail, Context, Result};
use serde::{Deserialize, Serialize};

/// ALPN identifier for PostQ peer-to-peer QUIC streams.
pub const POSTQ_ALPN: &[u8] = b"postq/mls/1";

/// Maximum wire frame size (16 MiB) to accommodate voice notes safely.
pub const MAX_FRAME_BYTES: usize = 16 * 1024 * 1024;

/// A compact invite bundle (display name + Iroh address only) so QR codes stay tiny and easy to scan.
/// The post-quantum OpenMLS KeyPackage is exchanged live over the Iroh connection during pairing.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct InviteBundle {
    pub display_name: String,
    pub endpoint_addr: iroh::EndpointAddr,
}

/// Wire-level frames exchanged over an Iroh P2P stream.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub enum WireMessage {
    /// Sent by the peer who scans/pastes an invite: includes their fresh PQ OpenMLS KeyPackage.
    PairRequest {
        sender_name: String,
        sender_addr: iroh::EndpointAddr,
        key_package_bytes: Vec<u8>,
    },
    /// Sent back on the same bidirectional stream: establishes the 1-on-1 PQ OpenMLS group.
    PairWelcome {
        sender_name: String,
        sender_addr: iroh::EndpointAddr,
        group_id: Vec<u8>,
        welcome_bytes: Vec<u8>,
    },
    /// An OpenMLS-encrypted application message (text or voice note).
    MlsApplication {
        group_id: Vec<u8>,
        mls_message_bytes: Vec<u8>,
    },
}

/// Application payload encrypted inside an OpenMLS PrivateMessage.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub enum ChatPayload {
    Text {
        id: String,
        text: String,
        timestamp_ms: i64,
    },
    Voice {
        id: String,
        transcript: String,
        lang: String,
        duration_ms: u32,
        audio_mime: String,
        audio_bytes: Vec<u8>,
        timestamp_ms: i64,
    },
}

pub async fn write_frame(send: &mut iroh::endpoint::SendStream, msg: &WireMessage) -> Result<()> {
    let bytes = serde_json::to_vec(msg).context("serialize WireMessage")?;
    if bytes.len() > MAX_FRAME_BYTES {
        bail!("frame exceeds maximum size ({} bytes)", bytes.len());
    }
    let len = (bytes.len() as u32).to_be_bytes();
    send.write_all(&len).await.context("write frame length")?;
    send.write_all(&bytes).await.context("write frame body")?;
    send.finish().context("finish send stream")?;
    Ok(())
}

pub async fn read_frame(recv: &mut iroh::endpoint::RecvStream) -> Result<WireMessage> {
    let mut len_buf = [0u8; 4];
    recv.read_exact(&mut len_buf)
        .await
        .context("read frame length")?;
    let len = u32::from_be_bytes(len_buf) as usize;
    if len == 0 || len > MAX_FRAME_BYTES {
        bail!("invalid frame length: {len}");
    }
    let mut buf = vec![0u8; len];
    recv.read_exact(&mut buf).await.context("read frame body")?;
    let msg: WireMessage = serde_json::from_slice(&buf).context("deserialize WireMessage")?;
    Ok(msg)
}
