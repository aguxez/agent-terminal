//! Speech on the host: Parakeet for what Miguel says, Piper for what the
//! conductor answers, both through sherpa-onnx, and Opus on the wire.
//!
//! sherpa-onnx is pinned at 1.13: from 2.0 on it no longer bundles espeak-ng,
//! so Piper voices need their phonemes from outside and refuse plain text.

use std::path::{Path, PathBuf};

use anyhow::{bail, Context, Result};
use sherpa_onnx::{
    GenerationConfig, LinearResampler, OfflineRecognizer, OfflineRecognizerConfig, OfflineTts, OfflineTtsConfig,
};

use super::frame::{Codec, MIC_RATE, SPEAKER_PACKET, SPEAKER_RATE};

/// The archives `scripts/voice-models.sh` unpacks, by their folder names.
pub const STT: &str = "sherpa-onnx-nemo-parakeet-tdt-0.6b-v3-int8";
const TTS_ES: (&str, &str) = ("vits-piper-es_ES-davefx-medium", "es_ES-davefx-medium.onnx");
const TTS_EN: (&str, &str) = ("vits-piper-en_GB-cori-medium", "en_GB-cori-medium.onnx");

/// Threads measured on devbox's 12: STT at 4 is 0.84 s for 5 s of speech, TTS
/// at 2 is a quarter of real time; more buys little and starves the agents.
const STT_THREADS: i32 = 4;
const TTS_THREADS: i32 = 2;

/// One utterance longer than this is a stuck VAD, not speech.
pub const MAX_SEGMENT_SECONDS: usize = 60;

/// `$XDG_DATA_HOME/redil-voice/models`, else `~/.local/share/redil-voice/models`.
pub fn default_models_dir() -> PathBuf {
    let data = std::env::var_os("XDG_DATA_HOME").filter(|dir| !dir.is_empty()).map(PathBuf::from).or_else(|| {
        std::env::var_os("HOME").map(|home| PathBuf::from(home).join(".local").join("share"))
    });
    data.unwrap_or_else(std::env::temp_dir).join("redil-voice").join("models")
}

fn file(dir: &Path, parts: &[&str]) -> Result<String> {
    let path = parts.iter().fold(dir.to_path_buf(), |path, part| path.join(part));
    if !path.exists() {
        bail!("{} is missing; scripts/voice-models.sh {} downloads the models", path.display(), dir.display());
    }
    path.to_str().map(str::to_owned).with_context(|| format!("{} is not UTF-8", path.display()))
}

/// What Miguel said, from 16 kHz mono samples.
pub struct Transcriber {
    recognizer: OfflineRecognizer,
}

impl Transcriber {
    pub fn load(models: &Path) -> Result<Self> {
        let mut config = OfflineRecognizerConfig::default();
        let transducer = &mut config.model_config.transducer;
        transducer.encoder = Some(file(models, &[STT, "encoder.int8.onnx"])?);
        transducer.decoder = Some(file(models, &[STT, "decoder.int8.onnx"])?);
        transducer.joiner = Some(file(models, &[STT, "joiner.int8.onnx"])?);
        config.model_config.tokens = Some(file(models, &[STT, "tokens.txt"])?);
        config.model_config.model_type = Some("nemo_transducer".to_owned());
        config.model_config.num_threads = STT_THREADS;
        let recognizer = OfflineRecognizer::create(&config).context("sherpa-onnx refused the Parakeet model")?;
        Ok(Self { recognizer })
    }

    pub fn transcribe(&self, samples: &[f32]) -> String {
        let stream = self.recognizer.create_stream();
        stream.accept_waveform(MIC_RATE as i32, samples);
        self.recognizer.decode(&stream);
        stream.get_result().map(|result| result.text.trim().to_owned()).unwrap_or_default()
    }
}

/// Which voice reads a sentence.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Lang {
    Es,
    En,
}

