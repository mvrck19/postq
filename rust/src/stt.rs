use std::io::Cursor;
use std::sync::{Mutex, OnceLock};

use anyhow::{anyhow, Context, Result};
use whisper_rs::{FullParams, SamplingStrategy, WhisperContext, WhisperContextParameters};

struct CachedModel {
    path: String,
    ctx: WhisperContext,
}

static MODEL_CACHE: OnceLock<Mutex<Option<CachedModel>>> = OnceLock::new();

fn cache_slot() -> &'static Mutex<Option<CachedModel>> {
    MODEL_CACHE.get_or_init(|| Mutex::new(None))
}

/// Transcribe 16 kHz mono 16-bit PCM WAV bytes locally using whisper.cpp (GGML).
/// The loaded WhisperContext is cached in memory for instant repeat transcriptions.
pub fn transcribe_wav(model_path: &str, wav_bytes: &[u8], lang: &str) -> Result<String> {
    let samples = decode_wav_to_f32(wav_bytes)?;
    if samples.is_empty() {
        return Ok(String::new());
    }

    let mut guard = cache_slot()
        .lock()
        .map_err(|_| anyhow!("whisper model cache lock poisoned"))?;

    let needs_load = match guard.as_ref() {
        Some(cached) => cached.path != model_path,
        None => true,
    };

    if needs_load {
        whisper_rs::install_logging_hooks();
        let mut ctx_params = WhisperContextParameters::default();
        ctx_params.use_gpu(false);
        let ctx = WhisperContext::new_with_params(model_path, ctx_params)
            .map_err(|e| anyhow!("load whisper GGML model at {model_path}: {e:?}"))?;
        *guard = Some(CachedModel {
            path: model_path.to_string(),
            ctx,
        });
    }

    let cached = guard
        .as_ref()
        .ok_or_else(|| anyhow!("whisper model not loaded"))?;

    let mut state = cached
        .ctx
        .create_state()
        .map_err(|e| anyhow!("create whisper state: {e:?}"))?;

    let mut params = FullParams::new(SamplingStrategy::Greedy { best_of: 2 });

    let threads = std::thread::available_parallelism()
        .map(|n| n.get().clamp(2, 6) as i32)
        .unwrap_or(4);
    params.set_n_threads(threads);

    let normalized_lang = normalize_lang(lang);
    params.set_language(normalized_lang);
    params.set_translate(false);
    params.set_print_special(false);
    params.set_print_progress(false);
    params.set_print_realtime(false);
    params.set_print_timestamps(false);
    params.set_suppress_blank(true);
    params.set_suppress_nst(true);

    state
        .full(params, &samples)
        .map_err(|e| anyhow!("whisper.cpp transcription failed: {e:?}"))?;

    let mut text = String::new();
    for segment in state.as_iter() {
        if let Ok(seg_str) = segment.to_str_lossy() {
            text.push_str(&seg_str);
        }
    }

    Ok(text.trim().to_string())
}

fn normalize_lang(lang: &str) -> Option<&'static str> {
    let lower = lang.trim().to_ascii_lowercase();
    if lower.is_empty() || lower == "auto" {
        return None;
    }
    if lower.starts_with("el") {
        return Some("el");
    }
    if lower.starts_with("en") {
        return Some("en");
    }
    None
}

fn decode_wav_to_f32(wav_bytes: &[u8]) -> Result<Vec<f32>> {
    let cursor = Cursor::new(wav_bytes);
    let mut reader = hound::WavReader::new(cursor).context("open WAV bytes")?;
    let spec = reader.spec();
    let channels = spec.channels.max(1) as usize;

    let raw_mono: Vec<f32> = match spec.sample_format {
        hound::SampleFormat::Int => {
            let max_val = ((1i64 << (spec.bits_per_sample.saturating_sub(1))) as f32).max(1.0);
            let all: Vec<f32> = reader
                .samples::<i32>()
                .filter_map(|s| s.ok().map(|v| (v as f32) / max_val))
                .collect();
            downmix_mono(&all, channels)
        }
        hound::SampleFormat::Float => {
            let all: Vec<f32> = reader.samples::<f32>().filter_map(|s| s.ok()).collect();
            downmix_mono(&all, channels)
        }
    };

    Ok(raw_mono)
}

fn downmix_mono(samples: &[f32], channels: usize) -> Vec<f32> {
    if channels <= 1 {
        return samples.to_vec();
    }
    let frames = samples.len() / channels;
    let mut out = Vec::with_capacity(frames);
    for f in 0..frames {
        let mut sum = 0.0f32;
        for c in 0..channels {
            sum += samples[f * channels + c];
        }
        out.push(sum / (channels as f32));
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::Instant;

    #[test]
    #[ignore]
    fn verify_greek_fleurs_samples() {
        let model = std::env::var("POSTQ_TEST_MODEL").expect("set POSTQ_TEST_MODEL");
        let dir = std::env::var("POSTQ_TEST_WAV_DIR").expect("set POSTQ_TEST_WAV_DIR");
        let files = [
            "10187434174176415410.wav",
            "10297200151453059783.wav",
            "10339439174684919166.wav",
        ];
        for file in files {
            let path = format!("{dir}\\{file}");
            let bytes = std::fs::read(&path).expect("read wav");
            let t0 = Instant::now();
            let auto_out = transcribe_wav(&model, &bytes, "auto").expect("transcribe auto");
            let elapsed = t0.elapsed();
            println!("[{file}] ({:.2}s, auto): {auto_out}", elapsed.as_secs_f32());
        }
    }
}
