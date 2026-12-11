"""Speech synthesis backends (placeholder formants for CPU smoke, Edge TTS for GPU runs)."""

from __future__ import annotations

import asyncio
import hashlib
import io
import wave
from pathlib import Path
from typing import Literal, Protocol

import numpy as np

from voice_router.schema import SAMPLE_RATE_HZ, SAMPLES_PER_FRAME

SpeakerRole = Literal["user", "agent"]

DEFAULT_USER_VOICES: tuple[str, ...] = (
    "en-US-AndrewNeural",
    "en-US-BrianNeural",
    "en-US-ChristopherNeural",
    "en-GB-RyanNeural",
    "en-AU-WilliamNeural",
    "en-US-AvaNeural",
    "en-GB-SoniaNeural",
)

DEFAULT_AGENT_VOICES: tuple[str, ...] = (
    "en-US-JennyNeural",
    "en-US-AriaNeural",
)


class SpeechSynthesizer(Protocol):
    """Synthesize a single utterance as 24 kHz mono float32 waveform."""

    def synthesize(
        self,
        text: str,
        role: SpeakerRole,
        rng: np.random.Generator,
        min_frames: int = 4,
    ) -> np.ndarray: ...


def resample_linear(audio: np.ndarray, src_rate: int, dst_rate: int) -> np.ndarray:
    """Pure-NumPy linear resampler to normalize TTS output to 24 kHz."""
    if src_rate == dst_rate or audio.size == 0:
        return audio.astype(np.float32, copy=False)
    dst_len = max(1, int(round(audio.size * (dst_rate / float(src_rate)))))
    src_x = np.linspace(0.0, 1.0, num=audio.size, endpoint=False)
    dst_x = np.linspace(0.0, 1.0, num=dst_len, endpoint=False)
    return np.interp(dst_x, src_x, audio.astype(np.float64)).astype(np.float32)


def synthesize_placeholder_speech(
    num_frames: int,
    rng: np.random.Generator,
    base_hz: float,
    amplitude: float = 0.25,
) -> np.ndarray:
    """Generate speech-like modulated formant waveform for zero-dependency CPU testing."""
    n = num_frames * SAMPLES_PER_FRAME
    if n <= 0:
        return np.zeros(0, dtype=np.float32)
    t = np.arange(n, dtype=np.float32) / float(SAMPLE_RATE_HZ)
    syllable_env = 0.5 + 0.5 * np.sin(2.0 * np.pi * rng.uniform(3.2, 5.5) * t)
    carrier = (
        0.6 * np.sin(2.0 * np.pi * base_hz * t)
        + 0.3 * np.sin(2.0 * np.pi * (base_hz * 2.02) * t)
        + 0.1 * np.sin(2.0 * np.pi * (base_hz * 3.01) * t)
    )
    return (carrier * syllable_env * amplitude).astype(np.float32)


def synthesize_noise_burst(
    num_frames: int, rng: np.random.Generator, amplitude: float = 0.2
) -> np.ndarray:
    n = num_frames * SAMPLES_PER_FRAME
    if n <= 0:
        return np.zeros(0, dtype=np.float32)
    env = np.hanning(n).astype(np.float32)
    return (rng.standard_normal(n).astype(np.float32) * env * amplitude).astype(np.float32)


def trim_silence(
    audio: np.ndarray,
    window_samples: int = SAMPLE_RATE_HZ // 100,
    threshold_ratio: float = 0.05,
    margin_samples: int = SAMPLE_RATE_HZ * 40 // 1000,
) -> np.ndarray:
    """Cut leading and trailing silence, keeping a short margin around the speech.

    Edge TTS pads each clip with up to a second of silence, which would put
    end-of-intent and handoff labels that long after the user stops talking.
    A window is speech when its RMS reaches threshold_ratio of the loudest window.
    """
    n_windows = audio.size // window_samples
    if n_windows == 0:
        return audio
    windows = audio[: n_windows * window_samples].astype(np.float64).reshape(n_windows, window_samples)
    rms = np.sqrt((windows**2).mean(axis=1))
    peak = float(rms.max())
    if peak <= 0.0:
        return audio
    voiced = np.where(rms >= peak * threshold_ratio)[0]
    start = max(0, int(voiced[0]) * window_samples - margin_samples)
    end = min(audio.size, (int(voiced[-1]) + 1) * window_samples + margin_samples)
    return audio[start:end]


def _pad_to_min_frames(audio: np.ndarray, min_frames: int) -> np.ndarray:
    min_samples = min_frames * SAMPLES_PER_FRAME
    if audio.size >= min_samples:
        return audio
    padded = np.zeros(min_samples, dtype=np.float32)
    padded[: audio.size] = audio
    return padded


def _write_wav_24k(path: Path, samples: np.ndarray) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    clipped = np.clip(samples, -1.0, 1.0)
    pcm16 = (clipped * 32767.0).astype(np.int16)
    with wave.open(str(path), "wb") as wf:
        wf.setnchannels(1)
        wf.setsampwidth(2)
        wf.setframerate(SAMPLE_RATE_HZ)
        wf.writeframes(pcm16.tobytes())


