"""Tests for Phase 3 additions: per-scenario eval breakdown, failure cases, and stereo demo export."""

from __future__ import annotations

import json
import tempfile
import unittest
import wave
from pathlib import Path

import numpy as np

from voice_router.data.encode_mimi import StubMimiCodec, encode_directory
from voice_router.data.synthesize import generate_dataset
from voice_router.eval.metrics import (
    EpisodePrediction,
    evaluate_predictions,
    format_eval_summary,
)
from voice_router.eval.run_eval import main as run_eval_main
from voice_router.runtime.demo import main as demo_main
from voice_router.schema import (
    DEFAULT_TOKENS,
    SAMPLE_RATE_HZ,
    ScenarioKind,
    load_shard,
)


class TestPhase3EvalAndDemo(unittest.TestCase):
    def test_per_scenario_breakdown_cancel_prf_and_failure_cases(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            raw_dir = Path(tmp) / "raw"
            shard_dir = Path(tmp) / "shards"
            generate_dataset(raw_dir, num_episodes=7, seed=31)
            shards = encode_directory(raw_dir, shard_dir, StubMimiCodec(), prefer_safetensors=False)
            samples = [load_shard(p) for p in shards]

            preds: list[EpisodePrediction] = []
            for s in samples:
                pred_text = s.agent_text_tokens.copy()
                narrated = [sp.text for sp in s.metadata.result_spans]
                if s.metadata.scenario == ScenarioKind.THINKING_OUT_LOUD.value:
                    # Inject a false-positive <HANDOFF> in thinking_out_loud.
                    pred_text[20] = DEFAULT_TOKENS.handoff_id
                elif s.metadata.scenario == ScenarioKind.BARGE_IN_ABORT.value:
                    # Drop the expected <CANCEL> to produce a cancel FN.
                    pred_text[pred_text == DEFAULT_TOKENS.cancel_id] = DEFAULT_TOKENS.pad_id
                elif s.metadata.scenario == ScenarioKind.COMMAND.value and narrated:
                    # Corrupt narrated result to trigger a high_wer failure case.
                    narrated[0] = "completely wrong words here"
                preds.append(
                    EpisodePrediction(
                        episode_id=s.metadata.episode_id,
                        pred_text_tokens=pred_text,
                        pred_audio_codes=s.agent_audio_codes.copy(),
                        narrated_results=narrated,
                    )
                )

            report = evaluate_predictions(samples, preds)
            self.assertEqual(report.per_scenario[ScenarioKind.THINKING_OUT_LOUD.value].handoff_fp, 1)
            self.assertEqual(report.per_scenario[ScenarioKind.BARGE_IN_ABORT.value].cancel_fn, 1)
            self.assertLess(report.cancel_recall, 1.0)
            kinds = {fc.kind for fc in report.failure_cases}
            self.assertIn("fp_handoff", kinds)
            self.assertIn("fn_cancel", kinds)
            self.assertIn("high_wer", kinds)

            summary = format_eval_summary(report)
            self.assertIn("thinking_out_loud", summary)
            self.assertIn("Top failure cases", summary)

    def test_run_eval_split_val_and_demo_stereo_wav_export(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            raw_dir = Path(tmp) / "raw"
            shard_dir = Path(tmp) / "shards"
            demo_dir = Path(tmp) / "demo"
            report_path = Path(tmp) / "val_report.json"

            generate_dataset(raw_dir, num_episodes=14, seed=41)
            encode_directory(raw_dir, shard_dir, StubMimiCodec(), prefer_safetensors=False)

            rc = run_eval_main(
                [
                    "--shards",
                    str(shard_dir),
                    "--mode",
                    "oracle",
                    "--split",
                    "val",
                    "--val-ratio",
                    "0.2",
                    "--summary",
                    "--out",
                    str(report_path),
                ]
            )
            self.assertEqual(rc, 0)
            eval_payload = json.loads(report_path.read_text(encoding="utf-8"))
            self.assertEqual(eval_payload["split"], "val")
            self.assertLess(eval_payload["eval_report"]["episodes_evaluated"], 14)

            rc_demo = demo_main(
                [
                    "--shards",
                    str(shard_dir),
                    "--out",
                    str(demo_dir),
                    "--mode",
                    "oracle",
                    "--codec",
                    "stub",
                    "--limit",
                    "2",
                ]
            )
            self.assertEqual(rc_demo, 0)
            wavs = sorted(demo_dir.glob("*.stereo.wav"))
            traces = sorted(demo_dir.glob("*.trace.json"))
            self.assertEqual(len(wavs), 2)
            self.assertEqual(len(traces), 2)

            with wave.open(str(wavs[0]), "rb") as wf:
                self.assertEqual(wf.getnchannels(), 2)
                self.assertEqual(wf.getframerate(), SAMPLE_RATE_HZ)
                self.assertGreater(wf.getnframes(), 0)

            trace_data = json.loads(traces[0].read_text(encoding="utf-8"))
            event_names = [e["event"] for e in trace_data["events"]]
            self.assertIn(DEFAULT_TOKENS.handoff_str, event_names)
            self.assertIn(DEFAULT_TOKENS.result_start_str, event_names)
            self.assertIn(DEFAULT_TOKENS.result_end_str, event_names)


if __name__ == "__main__":
    unittest.main()
