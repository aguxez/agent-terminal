"""Tests for Phase 2 voice-router additions: tokenizer, TTS, LR schedule, splits, runtime."""

from __future__ import annotations

import json
import tempfile
import unittest
from pathlib import Path

import numpy as np

from voice_router.data.encode_mimi import StubMimiCodec, encode_directory
from voice_router.data.synthesize import build_episode, generate_dataset
from voice_router.data.tokenizer import HashWordTokenizer, create_tokenizer
from voice_router.data.tts import PlaceholderSynthesizer, resample_linear, trim_silence
from voice_router.eval.metrics import EpisodePrediction, evaluate_predictions
from voice_router.eval.run_eval import main as run_eval_main
from voice_router.runtime.session import (
    OracleStepModel,
    VoiceRouterSession,
    extract_narrated_results,
)
from voice_router.schema import (
    DEFAULT_TOKENS,
    SAMPLE_RATE_HZ,
    EpisodeMetadata,
    ScenarioKind,
    TrackSample,
    load_shard,
)
from voice_router.train.dataset import ReplayMixingDataset
from voice_router.train.train_lora import compute_lr, load_train_config, run_dry_run
from voice_router.train.vocab import required_text_embedding_size, required_text_vocab_size


class TestPhase2Pipeline(unittest.TestCase):
    def test_hash_tokenizer_roundtrips_words_and_control_tokens(self) -> None:
        tok = HashWordTokenizer()
        text = "<HANDOFF> Host tests passed <RESULT_START> forty two passed <RESULT_END>"
        ids = tok.encode(text)
        self.assertEqual(ids[0], DEFAULT_TOKENS.handoff_id)
        self.assertIn(DEFAULT_TOKENS.result_start_id, ids)
        self.assertEqual(ids[-1], DEFAULT_TOKENS.result_end_id)

        decoded = tok.decode([DEFAULT_TOKENS.pad_id, *ids, DEFAULT_TOKENS.epad_id])
        self.assertEqual(decoded, text)
        self.assertEqual(required_text_vocab_size(DEFAULT_TOKENS), 32_004)
        self.assertEqual(required_text_embedding_size(DEFAULT_TOKENS), 32_005)
        self.assertIsInstance(create_tokenizer("hash"), HashWordTokenizer)

    def test_resample_linear_and_placeholder_synthesizer(self) -> None:
        src = np.sin(np.linspace(0.0, 2.0 * np.pi, 16_000, dtype=np.float32))
        dst = resample_linear(src, 16_000, SAMPLE_RATE_HZ)
        self.assertEqual(dst.size, SAMPLE_RATE_HZ)

        synth = PlaceholderSynthesizer()
        rng = np.random.default_rng(3)
        clip = synth.synthesize("Run host tests now", "user", rng, min_frames=6)
        self.assertEqual(clip.dtype, np.float32)
        self.assertGreaterEqual(clip.size, 6 * 1920)

    def test_compute_lr_warmup_and_cosine_decay(self) -> None:
        base = 1.5e-4
        self.assertAlmostEqual(compute_lr(0, 100, base, warmup_steps=10), 0.0)
        self.assertAlmostEqual(compute_lr(5, 100, base, warmup_steps=10), base * 0.5)
        self.assertAlmostEqual(compute_lr(10, 100, base, warmup_steps=10), base)
        mid = compute_lr(55, 100, base, warmup_steps=10)
        self.assertLess(mid, base)
        self.assertGreater(mid, base * 0.1)
        self.assertAlmostEqual(compute_lr(100, 100, base, warmup_steps=10), base * 0.1)

    def test_train_config_and_non_overlapping_train_val_splits(self) -> None:
        cfg_path = Path(__file__).resolve().parents[1] / "configs" / "moshi_lora_48gb.yaml"
        cfg = load_train_config(cfg_path)
        self.assertEqual(cfg.save_every_steps, 200)
        self.assertEqual(cfg.eval_every_steps, 100)
        self.assertEqual(cfg.event_injection_mode, "inline_force_decode")
        self.assertIsInstance(cfg.target_modules, str)
        self.assertIn("in_projs", cfg.target_modules)

        with tempfile.TemporaryDirectory() as tmp:
            raw_dir = Path(tmp) / "raw"
            shard_dir = Path(tmp) / "shards"
            generate_dataset(raw_dir, num_episodes=20, seed=11)
            encode_directory(raw_dir, shard_dir, StubMimiCodec(), prefer_safetensors=False)

            train_ds = ReplayMixingDataset(shard_dir, split="train", val_ratio=0.2)
            val_ds = ReplayMixingDataset(shard_dir, split="val", val_ratio=0.2)
            self.assertTrue(train_ds.all_paths)
            self.assertTrue(val_ds.all_paths)
            self.assertEqual(set(train_ds.all_paths) & set(val_ds.all_paths), set())

            summary = run_dry_run(shard_dir, cfg, steps=3, seed=5)
            self.assertGreater(summary["mean_loss"], 0.0)
            self.assertGreater(summary["mean_val_loss"], 0.0)
            self.assertGreater(summary["val_shards"], 0.0)

    def test_streaming_session_handoff_and_barge_in_cancel(self) -> None:
        rng = np.random.default_rng(19)
        codec = StubMimiCodec()

        with tempfile.TemporaryDirectory() as tmp:
            raw_dir = Path(tmp) / "raw"
            shard_dir = Path(tmp) / "shards"
            generate_dataset(raw_dir, num_episodes=7, seed=19)
            shards = encode_directory(raw_dir, shard_dir, codec, prefer_safetensors=False)
            by_scenario = {load_shard(p).metadata.scenario: load_shard(p) for p in shards}

            # Command episode: <HANDOFF> -> delayed <RESULT> injected after active clause.
            cmd_sample = by_scenario[ScenarioKind.COMMAND.value]
            session = VoiceRouterSession(model=OracleStepModel(cmd_sample))
            trace = session.run_stream(
                cmd_sample.user_audio_codes,
                default_command=cmd_sample.metadata.user_transcript,
                default_result="All forty two tests passed cleanly.",
                result_delay_frames=5,
            )
            self.assertEqual(len(trace.handoff_frames), 1)
            self.assertEqual(len(trace.cancel_frames), 0)
            self.assertTrue(trace.injected_frames)
            self.assertEqual(trace.injected_frames[0][1], DEFAULT_TOKENS.result_start_id)
            self.assertEqual(trace.injected_frames[-1][1], DEFAULT_TOKENS.result_end_id)

            # Barge-in abort: <CANCEL> cancels pending job before it fires.
            abort_sample = by_scenario[ScenarioKind.BARGE_IN_ABORT.value]
            abort_session = VoiceRouterSession(model=OracleStepModel(abort_sample))
            abort_trace = abort_session.run_stream(
                abort_sample.user_audio_codes,
                default_command=abort_sample.metadata.user_transcript,
                default_result="Should never be delivered.",
                result_delay_frames=20,
            )
            self.assertEqual(len(abort_trace.handoff_frames), 1)
            self.assertEqual(len(abort_trace.cancel_frames), 1)
            self.assertEqual(abort_trace.injected_frames, [])

        # Sanity check extract_narrated_results decodes the post-<RESULT_END> span.
        tok = HashWordTokenizer()
        cmd_ep2 = build_episode("cmd_dec", ScenarioKind.COMMAND, rng, tokenizer=tok)
        from voice_router.schema import TrackSample

        sample = TrackSample(
            user_audio_codes=codec.encode(cmd_ep2.user_audio, cmd_ep2.metadata.num_frames),
            agent_audio_codes=codec.encode(cmd_ep2.agent_audio, cmd_ep2.metadata.num_frames),
            agent_text_tokens=cmd_ep2.agent_text_tokens,
            system_event_mask=cmd_ep2.system_event_mask,
            metadata=cmd_ep2.metadata,
        )
        narrated = extract_narrated_results(sample.agent_text_tokens, sample, tok)
        self.assertEqual(len(narrated), 1)
        self.assertEqual(narrated[0].lower(), sample.metadata.result_spans[0].text.lower())

    def test_run_eval_cli_runtime_smoke_and_json_output(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            raw_dir = Path(tmp) / "raw"
            shard_dir = Path(tmp) / "shards"
            report_path = Path(tmp) / "report.json"
            generate_dataset(raw_dir, num_episodes=7, seed=23)
            encode_directory(raw_dir, shard_dir, StubMimiCodec(), prefer_safetensors=False)

            rc = run_eval_main(
                ["--shards", str(shard_dir), "--mode", "runtime-smoke", "--out", str(report_path)]
            )
            self.assertEqual(rc, 0)
            payload = json.loads(report_path.read_text(encoding="utf-8"))
            self.assertEqual(payload["mode"], "runtime-smoke")
            self.assertGreater(payload["runtime_smoke"]["handoffs"], 0)
            self.assertGreater(payload["runtime_smoke"]["cancels"], 0)

            with self.assertRaises(ValueError):
                run_eval_main(["--shards", str(shard_dir), "--mode", "checkpoint"])

    def test_barge_in_abort_detects_nonzero_mimi_silence_code(self) -> None:
        num_frames = 30
        silence_code = 777
        speech_code = 123
        agent_audio = np.full((8, num_frames), silence_code, dtype=np.int32)
        agent_audio[:, 5:14] = speech_code
        user_audio = np.full((8, num_frames), silence_code, dtype=np.int32)
        text = np.full(num_frames, DEFAULT_TOKENS.pad_id, dtype=np.int32)
        text[12] = DEFAULT_TOKENS.cancel_id
        mask = np.zeros(num_frames, dtype=np.bool_)

        meta = EpisodeMetadata(
            episode_id="mimi_abort",
            scenario=ScenarioKind.BARGE_IN_ABORT.value,
            num_frames=num_frames,
            barge_in_start_frames=[10],
            expected_cancel_frames=[12],
        )
        sample = TrackSample(
            user_audio_codes=user_audio,
            agent_audio_codes=agent_audio,
            agent_text_tokens=text,
            system_event_mask=mask,
            metadata=meta,
        )
        pred = EpisodePrediction(
            episode_id="mimi_abort",
            pred_text_tokens=text.copy(),
            pred_audio_codes=agent_audio.copy(),
        )
        report = evaluate_predictions([sample], [pred])
        # Agent audio returns to Mimi silence_code at frame 14 -> (14 - 10) * 80 ms = 320 ms.
        self.assertAlmostEqual(report.barge_in_abort_p50_ms, 320.0)



class TestTrimSilence(unittest.TestCase):
    def test_cuts_padding_to_a_short_margin_around_speech(self) -> None:
        sr = 24_000
        speech = np.sin(np.linspace(0, 2 * np.pi * 220, sr // 2)).astype(np.float32) * 0.5
        clip = np.concatenate(
            [np.zeros(sr // 4, np.float32), speech, np.zeros(sr, np.float32)]
        )
        trimmed = trim_silence(clip)
        margin = sr * 40 // 1000
        self.assertLessEqual(abs(trimmed.size - (speech.size + 2 * margin)), sr // 100)
        self.assertGreater(float(np.abs(trimmed).max()), 0.4)

    def test_keeps_all_silent_and_tiny_clips_unchanged(self) -> None:
        silent = np.zeros(4800, np.float32)
        self.assertEqual(trim_silence(silent).size, silent.size)
        tiny = np.ones(10, np.float32)
        self.assertEqual(trim_silence(tiny).size, tiny.size)


if __name__ == "__main__":
    unittest.main()
