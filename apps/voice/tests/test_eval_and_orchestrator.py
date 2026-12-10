"""Tests for offline evaluation metrics and mocked async orchestrator."""

from __future__ import annotations

import tempfile
import unittest
from pathlib import Path

from voice_router.data.encode_mimi import StubMimiCodec, encode_directory
from voice_router.data.synthesize import generate_dataset
from voice_router.eval.metrics import evaluate_predictions, word_error_rate
from voice_router.eval.mock_orchestrator import MockAsyncOrchestrator, normalize_for_speech
from voice_router.eval.run_eval import build_oracle_predictions, run_mock_orchestrator_smoke
from voice_router.schema import DEFAULT_TOKENS, InjectionMode, list_shards, load_shard
from voice_router.train.injection import create_injector


class TestEvalAndOrchestrator(unittest.TestCase):
    def test_oracle_eval_achieves_perfect_scores_and_catches_false_barge_in(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            raw_dir = Path(tmp) / "raw"
            shard_dir = Path(tmp) / "shards"
            generate_dataset(raw_dir, num_episodes=14, seed=13)
            encode_directory(raw_dir, shard_dir, StubMimiCodec(), prefer_safetensors=False)
            samples = [load_shard(p) for p in list_shards(shard_dir)]

            preds = build_oracle_predictions(samples)
            report = evaluate_predictions(samples, preds)
            self.assertAlmostEqual(report.handoff_precision, 1.0)
            self.assertAlmostEqual(report.handoff_recall, 1.0)
            self.assertAlmostEqual(report.handoff_f1, 1.0)
            self.assertAlmostEqual(report.false_barge_in_rate, 0.0)
            self.assertAlmostEqual(report.result_wer, 0.0)
            self.assertAlmostEqual(report.clause_integrity_rate, 1.0)

            # Inject a spurious <CANCEL> inside a hard-negative span and verify it is caught.
            for sample, pred in zip(samples, preds):
                if sample.metadata.hard_negative_spans:
                    span = sample.metadata.hard_negative_spans[0]
                    pred.pred_text_tokens[span.start_frame + 1] = DEFAULT_TOKENS.cancel_id
                    break
            degraded = evaluate_predictions(samples, preds)
            self.assertGreater(degraded.false_barge_in_rate, 0.0)

    def test_normalize_for_speech_strips_paths_hashes_and_tracebacks(self) -> None:
        raw = (
            "Traceback (most recent call last):\n"
            "  File /home/user/repo/crates/host/main.rs\n"
            "Build failed in /home/user/repo/app at commit 02cead30a1b2 with exit_code 1\n"
        )
        spoken = normalize_for_speech(raw)
        self.assertNotIn("/home/user", spoken)
        self.assertNotIn("02cead30a1b2", spoken)
        self.assertNotIn("Traceback", spoken)
        self.assertIn("the workspace", spoken)
        self.assertIn("the latest commit", spoken)

    def test_mock_orchestrator_cancels_and_coalesces(self) -> None:
        inj = create_injector(InjectionMode.INLINE_FORCE_DECODE, DEFAULT_TOKENS)
        orch = MockAsyncOrchestrator(injector=inj, tokens=DEFAULT_TOKENS)

        orch.on_handoff(frame_idx=0, command="build", raw_result="Build passed.", delay_frames=5)
        cancelled = orch.on_cancel()
        self.assertEqual(cancelled, 1)

        # Cancelled job must not emit anything at frame 5.
        for f in range(0, 8):
            self.assertIsNone(orch.step(frame_idx=f, in_active_clause=False))
        self.assertEqual(orch.completed_summaries, [])

        # Two jobs finishing at the same frame coalesce into one <RESULT> payload.
        orch.on_handoff(frame_idx=10, command="a", raw_result="Tests green.", delay_frames=4)
        orch.on_handoff(frame_idx=12, command="b", raw_result="Lint clean.", delay_frames=2)
        tok = orch.step(frame_idx=14, in_active_clause=False)
        self.assertEqual(tok, DEFAULT_TOKENS.result_start_id)
        self.assertEqual(len(orch.completed_summaries), 1)
        self.assertIn("Tests green.", orch.completed_summaries[0][1])
        self.assertIn("Lint clean.", orch.completed_summaries[0][1])

    def test_mock_orchestrator_smoke_buffers_until_clause_end(self) -> None:
        smoke = run_mock_orchestrator_smoke()
        self.assertGreater(smoke["injected_token_count"], 2)
        # Job finishes at frame 15, active clause ends at 18 -> first injection at frame 19.
        self.assertEqual(smoke["first_injected_frame"], 19)

    def test_word_error_rate(self) -> None:
        self.assertAlmostEqual(word_error_rate("Tests passed: 42 green.", "tests passed 42 green"), 0.0)
        self.assertAlmostEqual(word_error_rate("one two three four", "one two five four"), 0.25)


if __name__ == "__main__":
    unittest.main()