def _read_wav_24k(path: Path) -> np.ndarray:
    with wave.open(str(path), "rb") as wf:
        rate = wf.getframerate()
        channels = wf.getnchannels()
        raw = wf.readframes(wf.getnframes())
    pcm = np.frombuffer(raw, dtype=np.int16).astype(np.float32) / 32767.0
    if channels > 1:
        pcm = pcm.reshape(-1, channels).mean(axis=1)
    return resample_linear(pcm, rate, SAMPLE_RATE_HZ)


class PlaceholderSynthesizer:
    """Fast deterministic waveform synthesizer for local CPU tests."""

    def synthesize(
        self,
        text: str,
        role: SpeakerRole,
        rng: np.random.Generator,
        min_frames: int = 4,
    ) -> np.ndarray:
        words = max(1, len(text.split()))
        # Approximate ~2.5 frames (200 ms) per spoken word.
        num_frames = max(min_frames, int(round(words * 2.5)))
        if text.startswith("[") and text.endswith("]"):
            return synthesize_noise_burst(max(min_frames, 5), rng, amplitude=0.22)
        base_hz = float(rng.uniform(115.0, 175.0)) if role == "user" else float(rng.uniform(185.0, 240.0))
        return synthesize_placeholder_speech(num_frames, rng, base_hz)


class EdgeTtsSynthesizer:
    """Real neural TTS via edge-tts with on-disk 24 kHz WAV caching."""

    def __init__(
        self,
        cache_dir: Path | None = None,
        user_voices: tuple[str, ...] = DEFAULT_USER_VOICES,
        agent_voices: tuple[str, ...] = DEFAULT_AGENT_VOICES,
    ) -> None:
        try:
            import edge_tts  # noqa: F401
        except ImportError as exc:
            raise RuntimeError(
                "Edge TTS requires `pip install -e '.[tts]'` (edge-tts, soundfile)."
            ) from exc
        self.cache_dir = cache_dir
        self.user_voices = user_voices
        self.agent_voices = agent_voices

    def _cache_path(self, voice: str, text: str) -> Path | None:
        if self.cache_dir is None:
            return None
        key = hashlib.sha256(f"{voice}\0{text}".encode("utf-8")).hexdigest()[:16]
        return self.cache_dir / f"{voice}_{key}.wav"

    def _decode_audio_bytes(self, data: bytes) -> np.ndarray:
        try:
            import soundfile as sf

            audio, sr = sf.read(io.BytesIO(data), dtype="float32")
            if audio.ndim > 1:
                audio = audio.mean(axis=1)
            return resample_linear(audio, int(sr), SAMPLE_RATE_HZ)
        except Exception:
            try:
                import torchaudio

                wav, sr = torchaudio.load(io.BytesIO(data))
                mono = wav.mean(dim=0).cpu().numpy().astype(np.float32)
                return resample_linear(mono, int(sr), SAMPLE_RATE_HZ)
            except Exception as exc:
                raise RuntimeError(
                    "Could not decode Edge TTS audio bytes; install `soundfile` or `torchaudio`."
                ) from exc

    async def _fetch_edge_bytes(self, text: str, voice: str) -> bytes:
        import edge_tts

        fallback_voices = [voice, "en-US-AndrewNeural", "en-US-JennyNeural"]
        last_exc: Exception | None = None
        for attempt in range(5):
            candidate = fallback_voices[attempt % len(fallback_voices)]
            try:
                if attempt > 0:
                    await asyncio.sleep(min(6.0, 0.8 * (2 ** (attempt - 1))))
                communicate = edge_tts.Communicate(text=text, voice=candidate)
                chunks: list[bytes] = []
                async for chunk in communicate.stream():
                    if chunk.get("type") == "audio":
                        chunks.append(bytes(chunk["data"]))
                if chunks:
                    # Gentle pacing avoids Edge TTS rate-limit close code 1006 bursts.
                    await asyncio.sleep(0.15)
                    return b"".join(chunks)
            except Exception as exc:
                last_exc = exc
        raise RuntimeError(f"Edge TTS failed for {text!r} after retries") from last_exc

    def synthesize(
        self,
        text: str,
        role: SpeakerRole,
        rng: np.random.Generator,
        min_frames: int = 4,
    ) -> np.ndarray:
        if text.startswith("[") and text.endswith("]"):
            return synthesize_noise_burst(max(min_frames, 5), rng, amplitude=0.22)

        voices = self.user_voices if role == "user" else self.agent_voices
        voice = voices[int(rng.integers(0, len(voices)))]
        cached = self._cache_path(voice, text)
        if cached is not None and cached.exists():
            audio = _read_wav_24k(cached)
        else:
            audio = self._decode_audio_bytes(asyncio.run(self._fetch_edge_bytes(text, voice)))
            # The cache keeps Edge's untrimmed clip, so changing the trim never refetches.
            if cached is not None:
                _write_wav_24k(cached, audio)
        return _pad_to_min_frames(trim_silence(audio), min_frames)


def create_synthesizer(
    kind: str = "placeholder",
    cache_dir: Path | None = None,
) -> SpeechSynthesizer:
    if kind == "placeholder":
        return PlaceholderSynthesizer()
    if kind == "edge":
        return EdgeTtsSynthesizer(cache_dir=cache_dir)
    raise ValueError(f"Unsupported TTS backend: {kind!r} (expected 'placeholder' or 'edge')")
