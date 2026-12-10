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
from voice_router.eval.mock_orchestrator import MockAsyncOrchestrator
from voice_router.eval.run_eval import main as run_eval_main
from voice_router.runtime.demo import main as demo_main
from voice_router.runtime.session import FrameOutput, VoiceRouterSession
from voice_router.schema import (
    DEFAULT_TOKENS,
    SAMPLE_RATE_HZ,
    EpisodeMetadata,
    InjectionMode,
    ScenarioKind,
    TrackSample,
    load_shard,
)
from voice_router.train.injection import create_injector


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

    def test_orchestrator_uses_injected_tokenizer_and_session_debounces_handoff(self) -> None:
        class FixedTokenizer:
            @property
            def vocab_size(self) -> int:
                return 32_004

            def encode(self, text: str) -> list[int]:
                return [42, 43] if text else []

            def decode(self, token_ids: list[int]) -> str:
                return "ok"

        injector = create_injector(InjectionMode.INLINE_FORCE_DECODE, DEFAULT_TOKENS)
        orch = MockAsyncOrchestrator(injector=injector, tokenizer=FixedTokenizer())
        orch.on_handoff(frame_idx=0, command="test", raw_result="passed", delay_frames=1)
        emitted = [orch.step(frame_idx=f, in_active_clause=False) for f in range(1, 6)]
        self.assertEqual(
            emitted[:4],
            [DEFAULT_TOKENS.result_start_id, 42, 43, DEFAULT_TOKENS.result_end_id],
        )

        class BurstyHandoffModel:
            def reset(self) -> None:
                return None

            def step(
                self,
                frame_idx: int,
                user_audio_frame: np.ndarray,
                forced_text_token: int | None = None,
            ) -> FrameOutput:
                del user_audio_frame
                if forced_text_token is not None:
                    tok = forced_text_token
                elif frame_idx in (10, 11, 12):
                    tok = DEFAULT_TOKENS.handoff_id
                else:
                    tok = DEFAULT_TOKENS.pad_id
                return FrameOutput(text_token=tok, audio_codes=np.zeros(8, dtype=np.int32))

        session = VoiceRouterSession(
            model=BurstyHandoffModel(),
            tokenizer=FixedTokenizer(),
            handoff_debounce_frames=12,
        )
        trace = session.run_stream(np.zeros((8, 25), dtype=np.int32), result_delay_frames=3)
        self.assertEqual(trace.handoff_frames, [10])
        self.assertEqual(len(trace.completed_summaries), 1)

    def test_eval_debounces_bursty_handoffs_and_handles_drifting_mimi_silence(self) -> None:
        num_frames = 80
        # Non-zero varying codes (simulating Mimi where silence never repeats frame 0's exact code).
        agent_audio = np.arange(1, 8 * num_frames + 1, dtype=np.int32).reshape(8, num_frames)
        user_audio = np.ones((8, num_frames), dtype=np.int32)
        text = np.full(num_frames, DEFAULT_TOKENS.pad_id, dtype=np.int32)
        text[53] = DEFAULT_TOKENS.handoff_id
        text[54] = DEFAULT_TOKENS.handoff_id
        text[62] = DEFAULT_TOKENS.cancel_id
        mask = np.zeros(num_frames, dtype=np.bool_)

        meta = EpisodeMetadata(
            episode_id="debounce_and_mimi",
            scenario=ScenarioKind.BARGE_IN_ABORT.value,
            num_frames=num_frames,
            user_intent_end_frames=[52],
            expected_handoff_frames=[54],
            barge_in_start_frames=[60],
            expected_cancel_frames=[62],
        )
        sample = TrackSample(
            user_audio_codes=user_audio,
            agent_audio_codes=agent_audio,
            agent_text_tokens=text,
            system_event_mask=mask,
            metadata=meta,
        )
        pred = EpisodePrediction(
            episode_id="debounce_and_mimi",
            pred_text_tokens=text.copy(),
            pred_audio_codes=agent_audio.copy(),
        )
        report = evaluate_predictions([sample], [pred])
        self.assertAlmostEqual(report.handoff_precision, 1.0)
        self.assertAlmostEqual(report.handoff_recall, 1.0)
        # First text_halted frame after cancel_frame=62 is 63 -> (63 - 60) * 80 ms = 240 ms.
        self.assertAlmostEqual(report.barge_in_abort_p50_ms, 240.0)


if __name__ == "__main__":
    unittest.main()
