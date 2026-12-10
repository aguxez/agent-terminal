"""Playable stereo demo exporter for 12.5 Hz VoiceRouterSession traces.

Runs a shard through VoiceRouterSession (oracle on CPU or LoRA checkpoint on GPU),
decodes user (Left) and agent (Right) audio into a 24 kHz stereo WAV, and writes
a structured JSON event transcript for human listening & timing inspection.
"""

from __future__ import annotations

import argparse
import json
import wave
from pathlib import Path
from typing import Protocol

import numpy as np

from voice_router.data.tokenizer import create_tokenizer
from voice_router.runtime.session import (
    FrameStepModel,
    MoshiCheckpointModel,
    OracleStepModel,
    SessionTrace,
    VoiceRouterSession,
)
from voice_router.schema import (
    AUDIO_CODEBOOKS,
    DEFAULT_TOKENS,
    FRAME_MS,
    SAMPLE_RATE_HZ,
    SAMPLES_PER_FRAME,
    ControlTokens,
    TrackSample,
    list_shards,
    load_shard,
)


class AudioDecoder(Protocol):
    """Decode [K, T] 12.5 Hz RVQ codes back into 24 kHz mono float32 audio."""

    def decode(self, codes: np.ndarray) -> np.ndarray: ...


class StubAudioDecoder:
    """Zero-dependency deterministic decoder for CPU demo smoke tests."""

    def __init__(self, base_hz: float = 190.0) -> None:
        self.base_hz = base_hz

    def decode(self, codes: np.ndarray) -> np.ndarray:
        if codes.ndim != 2 or codes.shape[1] == 0:
            return np.zeros(0, dtype=np.float32)
        num_frames = int(codes.shape[1])
        out = np.zeros(num_frames * SAMPLES_PER_FRAME, dtype=np.float32)
        t = np.arange(SAMPLES_PER_FRAME, dtype=np.float32) / float(SAMPLE_RATE_HZ)
        tone = 0.25 * np.sin(2.0 * np.pi * self.base_hz * t)
        for f in range(num_frames):
            if np.any(codes[:, f] != 0):
                s0 = f * SAMPLES_PER_FRAME
                out[s0 : s0 + SAMPLES_PER_FRAME] = tone
        return out


class RealMimiDecoder:
    """Frozen Kyutai Mimi decoder (requires torch + moshi)."""

    def __init__(self, device: str = "cuda", codebooks: int = AUDIO_CODEBOOKS) -> None:
        try:
            import torch
            from huggingface_hub import hf_hub_download
            from moshi.models import loaders
        except ImportError as exc:
            raise RuntimeError(
                "Real Mimi decoding requires `pip install -e '.[train]'` (torch + moshi)."
            ) from exc

        self._torch = torch
        self.device = device
        self.codebooks = codebooks
        mimi_weight = hf_hub_download(loaders.DEFAULT_REPO, loaders.MIMI_NAME)
        self.mimi = loaders.get_mimi(mimi_weight, device=device)
        self.mimi.set_num_codebooks(codebooks)
        self.mimi.eval()

    def decode(self, codes: np.ndarray) -> np.ndarray:
        if codes.ndim != 2 or codes.shape[1] == 0:
            return np.zeros(0, dtype=np.float32)
        t_codes = (
            self._torch.from_numpy(codes[: self.codebooks].astype(np.int64))
            .unsqueeze(0)
            .to(self.device)
        )
        with self._torch.no_grad():
            wav = self.mimi.decode(t_codes)  # [1, 1, samples]
        return wav[0, 0].detach().cpu().numpy().astype(np.float32)


def write_stereo_wav_24k(path: Path, left: np.ndarray, right: np.ndarray) -> None:
    """Write a 24 kHz 16-bit stereo WAV (Left = user mic, Right = agent voice)."""
    path.parent.mkdir(parents=True, exist_ok=True)
    n = max(left.size, right.size)
    stereo = np.zeros((n, 2), dtype=np.float32)
    stereo[: left.size, 0] = left
    stereo[: right.size, 1] = right
    pcm16 = (np.clip(stereo, -1.0, 1.0) * 32767.0).astype(np.int16)
    with wave.open(str(path), "wb") as wf:
        wf.setnchannels(2)
        wf.setsampwidth(2)
        wf.setframerate(SAMPLE_RATE_HZ)
        wf.writeframes(pcm16.tobytes())


