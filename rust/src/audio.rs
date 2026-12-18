use std::io::Cursor;
use std::sync::atomic::{AtomicU32, Ordering};
use std::sync::{mpsc, Arc, Mutex, OnceLock};
use std::thread;

use anyhow::{anyhow, Context, Result};
use cpal::traits::{DeviceTrait, HostTrait, StreamTrait};
use cpal::SampleFormat;

const TARGET_SAMPLE_RATE: u32 = 16_000;

pub struct RecordedAudio {
    pub wav_bytes: Vec<u8>,
    pub duration_ms: u32,
}

struct ActiveRecording {
    stop_tx: mpsc::Sender<bool>, // true = encode & return WAV, false = cancel
    result_rx: mpsc::Receiver<Result<Option<RecordedAudio>>>,
    level_bits: Arc<AtomicU32>,
}

static RECORDER: OnceLock<Mutex<Option<ActiveRecording>>> = OnceLock::new();

fn recorder_slot() -> &'static Mutex<Option<ActiveRecording>> {
    RECORDER.get_or_init(|| Mutex::new(None))
}

pub fn start_recording() -> Result<()> {
    let mut guard = recorder_slot()
        .lock()
        .map_err(|_| anyhow!("recorder lock poisoned"))?;
    if guard.is_some() {
        return Ok(());
    }

    let (ready_tx, ready_rx) = mpsc::channel::<Result<()>>();
    let (stop_tx, stop_rx) = mpsc::channel::<bool>();
    let (result_tx, result_rx) = mpsc::channel::<Result<Option<RecordedAudio>>>();
    let level_bits = Arc::new(AtomicU32::new(0.15f32.to_bits()));
    let level_clone = Arc::clone(&level_bits);

    thread::spawn(move || {
        let setup = (|| -> Result<(cpal::Stream, Arc<Mutex<Vec<f32>>>, u32)> {
            let host = cpal::default_host();
            let device = host
                .default_input_device()
                .ok_or_else(|| anyhow!("No microphone input device found"))?;
            let supported = device
                .default_input_config()
                .context("query default mic config")?;

            let sample_rate = supported.sample_rate();
            let channels = supported.channels() as usize;
            let config: cpal::StreamConfig = supported.clone().into();
            let samples = Arc::new(Mutex::new(Vec::<f32>::with_capacity(
                sample_rate as usize * 10,
            )));
            let samples_cb = Arc::clone(&samples);
            let level_cb = Arc::clone(&level_clone);

            let err_fn = |err| eprintln!("cpal input stream error: {err}");

            let stream = match supported.sample_format() {
                SampleFormat::F32 => device.build_input_stream(
                    config,
                    move |data: &[f32], _| {
                        push_interleaved(&samples_cb, &level_cb, data, channels, |s| s);
                    },
                    err_fn,
                    None,
                )?,
                SampleFormat::I16 => device.build_input_stream(
                    config,
                    move |data: &[i16], _| {
                        push_interleaved(&samples_cb, &level_cb, data, channels, |s| {
                            s as f32 / 32768.0
                        });
                    },
                    err_fn,
                    None,
                )?,
                SampleFormat::U16 => device.build_input_stream(
                    config,
                    move |data: &[u16], _| {
                        push_interleaved(&samples_cb, &level_cb, data, channels, |s| {
                            (s as f32 - 32768.0) / 32768.0
                        });
                    },
                    err_fn,
                    None,
                )?,
                other => return Err(anyhow!("Unsupported mic sample format: {other:?}")),
            };

            stream.play().context("start audio input stream")?;
            Ok((stream, samples, sample_rate))
        })();

        match setup {
            Ok((stream, samples, src_rate)) => {
                let _ = ready_tx.send(Ok(()));
                let should_save = stop_rx.recv().unwrap_or(false);
                drop(stream);

                if !should_save {
                    let _ = result_tx.send(Ok(None));
                    return;
                }

                let raw = samples
                    .lock()
                    .map(|g| g.clone())
                    .unwrap_or_default();
                let res = encode_16khz_wav(&raw, src_rate).map(Some);
                let _ = result_tx.send(res);
            }
            Err(e) => {
                let _ = ready_tx.send(Err(e));
            }
        }
    });

    ready_rx
        .recv()
        .map_err(|_| anyhow!("recorder thread exited unexpectedly"))??;

    *guard = Some(ActiveRecording {
        stop_tx,
        result_rx,
        level_bits,
    });
    Ok(())
}

pub fn get_recording_level() -> f32 {
    if let Ok(guard) = recorder_slot().lock() {
        if let Some(active) = guard.as_ref() {
            return f32::from_bits(active.level_bits.load(Ordering::Relaxed));
        }
    }
    0.0
}

pub fn stop_recording() -> Result<RecordedAudio> {
    let active = {
        let mut guard = recorder_slot()
            .lock()
            .map_err(|_| anyhow!("recorder lock poisoned"))?;
        guard
            .take()
            .ok_or_else(|| anyhow!("Not currently recording"))?
    };

    let _ = active.stop_tx.send(true);
    let res = active
        .result_rx
        .recv()
        .map_err(|_| anyhow!("recorder thread dropped result"))??;
    res.ok_or_else(|| anyhow!("No audio captured"))
}