const ES_WORDS: &[&str] = &[
    "el", "la", "los", "las", "de", "del", "que", "y", "en", "un", "una", "es", "por", "con", "para", "no", "se", "lo", "al", "hay",
    "ya", "pero", "sí", "le", "su", "como", "más", "todo", "dos", "tres", "listo", "vale", "quieres", "está", "están",
];
const EN_WORDS: &[&str] = &[
    "the", "and", "is", "are", "to", "of", "in", "it", "that", "you", "for", "with", "on", "this", "was", "has", "have", "not",
    "it's", "i", "done", "ready", "should", "want", "two", "three", "what", "which", "there", "one", "its",
];

/// The language of one sentence of the conductor's, by its words. A sentence
/// with no clue (a name, a number) keeps the language of the one before it.
pub fn language(sentence: &str, before: Lang) -> Lang {
    if sentence.chars().any(|c| "áéíóúñ¿¡ÁÉÍÓÚÑ".contains(c)) {
        return Lang::Es;
    }
    let mut es = 0usize;
    let mut en = 0usize;
    for word in sentence.split(|c: char| !(c.is_alphanumeric() || c == '\'')).filter(|w| !w.is_empty()) {
        let word = word.to_lowercase();
        es += usize::from(ES_WORDS.contains(&word.as_str()));
        en += usize::from(EN_WORDS.contains(&word.as_str()));
    }
    match es.cmp(&en) {
        std::cmp::Ordering::Greater => Lang::Es,
        std::cmp::Ordering::Less => Lang::En,
        std::cmp::Ordering::Equal => before,
    }
}

/// A long sentence in the pieces TTS reads one after another, cut after a
/// comma, semicolon or colon. Reading the first clause while the rest is still
/// being made brings the first sound back sooner, and Piper pauses there
/// anyway. A piece shorter than `MIN` stays with the one before it, so "Vale,"
/// is never read alone.
pub fn clauses(sentence: &str) -> Vec<String> {
    const MIN: usize = 25;
    let mut out: Vec<String> = Vec::new();
    let mut piece = String::new();
    let mut chars = sentence.chars().peekable();
    while let Some(c) = chars.next() {
        piece.push(c);
        let at_break = matches!(c, ',' | ';' | ':') && chars.peek().is_some_and(|next| next.is_whitespace());
        if at_break && piece.trim().chars().count() >= MIN {
            out.push(piece.trim().to_owned());
            piece.clear();
        }
    }
    let rest = piece.trim();
    match out.last_mut() {
        Some(last) if rest.chars().count() < MIN => {
            if !rest.is_empty() {
                last.push(' ');
                last.push_str(rest);
            }
        }
        _ if !rest.is_empty() => out.push(rest.to_owned()),
        _ => {}
    }
    out
}

/// The conductor's voice: a Spanish and an English Piper voice, out at the
/// wire's 24 kHz.
pub struct Synthesizer {
    es: OfflineTts,
    en: OfflineTts,
}

impl Synthesizer {
    pub fn load(models: &Path) -> Result<Self> {
        Ok(Self { es: piper(models, TTS_ES)?, en: piper(models, TTS_EN)? })
    }

    /// 24 kHz mono samples of `sentence` in `lang`'s voice.
    pub fn speak(&self, sentence: &str, lang: Lang) -> Result<Vec<f32>> {
        let tts = match lang {
            Lang::Es => &self.es,
            Lang::En => &self.en,
        };
        // sherpa-onnx panics on an interior NUL.
        let text: String = sentence.chars().filter(|c| *c != '\0').collect();
        let audio = tts
            .generate_with_config(&text, &GenerationConfig::default(), None::<fn(&[f32], f32) -> bool>)
            .with_context(|| format!("Piper could not read {text:?}"))?;
        let rate = audio.sample_rate();
        if rate == SPEAKER_RATE as i32 {
            return Ok(audio.samples().to_vec());
        }
        let resampler = LinearResampler::create(rate, SPEAKER_RATE as i32).with_context(|| format!("no resampler from {rate} Hz"))?;
        Ok(resampler.resample(audio.samples(), true))
    }
}

