//! Acoustic end-of-turn detection using Pipecat's `smart-turn-v3.2-cpu.onnx`.
//!
//! Runs on the last 8 seconds of 16 kHz mono audio in parallel with Parakeet
//! STT, adding zero latency to the critical path while replacing the brittle
//! punctuation heuristic in `ending.rs`.

use std::f64::consts::PI;
use std::path::Path;

use anyhow::{Context, Result};

use super::frame::MIC_RATE;
use super::ort_ffi::Session;

/// Filename `scripts/voice-models.sh` places inside the models directory.
pub const SMART_TURN: &str = "smart-turn-v3.2-cpu.onnx";

/// Probability at or above which a segment is considered a complete turn.
pub const TURN_THRESHOLD: f32 = 0.5;

const TURN_THREADS: i32 = 2;
const CHUNK_SECONDS: usize = 8;
const MAX_SAMPLES: usize = CHUNK_SECONDS * MIC_RATE as usize; // 128_000
const N_FFT: usize = 400;
const HOP_LENGTH: usize = 160;
const N_FRAMES: usize = MAX_SAMPLES / HOP_LENGTH; // 800
const N_BINS: usize = N_FFT / 2 + 1; // 201
const N_MELS: usize = 80;

/// Precomputed Whisper-compatible log-mel spectrogram extractor (Slaney mel
/// scale, 400-point Hann window, 160-sample hop, 80 mel bins).
struct WhisperMel {
    window: [f32; N_FFT],
    /// Flattened `[N_BINS * N_FFT]` cosine and sine tables for exact 400-pt rDFT.
    cos: Vec<f32>,
    sin: Vec<f32>,
    /// Sparse mel filterbank: for each mel bin, `(fft_bin, weight)`.
    mel_filters: Vec<Vec<(usize, f32)>>,
}

impl WhisperMel {
    fn new() -> Self {
        // Periodic Hann window matching `torch.hann_window(400)` / WhisperFeatureExtractor.
        let mut window = [0f32; N_FFT];
        for (i, w) in window.iter_mut().enumerate() {
            *w = (0.5 * (1.0 - (2.0 * PI * i as f64 / N_FFT as f64).cos())) as f32;
        }
        let mut cos = vec![0f32; N_BINS * N_FFT];
        let mut sin = vec![0f32; N_BINS * N_FFT];
        for k in 0..N_BINS {
            let base = k * N_FFT;
            let freq = 2.0 * PI * k as f64 / N_FFT as f64;
            for n in 0..N_FFT {
                let angle = freq * n as f64;
                cos[base + n] = angle.cos() as f32;
                sin[base + n] = angle.sin() as f32;
            }
        }
        Self { window, cos, sin, mel_filters: slaney_mel_filters() }
    }

    /// Extracts `[1, 80, 800]` Whisper log-mel features for the last 8 s of
    /// `samples` (left-padded with zeros when shorter, matching smart-turn).
    fn extract(&self, samples: &[f32]) -> Vec<f32> {
        let mut padded = vec![0f32; MAX_SAMPLES];
        if samples.len() >= MAX_SAMPLES {
            padded.copy_from_slice(&samples[samples.len() - MAX_SAMPLES..]);
        } else {
            let offset = MAX_SAMPLES - samples.len();
            padded[offset..].copy_from_slice(samples);
        }

        // WhisperFeatureExtractor normalizes each audio clip to zero mean and
        // unit variance (`do_normalize=True`) before computing the STFT.
        let mean = padded.iter().map(|&x| f64::from(x)).sum::<f64>() / MAX_SAMPLES as f64;
        let var = padded.iter().map(|&x| (f64::from(x) - mean).powi(2)).sum::<f64>() / MAX_SAMPLES as f64;
        let inv_std = 1.0 / (var + 1e-7).sqrt();
        for x in &mut padded {
            *x = ((f64::from(*x) - mean) * inv_std) as f32;
        }

        // Reflect-pad by N_FFT / 2 on both sides (centered STFT), matching
        // `transformers.WhisperFeatureExtractor` (`np.pad(..., mode="reflect")`).
        let pad = N_FFT / 2;
        let mut signal = vec![0f32; MAX_SAMPLES + N_FFT];
        for i in 0..pad {
            signal[pad - 1 - i] = padded[i + 1];
            signal[pad + MAX_SAMPLES + i] = padded[MAX_SAMPLES - 2 - i];
        }
        signal[pad..pad + MAX_SAMPLES].copy_from_slice(&padded);

        let mut mel_spec = vec![0f32; N_MELS * N_FRAMES];
        let mut frame = [0f32; N_FFT];
        let mut power = [0f32; N_BINS];
        let mut max_log = f32::NEG_INFINITY;

        for t in 0..N_FRAMES {
            let start = t * HOP_LENGTH;
            for i in 0..N_FFT {
                frame[i] = signal[start + i] * self.window[i];
            }
            for (k, bin_power) in power.iter_mut().enumerate() {
                let base = k * N_FFT;
                let cos_row = &self.cos[base..base + N_FFT];
                let sin_row = &self.sin[base..base + N_FFT];
                let mut re = 0f32;
                let mut im = 0f32;
                for ((&x, &c), &s) in frame.iter().zip(cos_row).zip(sin_row) {
                    re += x * c;
                    im -= x * s;
                }
                *bin_power = re * re + im * im;
            }
            for (m, weights) in self.mel_filters.iter().enumerate() {
                let mut energy = 0f32;
                for &(bin, w) in weights {
                    energy += power[bin] * w;
                }
                let log_val = energy.max(1e-10).log10();
                if log_val > max_log {
                    max_log = log_val;
                }
                mel_spec[m * N_FRAMES + t] = log_val;
            }
        }

        let floor = max_log - 8.0;
        for v in &mut mel_spec {
            *v = (v.max(floor) + 4.0) / 4.0;
        }
        mel_spec
    }
}