pub fn cancel_recording() -> Result<()> {
    let active = {
        let mut guard = recorder_slot()
            .lock()
            .map_err(|_| anyhow!("recorder lock poisoned"))?;
        guard.take()
    };

    if let Some(active) = active {
        let _ = active.stop_tx.send(false);
        let _ = active.result_rx.recv();
    }
    Ok(())
}

fn push_interleaved<T: Copy>(
    out: &Arc<Mutex<Vec<f32>>>,
    level_bits: &Arc<AtomicU32>,
    data: &[T],
    channels: usize,
    to_f32: impl Fn(T) -> f32,
) {
    let ch = channels.max(1);
    let frames = data.len() / ch;
    if frames == 0 {
        return;
    }

    let mut sum_sq = 0.0f32;
    if let Ok(mut buf) = out.lock() {
        buf.reserve(frames);
        for f in 0..frames {
            let mut acc = 0.0f32;
            for c in 0..ch {
                acc += to_f32(data[f * ch + c]);
            }
            let mono = acc / (ch as f32);
            sum_sq += mono * mono;
            buf.push(mono);
        }
    }

    let rms = (sum_sq / frames as f32).sqrt();
    // Map RMS (~0.0..0.35) smoothly to 0.15..1.0 for UI waveform bars
    let norm = (0.15 + (rms * 3.0)).clamp(0.15, 1.0);
    level_bits.store(norm.to_bits(), Ordering::Relaxed);
}

fn encode_16khz_wav(samples: &[f32], src_rate: u32) -> Result<RecordedAudio> {
    let mut resampled = resample_linear(samples, src_rate, TARGET_SAMPLE_RATE);
    normalize_peak(&mut resampled, 0.80, 0.005);
    let duration_ms = ((resampled.len() as u64 * 1000) / TARGET_SAMPLE_RATE as u64)
        .max(500) as u32;

    let spec = hound::WavSpec {
        channels: 1,
        sample_rate: TARGET_SAMPLE_RATE,
        bits_per_sample: 16,
        sample_format: hound::SampleFormat::Int,
    };

    let mut cursor = Cursor::new(Vec::<u8>::with_capacity(resampled.len() * 2 + 44));
    {
        let mut writer = hound::WavWriter::new(&mut cursor, spec).context("create WavWriter")?;
        for &s in &resampled {
            let clamped = s.clamp(-1.0, 1.0);
            writer
                .write_sample((clamped * 32767.0) as i16)
                .context("write WAV sample")?;
        }
        writer.finalize().context("finalize WAV")?;
    }

    Ok(RecordedAudio {
        wav_bytes: cursor.into_inner(),
        duration_ms,
    })
}

/// Gently peak-normalize quiet microphone recordings so Whisper receives clear speech levels
/// without amplifying pure background silence.
fn normalize_peak(samples: &mut [f32], target_peak: f32, noise_floor: f32) {
    let mut peak = 0.0f32;
    for &s in samples.iter() {
        let a = s.abs();
        if a > peak {
            peak = a;
        }
    }
    if peak < noise_floor || peak >= target_peak {
        return;
    }
    let gain = (target_peak / peak).min(12.0);
    for s in samples.iter_mut() {
        *s = (*s * gain).clamp(-1.0, 1.0);
    }
}

fn resample_linear(samples: &[f32], src_rate: u32, dst_rate: u32) -> Vec<f32> {
    if samples.is_empty() || src_rate == dst_rate || src_rate == 0 {
        return samples.to_vec();
    }
    let ratio = src_rate as f64 / dst_rate as f64;
    let out_len = ((samples.len() as f64) / ratio).floor() as usize;
    if out_len == 0 {
        return Vec::new();
    }

    // When downsampling (e.g. 48kHz -> 16kHz), average over the input window
    // to prevent high-frequency aliasing that degrades speech recognition.
    if ratio > 1.0 {
        let mut out = Vec::with_capacity(out_len);
        for i in 0..out_len {
            let start = (i as f64 * ratio).floor() as usize;
            let end = (((i + 1) as f64 * ratio).ceil() as usize).min(samples.len());
            if start >= end {
                out.push(samples[start.min(samples.len() - 1)]);
            } else {
                let mut sum = 0.0f32;
                for &s in &samples[start..end] {
                    sum += s;
                }
                out.push(sum / ((end - start) as f32));
            }
        }
        return out;
    }

    let mut out = Vec::with_capacity(out_len);
    for i in 0..out_len {
        let pos = i as f64 * ratio;
        let idx = pos.floor() as usize;
        let frac = (pos - idx as f64) as f32;
        let s0 = samples[idx.min(samples.len() - 1)];
        let s1 = samples[(idx + 1).min(samples.len() - 1)];
        out.push(s0 + (s1 - s0) * frac);
    }
    out
}
