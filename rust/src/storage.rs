use anyhow::{Context, Result};
use rusqlite::{params, Connection};
use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ContactRecord {
    pub peer_id: String,
    pub display_name: String,
    pub endpoint_addr_json: String,
    pub group_id_hex: String,
    pub safety_number: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct MessageRecord {
    pub id: String,
    pub peer_id: String,
    pub is_outgoing: bool,
    pub kind: String, // "text" or "voice"
    pub text: String,
    pub lang: Option<String>,
    pub duration_ms: Option<u32>,
    pub audio_mime: Option<String>,
    pub audio_bytes: Option<Vec<u8>>,
    pub timestamp_ms: i64,
}

pub struct Storage {
    conn: Connection,
}

impl Storage {
    pub fn open(path: &str) -> Result<Self> {
        let conn = if path == ":memory:" {
            Connection::open_in_memory().context("open in-memory SQLite")?
        } else {
            Connection::open(path).with_context(|| format!("open SQLite at {path}"))?
        };

        conn.execute_batch(
            "
            CREATE TABLE IF NOT EXISTS contacts (
                peer_id TEXT PRIMARY KEY,
                display_name TEXT NOT NULL,
                endpoint_addr_json TEXT NOT NULL,
                group_id_hex TEXT NOT NULL,
                safety_number TEXT NOT NULL
            );

            CREATE TABLE IF NOT EXISTS messages (
                id TEXT PRIMARY KEY,
                peer_id TEXT NOT NULL,
                is_outgoing INTEGER NOT NULL,
                kind TEXT NOT NULL,
                text TEXT NOT NULL,
                lang TEXT,
                duration_ms INTEGER,
                audio_mime TEXT,
                audio_bytes BLOB,
                timestamp_ms INTEGER NOT NULL
            );
            ",
        )
        .context("initialize SQLite schema")?;

        Ok(Self { conn })
    }

    pub fn upsert_contact(&self, c: &ContactRecord) -> Result<()> {
        self.conn.execute(
            "INSERT OR REPLACE INTO contacts (peer_id, display_name, endpoint_addr_json, group_id_hex, safety_number)
             VALUES (?1, ?2, ?3, ?4, ?5)",
            params![
                c.peer_id,
                c.display_name,
                c.endpoint_addr_json,
                c.group_id_hex,
                c.safety_number
            ],
        )?;
        Ok(())
    }

    pub fn list_contacts(&self) -> Result<Vec<ContactRecord>> {
        let mut stmt = self.conn.prepare(
            "SELECT peer_id, display_name, endpoint_addr_json, group_id_hex, safety_number
             FROM contacts ORDER BY display_name ASC",
        )?;
        let rows = stmt.query_map([], |row| {
            Ok(ContactRecord {
                peer_id: row.get(0)?,
                display_name: row.get(1)?,
                endpoint_addr_json: row.get(2)?,
                group_id_hex: row.get(3)?,
                safety_number: row.get(4)?,
            })
        })?;

        let mut out = Vec::new();
        for r in rows {
            out.push(r?);
        }
        Ok(out)
    }

    pub fn get_contact(&self, peer_id: &str) -> Result<Option<ContactRecord>> {
        let mut stmt = self.conn.prepare(
            "SELECT peer_id, display_name, endpoint_addr_json, group_id_hex, safety_number
             FROM contacts WHERE peer_id = ?1",
        )?;
        let mut rows = stmt.query_map(params![peer_id], |row| {
            Ok(ContactRecord {
                peer_id: row.get(0)?,
                display_name: row.get(1)?,
                endpoint_addr_json: row.get(2)?,
                group_id_hex: row.get(3)?,
                safety_number: row.get(4)?,
            })
        })?;
        match rows.next() {
            Some(r) => Ok(Some(r?)),
            None => Ok(None),
        }
    }

    pub fn find_peer_by_group_id(&self, group_id_hex: &str) -> Result<Option<String>> {
        let mut stmt = self
            .conn
            .prepare("SELECT peer_id FROM contacts WHERE group_id_hex = ?1")?;
        let mut rows = stmt.query_map(params![group_id_hex], |row| row.get::<_, String>(0))?;
        match rows.next() {
            Some(r) => Ok(Some(r?)),
            None => Ok(None),
        }
    }

    pub fn insert_message(&self, m: &MessageRecord) -> Result<()> {
        self.conn.execute(
            "INSERT OR REPLACE INTO messages
             (id, peer_id, is_outgoing, kind, text, lang, duration_ms, audio_mime, audio_bytes, timestamp_ms)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10)",
            params![
                m.id,
                m.peer_id,
                if m.is_outgoing { 1 } else { 0 },
                m.kind,
                m.text,
                m.lang,
                m.duration_ms,
                m.audio_mime,
                m.audio_bytes,
                m.timestamp_ms,
            ],
        )?;
        Ok(())
    }

    pub fn update_message_transcript(&self, id: &str, text: &str, lang: &str) -> Result<()> {
        self.conn.execute(
            "UPDATE messages SET text = ?1, lang = ?2 WHERE id = ?3",
            params![text, lang, id],
        )?;
        Ok(())
    }

    pub fn get_messages(&self, peer_id: &str) -> Result<Vec<MessageRecord>> {
        let mut stmt = self.conn.prepare(
            "SELECT id, peer_id, is_outgoing, kind, text, lang, duration_ms, audio_mime, audio_bytes, timestamp_ms
             FROM messages WHERE peer_id = ?1 ORDER BY timestamp_ms ASC",
        )?;
        let rows = stmt.query_map(params![peer_id], |row| {
            let is_out: i64 = row.get(2)?;
            Ok(MessageRecord {
                id: row.get(0)?,
                peer_id: row.get(1)?,
                is_outgoing: is_out != 0,
                kind: row.get(3)?,
                text: row.get(4)?,
                lang: row.get(5)?,
                duration_ms: row.get(6)?,
                audio_mime: row.get(7)?,
                audio_bytes: row.get(8)?,
                timestamp_ms: row.get(9)?,
            })
        })?;

        let mut out = Vec::new();
        for r in rows {
            out.push(r?);
        }
        Ok(out)
    }
}