fn piper(models: &Path, (folder, onnx): (&str, &str)) -> Result<OfflineTts> {
    let mut config = OfflineTtsConfig::default();
    config.model.vits.model = Some(file(models, &[folder, onnx])?);
    config.model.vits.tokens = Some(file(models, &[folder, "tokens.txt"])?);
    config.model.vits.data_dir = Some(file(models, &[folder, "espeak-ng-data"])?);
    config.model.num_threads = TTS_THREADS;
    OfflineTts::create(&config).with_context(|| format!("sherpa-onnx refused the Piper voice {folder}"))
}

/// What one mic frame became: a whole segment's worth of speech is a stuck VAD,
/// not something to keep waiting on.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Intake {
    Kept,
    Over,
    Corrupt,
}

/// The phone's audio frames back to samples, one segment at a time.
pub struct MicDecoder {
    /// None for PCM, which needs no state.
    decoder: Option<opus::Decoder>,
    samples: Vec<f32>,
}

impl MicDecoder {
    pub fn new(codec: Codec) -> Result<Self> {
        let decoder = match codec {
            Codec::Opus => Some(opus::Decoder::new(MIC_RATE, opus::Channels::Mono).context("creating the Opus decoder")?),
            Codec::Pcm16 => None,
        };
        Ok(Self { decoder, samples: Vec::new() })
    }

    /// Adds one frame. A frame that does not decode is dropped: a gap of
    /// 20 ms costs less than the utterance.
    pub fn push(&mut self, payload: &[u8]) -> Intake {
        if self.samples.len() >= MAX_SEGMENT_SECONDS * MIC_RATE as usize {
            return Intake::Over;
        }
        let Some(decoder) = &mut self.decoder else {
            if !payload.len().is_multiple_of(2) {
                return Intake::Corrupt;
            }
            self.samples.extend(payload.chunks_exact(2).map(|pair| f32::from(i16::from_le_bytes([pair[0], pair[1]])) / 32768.0));
            return Intake::Kept;
        };
        // 120 ms is Opus's longest packet.
        let mut buf = [0f32; (MIC_RATE as usize) * 120 / 1000];
        match decoder.decode_float(payload, &mut buf, false) {
            Ok(n) => {
                self.samples.extend_from_slice(&buf[..n]);
                Intake::Kept
            }
            Err(_) => Intake::Corrupt,
        }
    }

    pub fn take(&mut self) -> Vec<f32> {
        // A new segment must not carry the last one's prediction state.
        if let Some(decoder) = &mut self.decoder {
            let _ = decoder.reset_state();
        }
        std::mem::take(&mut self.samples)
    }
}

/// The conductor's samples into 20 ms audio frames.
pub struct VoiceEncoder {
    /// None for PCM.
    encoder: Option<opus::Encoder>,
}

impl VoiceEncoder {
    pub fn new(codec: Codec) -> Result<Self> {
        let encoder = match codec {
            Codec::Opus => Some(opus::Encoder::new(SPEAKER_RATE, opus::Channels::Mono, opus::Application::Voip).context("creating the Opus encoder")?),
            Codec::Pcm16 => None,
        };
        Ok(Self { encoder })
    }

