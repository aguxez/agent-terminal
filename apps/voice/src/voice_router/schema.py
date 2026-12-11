"""Core 12.5 Hz 4-track synchronized schema, control tokens, and shard I/O."""

from __future__ import annotations

import json
from dataclasses import asdict, dataclass, field
from enum import Enum
from pathlib import Path
from typing import Any

import numpy as np

FRAME_RATE_HZ: float = 12.5
FRAME_MS: int = 80
SAMPLE_RATE_HZ: int = 24_000
SAMPLES_PER_FRAME: int = int(SAMPLE_RATE_HZ / FRAME_RATE_HZ)  # 1920 samples @ 24 kHz
AUDIO_CODEBOOKS: int = 8
ACOUSTIC_DELAY_FRAMES: int = 2  # 160 ms inner-monologue lead over agent audio


class InjectionMode(str, Enum):
    """How external <RESULT> events enter the Temporal Transformer."""

    INLINE_FORCE_DECODE = "inline_force_decode"
    RESIDUAL_STREAM = "residual_stream"


class ScenarioKind(str, Enum):
    """Episode category used for stratified sampling and evaluation."""

    COMMAND = "command"
    THINKING_OUT_LOUD = "thinking_out_loud"
    BARGE_IN_ABORT = "barge_in_abort"
    HARD_NEGATIVE = "hard_negative"
    MID_CLAUSE_RESULT = "mid_clause_result"
    QUEUED_RESULTS = "queued_results"
    REPLAY_CHAT = "replay_chat"


@dataclass(frozen=True)
class ControlTokens:
    """Single-token control vocabulary for the 12.5 Hz inner-monologue stream.

    IDs sit above a base vocabulary offset (32_000 by default for SentencePiece)
    so special tokens never collide with ordinary text pieces.
    """

    # Moshi's own text pad (existing_text_padding_id) and end-of-pad, which marks the frame before a word.
    pad_id: int = 3
    epad_id: int = 0
    handoff_id: int = 32_000
    cancel_id: int = 32_001
    result_start_id: int = 32_002
    result_end_id: int = 32_003

    handoff_str: str = "<HANDOFF>"
    cancel_str: str = "<CANCEL>"
    result_start_str: str = "<RESULT_START>"
    result_end_str: str = "<RESULT_END>"

    def special_str_to_id(self) -> dict[str, int]:
        return {
            self.handoff_str: self.handoff_id,
            self.cancel_str: self.cancel_id,
            self.result_start_str: self.result_start_id,
            self.result_end_str: self.result_end_id,
        }

    def id_to_special_str(self) -> dict[int, str]:
        return {v: k for k, v in self.special_str_to_id().items()}


DEFAULT_TOKENS = ControlTokens()


@dataclass
class SpanAnnotation:
    """Frame-indexed annotation for ground-truth evaluation."""

    kind: str
    start_frame: int
    end_frame: int
    text: str = ""


@dataclass
class EpisodeMetadata:
    """Metadata stored alongside each frame-aligned 4-track shard."""

    episode_id: str
    scenario: str
    num_frames: int
    is_replay: bool = False
    user_transcript: str = ""
    agent_transcript: str = ""
    expected_handoff_frames: list[int] = field(default_factory=list)
    user_intent_end_frames: list[int] = field(default_factory=list)
    expected_cancel_frames: list[int] = field(default_factory=list)
    barge_in_start_frames: list[int] = field(default_factory=list)
    result_spans: list[SpanAnnotation] = field(default_factory=list)
    active_clause_end_frames: list[int] = field(default_factory=list)
    narration_start_frames: list[int] = field(default_factory=list)
    hard_negative_spans: list[SpanAnnotation] = field(default_factory=list)

    def to_dict(self) -> dict[str, Any]:
        return asdict(self)

    @classmethod
    def from_dict(cls, raw: dict[str, Any]) -> EpisodeMetadata:
        data = dict(raw)
        data["result_spans"] = [SpanAnnotation(**s) for s in data.get("result_spans", [])]
        data["hard_negative_spans"] = [
            SpanAnnotation(**s) for s in data.get("hard_negative_spans", [])
        ]
        return cls(**data)


