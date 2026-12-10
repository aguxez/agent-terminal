"""Tests for masked loss, control-token upweighting, replay mixing, and event injection."""

from __future__ import annotations

import tempfile
import unittest
from pathlib import Path

import numpy as np

from voice_router.data.encode_mimi import StubMimiCodec, encode_directory
from voice_router.data.synthesize import generate_dataset
from voice_router.schema import DEFAULT_TOKENS, InjectionMode
from voice_router.train.dataset import ReplayMixingDataset
from voice_router.train.injection import FrameStepContext, create_injector
from voice_router.train.loss import LossConfig, build_text_token_weights, compute_masked_loss_numpy


class TestLossAndInjection(unittest.TestCase):
    def test_masked_result_tokens_contribute_zero_loss(self) -> None:
        toks = DEFAULT_TOKENS
        # [PAD, <HANDOFF>, word, <RESULT_START>, word, <RESULT_END>, word]
        text = np.array(
            [toks.pad_id, toks.handoff_id, 42, toks.result_start_id, 99, toks.result_end_id, 55],
            dtype=np.int32,
        )
        mask = np.array([False, False, False, True, True, True, False], dtype=np.bool_)
        cfg = LossConfig(
            handoff_token_weight=12.0,
            post_result_first_token_weight=6.0,
            pad_token_weight=0.1,
        )

        weights = build_text_token_weights(text, mask, cfg=cfg, tokens=toks)
        self.assertAlmostEqual(float(weights[0]), 0.1)
        self.assertAlmostEqual(float(weights[1]), 12.0)
        self.assertAlmostEqual(float(weights[2]), 1.0)
        self.assertTrue(np.all(weights[3:6] == 0.0))
        self.assertAlmostEqual(float(weights[6]), 6.0)

        rng = np.random.default_rng(5)
        vocab = toks.result_end_id + 10
        logits_a = rng.standard_normal((1, text.shape[0], vocab)).astype(np.float32)
        logits_b = logits_a.copy()
        # Wildly perturb logits on masked <RESULT> frames; loss must remain identical.
        logits_b[0, 3:6, :] += 100.0

        loss_a = compute_masked_loss_numpy(logits_a, text[None, :], mask[None, :], cfg=cfg, tokens=toks)
        loss_b = compute_masked_loss_numpy(logits_b, text[None, :], mask[None, :], cfg=cfg, tokens=toks)
        self.assertAlmostEqual(loss_a["text_loss"], loss_b["text_loss"], places=6)

    def test_inline_injector_waits_for_active_clause_to_finish(self) -> None:
        inj = create_injector(InjectionMode.INLINE_FORCE_DECODE, DEFAULT_TOKENS)
        inj.enqueue_result([101, 102])

        # While agent is mid-clause, inline injector buffers the result.
        self.assertIsNone(inj.next_forced_text_token(FrameStepContext(frame_idx=10, in_active_clause=True)))
        self.assertEqual(inj.pending_count(), 1)

        # Once clause ends, it drains <RESULT_START>, 101, 102, <RESULT_END>.
        emitted = [
            inj.next_forced_text_token(FrameStepContext(frame_idx=11 + i, in_active_clause=False))
            for i in range(4)
        ]
        self.assertEqual(
            emitted,
            [DEFAULT_TOKENS.result_start_id, 101, 102, DEFAULT_TOKENS.result_end_id],
        )
        self.assertEqual(inj.pending_count(), 0)

    def test_residual_injector_emits_immediately_even_mid_clause(self) -> None:
        inj = create_injector(InjectionMode.RESIDUAL_STREAM, DEFAULT_TOKENS)
        inj.enqueue_result([201])
        tok = inj.next_forced_text_token(FrameStepContext(frame_idx=5, in_active_clause=True))
        self.assertEqual(tok, DEFAULT_TOKENS.result_start_id)

    def test_replay_mixing_dataset_samples_both_pools(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            raw_dir = Path(tmp) / "raw"
            shard_dir = Path(tmp) / "shards"
            generate_dataset(raw_dir, num_episodes=14, seed=1)
            encode_directory(raw_dir, shard_dir, StubMimiCodec(), prefer_safetensors=False)

            ds = ReplayMixingDataset(shard_dir=shard_dir, replay_ratio=0.35, max_frames=200)
            rng = np.random.default_rng(0)
            batch = ds.sample_batch(batch_size=20, rng=rng)
            self.assertEqual(batch.agent_text_tokens.shape[0], 20)
            self.assertTrue(any(batch.is_replay))
            self.assertTrue(any(not r for r in batch.is_replay))


if __name__ == "__main__":
    unittest.main()
