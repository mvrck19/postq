# PostQ

Minimal, Signal-inspired peer-to-peer messenger with **hybrid post-quantum end-to-end encryption** and **offline on-device voice transcription**.

## Stack
- **UI:** Flutter (mobile & desktop)
- **Rust Core (`rust/` via `flutter_rust_bridge`):**
  - **OpenMLS** (`MLS_128_MLKEM768X25519_AES256GCM_SHA384_Ed25519`) — hybrid post-quantum ML-KEM-768 + X25519 (X-Wing), AES-256-GCM, SHA-384, and 60-digit safety numbers.
  - **Iroh** — direct peer-to-peer QUIC connections with NAT traversal and QR/invite-link pairing (no accounts, no backend server).
  - **SQLite** (`rusqlite`) — local persistence for contacts and messages.
  - **In-memory mic capture** (`cpal` + `hound`) — records 16 kHz mono WAV directly in memory without touching disk.
- **Offline Speech-to-Text:** `sherpa_onnx` with multilingual Whisper Tiny (`en-US`, `el-GR`), downloaded once on demand and run locally on-device.

## Development
```bash
# Run Rust P2P + post-quantum OpenMLS tests
cargo test --manifest-path rust/Cargo.toml

# Run Flutter widget tests
flutter test

# Launch on Windows desktop
flutter run -d windows
```

## Releases
Pushing a version tag (e.g. `git tag v0.1.0 && git push origin v0.1.0`) triggers `.github/workflows/release.yml`, which builds and publishes both **Windows (`postq-windows-x64.zip`)** and **Linux (`postq-linux-x64.tar.gz`)** releases automatically.
