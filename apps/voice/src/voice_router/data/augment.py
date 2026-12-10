"""Audio augmentations applied to user mic audio before Mimi encoding."""

from __future__ import annotations

from dataclasses import dataclass

import numpy as np

from voice_router.schema import SAMPLE_RATE_HZ


@dataclass(frozen=True)
class AugmentConfig:
    """Bounds for TTS-to-real-microphone domain randomization."""

    gain_db_min: float = -6.0
    gain_db_max: float = 4.0
    noise_snr_db_min: float = 15.0
    noise_snr_db_max: float = 35.0
    reverb_prob: float = 0.6
    reverb_rt60_ms_min: float = 60.0
    reverb_rt60_ms_max: float = 220.0
    echo_bleed_prob: float = 0.5
    echo_bleed_gain_max: float = 0.08
    echo_delay_ms_min: float = 15.0
    echo_delay_ms_max: float = 65.0


def apply_gain_jitter(audio: np.ndarray, rng: np.random.Generator, cfg: AugmentConfig) -> np.ndarray:
    gain_db = rng.uniform(cfg.gain_db_min, cfg.gain_db_max)
    scale = float(10.0 ** (gain_db / 20.0))
    return audio * scale


def apply_room_reverb(
    audio: np.ndarray,
    rng: np.random.Generator,
    cfg: AugmentConfig,
    sample_rate: int = SAMPLE_RATE_HZ,
) -> np.ndarray:
    if rng.random() > cfg.reverb_prob or audio.size == 0:
        return audio

    rt60_s = rng.uniform(cfg.reverb_rt60_ms_min, cfg.reverb_rt60_ms_max) / 1000.0
    ir_len = max(16, int(rt60_s * sample_rate))
    t = np.arange(ir_len, dtype=np.float32) / float(sample_rate)
    decay = np.exp(-6.9078 * t / rt60_s)
    ir = rng.standard_normal(ir_len).astype(np.float32) * decay * 0.25
    ir[0] = 1.0
    ir /= np.sqrt(np.sum(ir * ir) + 1e-8)

    # FFT convolution keeps long utterances fast on CPU without scipy.
    n_fft = 1 << int(np.ceil(np.log2(audio.size + ir_len)))
    out = np.fft.irfft(np.fft.rfft(audio, n=n_fft) * np.fft.rfft(ir, n=n_fft), n=n_fft)
    return out[: audio.size].astype(np.float32)


def apply_mic_noise(audio: np.ndarray, rng: np.random.Generator, cfg: AugmentConfig) -> np.ndarray:
    if audio.size == 0:
        return audio
    sig_power = float(np.mean(audio * audio))
    if sig_power < 1e-8:
        noise_std = 0.003
    else:
        snr_db = rng.uniform(cfg.noise_snr_db_min, cfg.noise_snr_db_max)
        noise_power = sig_power / (10.0 ** (snr_db / 10.0))
        noise_std = float(np.sqrt(noise_power))
    noise = rng.standard_normal(audio.size).astype(np.float32) * noise_std
    return audio + noise


def apply_echo_bleed(
    user_audio: np.ndarray,
    agent_audio: np.ndarray,
    rng: np.random.Generator,
    cfg: AugmentConfig,
    sample_rate: int = SAMPLE_RATE_HZ,
) -> np.ndarray:
    """Mix a delayed, attenuated copy of agent speech into user audio to simulate speaker bleed."""
    if rng.random() > cfg.echo_bleed_prob or user_audio.size == 0 or agent_audio.size == 0:
        return user_audio

    delay_ms = rng.uniform(cfg.echo_delay_ms_min, cfg.echo_delay_ms_max)
    delay_samples = int((delay_ms / 1000.0) * sample_rate)
    gain = float(rng.uniform(0.015, cfg.echo_bleed_gain_max))

    n = user_audio.size
    bleed = np.zeros(n, dtype=np.float32)
    if delay_samples < n:
        copy_len = min(n - delay_samples, agent_audio.size)
        bleed[delay_samples : delay_samples + copy_len] = agent_audio[:copy_len] * gain
    return user_audio + bleed


def augment_user_audio(
    user_audio: np.ndarray,
    agent_audio: np.ndarray,
    rng: np.random.Generator,
    cfg: AugmentConfig | None = None,
    sample_rate: int = SAMPLE_RATE_HZ,
) -> np.ndarray:
    """Apply full mic augmentation chain and soft-clip to [-1, 1]."""
    active_cfg = cfg or AugmentConfig()
    out = np.asarray(user_audio, dtype=np.float32)
    out = apply_gain_jitter(out, rng, active_cfg)
    out = apply_room_reverb(out, rng, active_cfg, sample_rate=sample_rate)
    out = apply_echo_bleed(out, agent_audio, rng, active_cfg, sample_rate=sample_rate)
    out = apply_mic_noise(out, rng, active_cfg)
    return np.clip(out, -1.0, 1.0).astype(np.float32)