/// Slaney mel scale (matching `librosa.filters.mel(..., htk=False, norm="slaney")`).
fn hz_to_mel(hz: f64) -> f64 {
    const F_SP: f64 = 200.0 / 3.0;
    const MIN_LOG_HZ: f64 = 1000.0;
    const MIN_LOG_MEL: f64 = MIN_LOG_HZ / F_SP;
    let logstep = (6.4f64).ln() / 27.0;
    if hz >= MIN_LOG_HZ {
        MIN_LOG_MEL + (hz / MIN_LOG_HZ).ln() / logstep
    } else {
        hz / F_SP
    }
}

fn mel_to_hz(mel: f64) -> f64 {
    const F_SP: f64 = 200.0 / 3.0;
    const MIN_LOG_HZ: f64 = 1000.0;
    const MIN_LOG_MEL: f64 = MIN_LOG_HZ / F_SP;
    let logstep = (6.4f64).ln() / 27.0;
    if mel >= MIN_LOG_MEL {
        MIN_LOG_HZ * (logstep * (mel - MIN_LOG_MEL)).exp()
    } else {
        mel * F_SP
    }
}

fn slaney_mel_filters() -> Vec<Vec<(usize, f32)>> {
    let f_min = 0.0;
    let f_max = f64::from(MIC_RATE) / 2.0;
    let mel_min = hz_to_mel(f_min);
    let mel_max = hz_to_mel(f_max);
    let mel_points: Vec<f64> = (0..=(N_MELS + 1))
        .map(|i| mel_to_hz(mel_min + (mel_max - mel_min) * i as f64 / (N_MELS + 1) as f64))
        .collect();
    let fft_freqs: Vec<f64> = (0..N_BINS).map(|k| f_max * k as f64 / (N_BINS - 1) as f64).collect();

    let mut filters = Vec::with_capacity(N_MELS);
    for m in 0..N_MELS {
        let lower = mel_points[m];
        let center = mel_points[m + 1];
        let upper = mel_points[m + 2];
        let enorm = 2.0 / (upper - lower);
        let mut sparse = Vec::new();
        for (k, &f) in fft_freqs.iter().enumerate() {
            let down = (f - lower) / (center - lower);
            let up = (upper - f) / (upper - center);
            let w = down.min(up).max(0.0) * enorm;
            if w > 0.0 {
                sparse.push((k, w as f32));
            }
        }
        filters.push(sparse);
    }
    filters
}

/// Semantic/acoustic end-of-turn classifier backed by `smart-turn-v3.2-cpu.onnx`.
pub struct TurnDetector {
    mel: WhisperMel,
    session: Session,
}

impl TurnDetector {
    /// Loads `smart-turn-v3.2-cpu.onnx` from `models` if present. Returns
    /// `Ok(None)` when the file has not been downloaded yet so older deploys
    /// keep running with the punctuation fallback.
    pub fn load_optional(models: &Path) -> Result<Option<Self>> {
        let path = models.join(SMART_TURN);
        if !path.exists() {
            return Ok(None);
        }
        let session = Session::load(&path, TURN_THREADS)
            .with_context(|| format!("loading {}", path.display()))?;
        Ok(Some(Self { mel: WhisperMel::new(), session }))
    }

    /// Probability in `[0.0, 1.0]` that the speaker has finished their turn.
    pub fn predict(&self, samples: &[f32]) -> Result<f32> {
        let features = self.mel.extract(samples);
        self.session.run_f32_scalar("input_features", "logits", &[1, N_MELS as i64, N_FRAMES as i64], &features)
    }

    /// Whether the speaker has finished their turn at `TURN_THRESHOLD`.
    pub fn is_complete(&self, samples: &[f32]) -> Result<(bool, f32)> {
        let p = self.predict(samples)?;
        Ok((p >= TURN_THRESHOLD, p))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn whisper_mel_shape_and_range_are_valid() {
        let mel = WhisperMel::new();
        let tone: Vec<f32> = (0..16000).map(|i| (i as f32 * 0.1).sin() * 0.25).collect();
        let features = mel.extract(&tone);
        assert_eq!(features.len(), N_MELS * N_FRAMES);
        assert!(features.iter().all(|v| v.is_finite()));
        let min = features.iter().copied().fold(f32::INFINITY, f32::min);
        let max = features.iter().copied().fold(f32::NEG_INFINITY, f32::max);
        assert!(max > min);
        assert!(max - min <= 2.01, "Whisper dynamic range clip bounds span to 8/4 = 2.0, got {}", max - min);
    }

    #[test]
    fn missing_model_returns_none() {
        let dir = std::env::temp_dir().join("redil-voice-no-smart-turn");
        let _ = std::fs::create_dir_all(&dir);
        assert!(TurnDetector::load_optional(&dir).unwrap().is_none());
    }
}