def export_session_demo(
    sample: TrackSample,
    trace: SessionTrace,
    out_dir: Path,
    user_decoder: AudioDecoder,
    agent_decoder: AudioDecoder,
    decoded_text: str,
    tokens: ControlTokens = DEFAULT_TOKENS,
) -> tuple[Path, Path]:
    """Write `<episode_id>.stereo.wav` and `<episode_id>.trace.json`."""
    out_dir.mkdir(parents=True, exist_ok=True)
    agent_codes = (
        np.stack(trace.emitted_audio_codes, axis=1)
        if trace.emitted_audio_codes
        else np.zeros((sample.num_codebooks, 0), dtype=np.int32)
    )
    user_wav = user_decoder.decode(sample.user_audio_codes)
    agent_wav = agent_decoder.decode(agent_codes)

    wav_path = out_dir / f"{sample.metadata.episode_id}.stereo.wav"
    write_stereo_wav_24k(wav_path, user_wav, agent_wav)

    events: list[dict[str, object]] = []
    for f in trace.handoff_frames:
        events.append({"frame": f, "t_ms": f * FRAME_MS, "event": tokens.handoff_str})
    for f in trace.cancel_frames:
        events.append({"frame": f, "t_ms": f * FRAME_MS, "event": tokens.cancel_str})
    for f, tid in trace.injected_frames:
        if tid == tokens.result_start_id:
            events.append({"frame": f, "t_ms": f * FRAME_MS, "event": tokens.result_start_str})
        elif tid == tokens.result_end_id:
            events.append({"frame": f, "t_ms": f * FRAME_MS, "event": tokens.result_end_str})
    events.sort(key=lambda e: int(e["frame"]))

    trace_path = out_dir / f"{sample.metadata.episode_id}.trace.json"
    payload = {
        "episode_id": sample.metadata.episode_id,
        "scenario": sample.metadata.scenario,
        "num_frames": sample.num_frames,
        "user_transcript": sample.metadata.user_transcript,
        "decoded_agent_text": decoded_text,
        "events": events,
        "completed_summaries": [
            {"frame": f, "t_ms": f * FRAME_MS, "summary": s}
            for f, s in trace.completed_summaries
        ],
        "stereo_wav": wav_path.name,
    }
    trace_path.write_text(json.dumps(payload, indent=2) + "\n", encoding="utf-8")
    return wav_path, trace_path


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Export playable stereo demo from VoiceRouterSession.")
    parser.add_argument("--shards", type=Path, required=True)
    parser.add_argument("--out", type=Path, required=True)
    parser.add_argument("--mode", choices=("oracle", "checkpoint"), default="oracle")
    parser.add_argument("--checkpoint", type=Path, default=None)
    parser.add_argument("--codec", choices=("stub", "mimi"), default="stub")
    parser.add_argument("--device", default="cuda")
    parser.add_argument("--tokenizer", choices=("hash", "spm"), default="hash")
    parser.add_argument("--spm-model", type=Path, default=None)
    parser.add_argument("--limit", type=int, default=3, help="Number of episodes to export")
    args = parser.parse_args(argv)

    shard_paths = list_shards(args.shards)[: max(1, args.limit)]
    if not shard_paths:
        print(f"No shards found in {args.shards}")
        return 1

    tok = create_tokenizer(args.tokenizer, spm_model=args.spm_model)
    user_dec: AudioDecoder = (
        RealMimiDecoder(device=args.device) if args.codec == "mimi" else StubAudioDecoder(150.0)
    )
    agent_dec: AudioDecoder = (
        user_dec if args.codec == "mimi" else StubAudioDecoder(220.0)
    )

    ckpt_model: MoshiCheckpointModel | None = None
    if args.mode == "checkpoint":
        if args.checkpoint is None:
            raise ValueError("--checkpoint <dir> is required when --mode checkpoint")
        ckpt_model = MoshiCheckpointModel(args.checkpoint, device=args.device)

    try:
        for path in shard_paths:
            sample = load_shard(path)
            model: FrameStepModel = (
                ckpt_model if ckpt_model is not None else OracleStepModel(sample)
            )
            session = VoiceRouterSession(model=model, tokenizer=tok)
            delay_frames = 20 if sample.metadata.scenario == "barge_in_abort" else 6
            trace = session.run_stream(
                sample.user_audio_codes,
                default_command=sample.metadata.user_transcript or "Run check",
                default_result=(
                    sample.metadata.result_spans[0].text
                    if sample.metadata.result_spans
                    else "All checks passed cleanly."
                ),
                result_delay_frames=delay_frames,
            )
            decoded = tok.decode(trace.emitted_text_tokens)
            wav_p, trace_p = export_session_demo(
                sample, trace, args.out, user_dec, agent_dec, decoded_text=decoded
            )
            print(f"Exported {wav_p.name} + {trace_p.name}")
    finally:
        if ckpt_model is not None:
            ckpt_model.close()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
