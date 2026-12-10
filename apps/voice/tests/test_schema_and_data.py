"""Tests for 12.5 Hz 4-track schema, synthesis, augmentation, encoding, and validation."""

from __future__ import annotations

import tempfile
import unittest
from pathlib import Path

import numpy as np

from voice_router.data.augment import AugmentConfig, augment_user_audio
from voice_router.data.encode_mimi import StubMimiCodec, encode_directory
from voice_router.data.synthesize import build_episode, generate_dataset
from voice_router.data.validate import render_timeline, validate_sample
from voice_router.schema import DEFAULT_TOKENS, ScenarioKind, list_shards, load_shard


class TestSchemaAndDataPipeline(unittest.TestCase):
    def test_all_scenarios_encode_and_validate_cleanly(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            raw_dir = Path(tmp) / "raw"
            shard_dir = Path(tmp) / "shards"
            plans = generate_dataset(raw_dir, num_episodes=len(ScenarioKind), seed=11)
            self.assertEqual(len(plans), len(ScenarioKind))

            shards = encode_directory(raw_dir, shard_dir, StubMimiCodec(), prefer_safetensors=False)
            self.assertEqual(len(shards), len(ScenarioKind))

            seen_scenarios: set[str] = set()
            for shard_path in list_shards(shard_dir):
                sample = load_shard(shard_path)
                self.assertEqual(validate_sample(sample), [])
                seen_scenarios.add(sample.metadata.scenario)
                timeline = render_timeline(sample, width=80)
                self.assertIn("USER", timeline)
                self.assertIn("EVENT", timeline)

            self.assertEqual(seen_scenarios, {s.value for s in ScenarioKind})

    def test_hard_negative_has_no_handoff_or_cancel(self) -> None:
        rng = np.random.default_rng(3)
        ep = build_episode("ep_neg", ScenarioKind.HARD_NEGATIVE, rng)
        self.assertFalse(np.any(ep.agent_text_tokens == DEFAULT_TOKENS.handoff_id))
        self.assertFalse(np.any(ep.agent_text_tokens == DEFAULT_TOKENS.cancel_id))
        self.assertEqual(len(ep.metadata.hard_negative_spans), 1)

    def test_augment_user_audio_preserves_shape_and_range(self) -> None:
        rng = np.random.default_rng(9)
        user = rng.uniform(-0.4, 0.4, size=19_200).astype(np.float32)
        agent = rng.uniform(-0.4, 0.4, size=19_200).astype(np.float32)
        cfg = AugmentConfig(reverb_prob=1.0, echo_bleed_prob=1.0)
        aug = augment_user_audio(user, agent, rng, cfg=cfg)
        self.assertEqual(aug.shape, user.shape)
        self.assertLessEqual(float(np.max(np.abs(aug))), 1.0)
        self.assertGreater(float(np.mean(np.abs(aug - user))), 1e-4)


if __name__ == "__main__":
    unittest.main()
