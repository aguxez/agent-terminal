"""Shard dataset loader with deterministic train/val split and replay mixing."""

from __future__ import annotations

from dataclasses import dataclass
from pathlib import Path
from typing import Literal

import numpy as np

from voice_router.schema import TrackSample, list_shards, load_shard

SplitKind = Literal["all", "train", "val"]


@dataclass
class Batch:
    """Collated padded batch of 4-track samples."""

    user_audio_codes: np.ndarray  # [B, K, T]
    agent_audio_codes: np.ndarray  # [B, K, T]
    agent_text_tokens: np.ndarray  # [B, T]
    system_event_mask: np.ndarray  # [B, T]
    episode_ids: list[str]
    is_replay: list[bool]


def _partition_paths(paths: list[Path], split: SplitKind, val_ratio: float) -> list[Path]:
    if split == "all" or not paths or val_ratio <= 0.0:
        return list(paths)
    if len(paths) == 1:
        return list(paths)
    val_count = max(1, int(round(len(paths) * val_ratio)))
    val_count = min(val_count, len(paths) - 1)
    if split == "val":
        return list(paths[-val_count:])
    return list(paths[:-val_count])


class ReplayMixingDataset:
    """Mixes synthetic routing shards with general-conversation replay shards."""

    def __init__(
        self,
        shard_dir: Path,
        replay_ratio: float = 0.25,
        max_frames: int = 750,
        split: SplitKind = "all",
        val_ratio: float = 0.1,
    ) -> None:
        if not 0.0 <= replay_ratio < 1.0:
            raise ValueError(f"replay_ratio must be in [0, 1), got {replay_ratio}")
        if not 0.0 <= val_ratio < 0.5:
            raise ValueError(f"val_ratio must be in [0, 0.5), got {val_ratio}")
        self.max_frames = max_frames
        self.replay_ratio = replay_ratio
        self.split = split

        all_routing: list[Path] = []
        all_replay: list[Path] = []
        for path in list_shards(shard_dir):
            sample = load_shard(path)
            if sample.metadata.is_replay:
                all_replay.append(path)
            else:
                all_routing.append(path)

        self.routing_paths = _partition_paths(all_routing, split, val_ratio)
        self.replay_paths = _partition_paths(all_replay, split, val_ratio)

        if not self.routing_paths and not self.replay_paths:
            raise ValueError(f"No shards found in {shard_dir} for split={split!r}")

    @property
    def all_paths(self) -> list[Path]:
        return [*self.routing_paths, *self.replay_paths]

    def sample_batch(self, batch_size: int, rng: np.random.Generator) -> Batch:
        chosen: list[TrackSample] = []
        for _ in range(batch_size):
            use_replay = bool(self.replay_paths) and (
                not self.routing_paths or rng.random() < self.replay_ratio
            )
            pool = self.replay_paths if use_replay else self.routing_paths
            path = pool[int(rng.integers(0, len(pool)))]
            chosen.append(load_shard(path))
        return collate_samples(chosen, max_frames=self.max_frames)

    def iter_batches(self, batch_size: int) -> list[Batch]:
        """Deterministic single pass over all shards in this split (for validation)."""
        paths = self.all_paths
        batches: list[Batch] = []
        for i in range(0, len(paths), batch_size):
            chunk = [load_shard(p) for p in paths[i : i + batch_size]]
            batches.append(collate_samples(chunk, max_frames=self.max_frames))
        return batches


def collate_samples(samples: list[TrackSample], max_frames: int = 750) -> Batch:
    """Pad/truncate a list of TrackSamples into a single numpy Batch."""
    if not samples:
        raise ValueError("Cannot collate empty batch")

    k = samples[0].num_codebooks
    max_t = min(max_frames, max(s.num_frames for s in samples))
    bsz = len(samples)

    user_audio = np.zeros((bsz, k, max_t), dtype=np.int32)
    agent_audio = np.zeros((bsz, k, max_t), dtype=np.int32)
    agent_text = np.zeros((bsz, max_t), dtype=np.int32)
    event_mask = np.zeros((bsz, max_t), dtype=np.bool_)

    for i, s in enumerate(samples):
        t = min(s.num_frames, max_t)
        user_audio[i, :, :t] = s.user_audio_codes[:, :t]
        agent_audio[i, :, :t] = s.agent_audio_codes[:, :t]
        agent_text[i, :t] = s.agent_text_tokens[:t]
        event_mask[i, :t] = s.system_event_mask[:t]

    return Batch(
        user_audio_codes=user_audio,
        agent_audio_codes=agent_audio,
        agent_text_tokens=agent_text,
        system_event_mask=event_mask,
        episode_ids=[s.metadata.episode_id for s in samples],
        is_replay=[s.metadata.is_replay for s in samples],
    )