    /// The last frame is padded with silence to a whole 20 ms.
    pub fn packets(&mut self, samples: &[f32]) -> Result<Vec<Vec<u8>>> {
        samples
            .chunks(SPEAKER_PACKET)
            .map(|chunk| {
                let mut frame = [0f32; SPEAKER_PACKET];
                frame[..chunk.len()].copy_from_slice(chunk);
                match &mut self.encoder {
                    Some(encoder) => encoder.encode_vec_float(&frame, 1500).context("Opus encoding"),
                    None => Ok(frame.iter().flat_map(|sample| ((sample.clamp(-1.0, 1.0) * 32767.0) as i16).to_le_bytes()).collect()),
                }
            })
            .collect()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_long_sentence_is_read_clause_by_clause() {
        assert_eq!(
            clauses("Ahora mismo solo está abierto el espacio de trabajo notes, con una terminal y ningún agente corriendo."),
            ["Ahora mismo solo está abierto el espacio de trabajo notes,", "con una terminal y ningún agente corriendo."]
        );
        assert_eq!(clauses("Vale, arranco un hermes en notes."), ["Vale, arranco un hermes en notes."]);
        assert_eq!(clauses("Hay tres agentes en datfit trabajando, y uno."), ["Hay tres agentes en datfit trabajando, y uno."]);
        assert_eq!(clauses("Listo."), ["Listo."]);
        assert!(clauses("  ").is_empty());
        assert_eq!(clauses("v0.1,2 sin espacio tras la coma y bastante largo."), ["v0.1,2 sin espacio tras la coma y bastante largo."]);
    }

    #[test]
    fn a_sentence_is_read_in_its_own_language() {
        assert_eq!(language("Listo, paré el hermes de datfit.", Lang::En), Lang::Es);
        assert_eq!(language("¿Cuál?", Lang::En), Lang::Es);
        assert_eq!(language("Done, the codex in datfit is running the tests.", Lang::Es), Lang::En);
        assert_eq!(language("Which branch should it use?", Lang::Es), Lang::En);
        assert_eq!(language("w1:p2, datfit.", Lang::En), Lang::En, "no clue keeps the voice it had");
        assert_eq!(language("Vale.", Lang::En), Lang::Es);
    }

    #[test]
    fn opus_carries_a_tone_both_ways() {
        let Ok(mut encoder) = VoiceEncoder::new(Codec::Opus) else { panic!("no encoder") };
        let tone: Vec<f32> = (0..SPEAKER_PACKET * 5 + 100).map(|n| (n as f32 * 0.05).sin() * 0.3).collect();
        let Ok(packets) = encoder.packets(&tone) else { panic!("no packets") };
        assert_eq!(packets.len(), 6, "five whole packets and one padded");
        let Ok(mut mic) = opus::Encoder::new(MIC_RATE, opus::Channels::Mono, opus::Application::Voip) else { panic!("no mic encoder") };
        let Ok(mut decoder) = MicDecoder::new(Codec::Opus) else { panic!("no decoder") };
        for _ in 0..10 {
            let Ok(packet) = mic.encode_vec_float(&[0.1f32; 320], 1500) else { panic!("no mic packet") };
            assert_eq!(decoder.push(&packet), Intake::Kept);
        }
        assert_eq!(decoder.push(b"not opus at all, longer than one byte"), Intake::Corrupt, "a broken packet is dropped");
        assert_eq!(decoder.take().len(), 3200);
        assert!(decoder.take().is_empty());
    }

    #[test]
    fn a_segment_past_its_limit_takes_no_more_frames() {
        let Ok(mut mic) = MicDecoder::new(Codec::Pcm16) else { panic!("no decoder") };
        let frame = vec![0u8; 640];
        let frames = MAX_SEGMENT_SECONDS * MIC_RATE as usize / 320;
        for _ in 0..frames {
            assert_eq!(mic.push(&frame), Intake::Kept);
        }
        assert_eq!(mic.push(&frame), Intake::Over, "a stuck VAD is not speech to keep");
        assert_eq!(mic.take().len(), MAX_SEGMENT_SECONDS * MIC_RATE as usize);
    }

    #[test]
    fn pcm_frames_carry_samples_as_little_endian_i16() {
        let Ok(mut encoder) = VoiceEncoder::new(Codec::Pcm16) else { panic!("no encoder") };
        let Ok(frames) = encoder.packets(&[0.5, -1.0, 2.0]) else { panic!("no frames") };
        assert_eq!(frames.len(), 1);
        assert_eq!(frames[0].len(), SPEAKER_PACKET * 2, "padded to 20 ms");
        assert_eq!(&frames[0][..6], &[0xff, 0x3f, 0x01, 0x80, 0xff, 0x7f], "0.5, -1 and a clipped 2");
        let Ok(mut mic) = MicDecoder::new(Codec::Pcm16) else { panic!("no decoder") };
        assert_eq!(mic.push(&[0x00, 0x40, 0x00, 0xc0]), Intake::Kept);
        assert_eq!(mic.push(&[0x01]), Intake::Corrupt, "half a sample is not a frame");
        assert_eq!(mic.take(), [0.5, -0.5]);
    }
}
