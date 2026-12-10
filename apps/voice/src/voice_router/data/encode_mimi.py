"""Encode raw 24 kHz 4-track episodes into 12.5 Hz Mimi RVQ shards."""

from __future__ import annotations

import argparse
import json
from pathlib import Path
from typing import Protocol

import numpy as np

from voice_router.data.synthesize import read_wav_mono_24k
from voice_router.schema import (
    AUDIO_CODEBOOKS,
    SAMPLES_PER_FRAME,
    EpisodeMetadata,
    TrackSample,
    save_shard,
)


class AudioCodec(Protocol):
    """Interface implemented by both frozen Mimi and the CPU stub codec."""

    def encode(self, audio_24k: np.ndarray, num_frames: int) -> np.ndarray: ...


class StubMimiCodec:
    """Deterministic 12.5 Hz RVQ-shaped encoder for CPU smoke tests and CI."""

    def __init__(self, codebooks: int = AUDIO_CODEBOOKS, vocab_size: int = 2048) -> None:
        self.codebooks = codebooks
        self.vocab_size = vocab_size

    def encode(self, audio_24k: np.ndarray, num_frames: int) -> np.ndarray:
        expected_samples = num_frames * SAMPLES_PER_FRAME
        padded = np.zeros(expected_samples, dtype=np.float32)
        copy_len = min(expected_samples, audio_24k.size)
        padded[:copy_len] = audio_24k[:copy_len]
        frames = padded.reshape(num_frames, SAMPLES_PER_FRAME)

        codes = np.zeros((self.codebooks, num_frames), dtype=np.int32)
        rms = np.sqrt(np.mean(frames * frames, axis=1) + 1e-12)
        # Silence frames map to code 0 so silence/halt detection works in smoke evals.
        active = rms > 1e-4
        for k in range(self.codebooks):
            band = frames[:, k :: self.codebooks]
            energy = np.mean(np.abs(band), axis=1)
            quantized = np.clip((energy * 1024.0 * (k + 1)).astype(np.int32), 1, self.vocab_size - 1)
            codes[k] = np.where(active, quantized, 0)
        return codes


class RealMimiCodec:
    """Frozen Kyutai Mimi codec wrapper (requires torch + moshi)."""

    def __init__(self, device: str = "cuda", codebooks: int = AUDIO_CODEBOOKS) -> None:
        try:
            import torch
            from huggingface_hub import hf_hub_download
            from moshi.models import loaders
        except ImportError as exc:
            raise RuntimeError(
                "Real Mimi encoding requires `pip install -e '.[train]'` (torch + moshi)."
            ) from exc

        self._torch = torch
        self.device = device
        self.codebooks = codebooks
        mimi_weight = hf_hub_download(loaders.DEFAULT_REPO, loaders.MIMI_NAME)
        self.mimi = loaders.get_mimi(mimi_weight, device=device)
        self.mimi.set_num_codebooks(codebooks)
        self.mimi.eval()
        for param in self.mimi.parameters():
            param.requires_grad_(False)

    def encode(self, audio_24k: np.ndarray, num_frames: int) -> np.ndarray:
        expected_samples = num_frames * SAMPLES_PER_FRAME
        padded = np.zeros(expected_samples, dtype=np.float32)
        copy_len = min(expected_samples, audio_24k.size)
        padded[:copy_len] = audio_24k[:copy_len]

        wav = self._torch.from_numpy(padded).unsqueeze(0).unsqueeze(0).to(self.device)
        with self._torch.no_grad():
            codes = self.mimi.encode(wav)  # [1, K, T]
        arr = codes[0, : self.codebooks, :num_frames].cpu().numpy().astype(np.int32)
        if arr.shape[1] < num_frames:
            pad = np.zeros((self.codebooks, num_frames - arr.shape[1]), dtype=np.int32)
            arr = np.concatenate([arr, pad], axis=1)
        return arr


def encode_directory(
    raw_dir: Path,
    out_dir: Path,
    codec: AudioCodec,
    prefer_safetensors: bool = True,
) -> list[Path]:
    """Encode all *.plan.json episodes in raw_dir into frame-aligned shards."""
    out_dir.mkdir(parents=True, exist_ok=True)
    shard_paths: list[Path] = []
    for plan_path in sorted(raw_dir.glob("*.plan.json")):
        plan = json.loads(plan_path.read_text(encoding="utf-8"))
        meta = EpisodeMetadata.from_dict(plan["metadata"])
        user_wav = read_wav_mono_24k(raw_dir / plan["user_wav"])
        agent_wav = read_wav_mono_24k(raw_dir / plan["agent_wav"])

        sample = TrackSample(
            user_audio_codes=codec.encode(user_wav, meta.num_frames),
            agent_audio_codes=codec.encode(agent_wav, meta.num_frames),
            agent_text_tokens=np.asarray(plan["agent_text_tokens"], dtype=np.int32),
            system_event_mask=np.asarray(plan["system_event_mask"], dtype=np.bool_),
            metadata=meta,
        )
        errors = sample.validate_shapes()
        if errors:
            raise ValueError(f"Invalid encoded sample {meta.episode_id}: {errors}")
        shard_paths.append(save_shard(sample, out_dir, prefer_safetensors=prefer_safetensors))
    return shard_paths


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Encode raw 4-track episodes with Mimi or stub codec.")
    parser.add_argument("--in", dest="in_dir", type=Path, required=True)
    parser.add_argument("--out", dest="out_dir", type=Path, required=True)
    parser.add_argument("--codec", choices=("stub", "mimi"), default="stub")
    parser.add_argument("--device", default="cuda", help="Device for real Mimi codec")
    args = parser.parse_args(argv)

    codec: AudioCodec = (
        RealMimiCodec(device=args.device) if args.codec == "mimi" else StubMimiCodec()
    )
    shards = encode_directory(args.in_dir, args.out_dir, codec)
    print(f"Encoded {len(shards)} shards into {args.out_dir} using codec={args.codec}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