@dataclass
class TrackSample:
    """4-track synchronized sample aligned to Moshi's 12.5 Hz frame grid.

    Shapes:
      user_audio_codes:  [K, T] int32 (Mimi RVQ codes, input; loss masked)
      agent_audio_codes: [K, T] int32 (Mimi RVQ codes, output; loss active)
      agent_text_tokens: [T]    int32 (inner monologue + inline injected <RESULT>)
      system_event_mask: [T]    bool  (True on injected <RESULT_START>..<RESULT_END>)
    """

    user_audio_codes: np.ndarray
    agent_audio_codes: np.ndarray
    agent_text_tokens: np.ndarray
    system_event_mask: np.ndarray
    metadata: EpisodeMetadata

    @property
    def num_frames(self) -> int:
        return int(self.agent_text_tokens.shape[0])

    @property
    def num_codebooks(self) -> int:
        return int(self.user_audio_codes.shape[0])

    def validate_shapes(self) -> list[str]:
        errors: list[str] = []
        if self.user_audio_codes.ndim != 2:
            errors.append(f"user_audio_codes must be 2D [K, T], got {self.user_audio_codes.shape}")
        if self.agent_audio_codes.ndim != 2:
            errors.append(f"agent_audio_codes must be 2D [K, T], got {self.agent_audio_codes.shape}")
        if self.agent_text_tokens.ndim != 1:
            errors.append(f"agent_text_tokens must be 1D [T], got {self.agent_text_tokens.shape}")
        if self.system_event_mask.ndim != 1:
            errors.append(f"system_event_mask must be 1D [T], got {self.system_event_mask.shape}")
        if errors:
            return errors

        k_u, t_u = self.user_audio_codes.shape
        k_a, t_a = self.agent_audio_codes.shape
        t_txt = self.agent_text_tokens.shape[0]
        t_mask = self.system_event_mask.shape[0]

        if k_u != k_a:
            errors.append(f"codebook count mismatch: user={k_u} vs agent={k_a}")
        if not (t_u == t_a == t_txt == t_mask == self.metadata.num_frames):
            errors.append(
                "frame count mismatch: "
                f"user={t_u}, agent={t_a}, text={t_txt}, mask={t_mask}, "
                f"meta={self.metadata.num_frames}"
            )
        if self.system_event_mask.dtype != np.bool_:
            errors.append(f"system_event_mask must be bool, got {self.system_event_mask.dtype}")
        return errors


def _try_import_safetensors() -> Any | None:
    try:
        from safetensors import numpy as st_np

        return st_np
    except ImportError:
        return None


def save_shard(sample: TrackSample, out_dir: Path, prefer_safetensors: bool = True) -> Path:
    """Persist a TrackSample as .safetensors (when installed) or .npz + .json metadata."""
    out_dir.mkdir(parents=True, exist_ok=True)
    stem = sample.metadata.episode_id
    arrays = {
        "user_audio_codes": np.asarray(sample.user_audio_codes, dtype=np.int32),
        "agent_audio_codes": np.asarray(sample.agent_audio_codes, dtype=np.int32),
        "agent_text_tokens": np.asarray(sample.agent_text_tokens, dtype=np.int32),
        # safetensors numpy backend stores bools cleanly as uint8 across versions
        "system_event_mask": np.asarray(sample.system_event_mask, dtype=np.uint8),
    }

    st_np = _try_import_safetensors() if prefer_safetensors else None
    if st_np is not None:
        tensor_path = out_dir / f"{stem}.safetensors"
        st_np.save_file(arrays, str(tensor_path))
    else:
        tensor_path = out_dir / f"{stem}.npz"
        np.savez_compressed(tensor_path, **arrays)

    meta_path = out_dir / f"{stem}.meta.json"
    meta_path.write_text(json.dumps(sample.metadata.to_dict(), indent=2), encoding="utf-8")
    return tensor_path


def load_shard(tensor_path: Path) -> TrackSample:
    """Load a TrackSample from .safetensors or .npz alongside its .meta.json."""
    stem = tensor_path.stem
    meta_path = tensor_path.with_name(f"{stem}.meta.json")
    metadata = EpisodeMetadata.from_dict(json.loads(meta_path.read_text(encoding="utf-8")))

    if tensor_path.suffix == ".safetensors":
        st_np = _try_import_safetensors()
        if st_np is None:
            raise RuntimeError("safetensors package is required to load .safetensors shards")
        arrays = st_np.load_file(str(tensor_path))
    else:
        with np.load(tensor_path) as data:
            arrays = {k: data[k] for k in data.files}

    return TrackSample(
        user_audio_codes=np.asarray(arrays["user_audio_codes"], dtype=np.int32),
        agent_audio_codes=np.asarray(arrays["agent_audio_codes"], dtype=np.int32),
        agent_text_tokens=np.asarray(arrays["agent_text_tokens"], dtype=np.int32),
        system_event_mask=np.asarray(arrays["system_event_mask"], dtype=np.bool_),
        metadata=metadata,
    )


def list_shards(shard_dir: Path) -> list[Path]:
    """Return all .safetensors and .npz shards in deterministic order."""
    shards = list(shard_dir.glob("*.safetensors")) + list(shard_dir.glob("*.npz"))
    return sorted(shards, key=lambda p: p.name)
