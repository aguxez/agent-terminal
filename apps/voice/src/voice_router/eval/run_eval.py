"""Offline evaluation CLI supporting oracle smoke tests, streaming runtime, and checkpoints."""

from __future__ import annotations

import argparse
import json
from pathlib import Path

from voice_router.data.tokenizer import create_tokenizer
from voice_router.eval.metrics import (
    EpisodePrediction,
    evaluate_predictions,
    format_eval_summary,
)
from voice_router.eval.mock_orchestrator import MockAsyncOrchestrator
from voice_router.runtime.session import (
    MoshiCheckpointModel,
    OracleStepModel,
    VoiceRouterSession,
)
from voice_router.schema import DEFAULT_TOKENS, InjectionMode, TrackSample, list_shards, load_shard
from voice_router.train.dataset import ReplayMixingDataset
from voice_router.train.injection import create_injector


def build_oracle_predictions(samples: list[TrackSample]) -> list[EpisodePrediction]:
    """Use ground-truth tracks as predictions to verify the eval harness end-to-end."""
    preds: list[EpisodePrediction] = []
    for sample in samples:
        preds.append(
            EpisodePrediction(
                episode_id=sample.metadata.episode_id,
                pred_text_tokens=sample.agent_text_tokens.copy(),
                pred_audio_codes=sample.agent_audio_codes.copy(),
                narrated_results=[s.text for s in sample.metadata.result_spans],
            )
        )
    return preds


def run_mock_orchestrator_smoke() -> dict[str, int]:
    """Exercise <HANDOFF> -> delayed <RESULT> injection with mid-clause buffering."""
    injector = create_injector(InjectionMode.INLINE_FORCE_DECODE, DEFAULT_TOKENS)
    orch = MockAsyncOrchestrator(injector=injector, tokens=DEFAULT_TOKENS)

    orch.on_handoff(
        frame_idx=10,
        command="Run host tests",
        raw_result="cargo test /home/user/repo/crates/host passed 42 tests at commit 9f8a7b6c5d4e",
        delay_frames=5,
    )

    emitted: list[tuple[int, int]] = []
    for frame in range(10, 45):
        # Simulate agent finishing an active spoken clause at frame 18.
        in_clause = 12 <= frame <= 18
        tok = orch.step(frame_idx=frame, in_active_clause=in_clause)
        if tok is not None:
            emitted.append((frame, tok))

    first_injected_frame = emitted[0][0] if emitted else -1
    return {
        "injected_token_count": len(emitted),
        "first_injected_frame": first_injected_frame,
        "completed_summaries": len(orch.completed_summaries),
    }


def run_streaming_runtime_smoke(samples: list[TrackSample]) -> dict[str, int]:
    """Exercise VoiceRouterSession end-to-end across loaded shards using OracleStepModel."""
    total_handoffs = 0
    total_cancels = 0
    total_injected_tokens = 0
    for sample in samples:
        session = VoiceRouterSession(model=OracleStepModel(sample))
        trace = session.run_stream(
            sample.user_audio_codes,
            default_command=sample.metadata.user_transcript or "Run check",
            default_result=(
                sample.metadata.result_spans[0].text
                if sample.metadata.result_spans
                else "Checks passed cleanly."
            ),
            result_delay_frames=6,
        )
        total_handoffs += len(trace.handoff_frames)
        total_cancels += len(trace.cancel_frames)
        total_injected_tokens += len(trace.injected_frames)
    return {
        "episodes": len(samples),
        "handoffs": total_handoffs,
        "cancels": total_cancels,
        "injected_tokens": total_injected_tokens,
    }


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Run offline voice-router evaluation.")
    parser.add_argument("--shards", type=Path, required=True)
    parser.add_argument(
        "--mode",
        choices=("oracle", "checkpoint", "runtime-smoke"),
        default="oracle",
    )
    parser.add_argument("--checkpoint", type=Path, default=None)
    parser.add_argument(
        "--tokenizer",
        choices=("hash", "spm"),
        default="hash",
        help="Tokenizer used to decode narrated <RESULT> spans in checkpoint mode",
    )
    parser.add_argument("--spm-model", type=Path, default=None)
    parser.add_argument(
        "--split",
        choices=("all", "train", "val"),
        default="all",
        help="Dataset split to evaluate (use 'val' for held-out validation shards)",
    )
    parser.add_argument("--val-ratio", type=float, default=0.1)
    parser.add_argument(
        "--summary",
        action="store_true",
        help="Print human-readable per-scenario Markdown summary after JSON output",
    )
    parser.add_argument("--out", type=Path, default=None, help="Optional JSON report output path")
    args = parser.parse_args(argv)

    if args.split == "all":
        shard_paths = list_shards(args.shards)
    else:
        ds = ReplayMixingDataset(
            shard_dir=args.shards,
            split=args.split,
            val_ratio=args.val_ratio,
        )
        shard_paths = ds.all_paths
    if not shard_paths:
        print(f"No shards found in {args.shards} for split={args.split}")
        return 1
    samples = [load_shard(p) for p in shard_paths]

    report = None
    if args.mode == "checkpoint":
        if args.checkpoint is None:
            raise ValueError("--checkpoint <dir> is required when --mode checkpoint")
        tok = create_tokenizer(args.tokenizer, spm_model=args.spm_model)
        model = MoshiCheckpointModel(args.checkpoint)
        predictions = [model.predict_episode(s, tokenizer=tok) for s in samples]
        report = evaluate_predictions(samples, predictions)
        output: dict[str, object] = {
            "mode": "checkpoint",
            "split": args.split,
            "checkpoint": str(args.checkpoint),
            "eval_report": report.to_dict(),
        }
    elif args.mode == "runtime-smoke":
        output = {
            "mode": "runtime-smoke",
            "split": args.split,
            "runtime_smoke": run_streaming_runtime_smoke(samples),
            "mock_orchestrator_smoke": run_mock_orchestrator_smoke(),
        }
    else:
        predictions = build_oracle_predictions(samples)
        report = evaluate_predictions(samples, predictions)
        output = {
            "mode": "oracle",
            "split": args.split,
            "eval_report": report.to_dict(),
            "mock_orchestrator_smoke": run_mock_orchestrator_smoke(),
            "runtime_smoke": run_streaming_runtime_smoke(samples[: min(len(samples), 8)]),
        }

    rendered = json.dumps(output, indent=2)
    if args.out is not None:
        args.out.parent.mkdir(parents=True, exist_ok=True)
        args.out.write_text(rendered + "\n", encoding="utf-8")
    print(rendered)
    if args.summary and report is not None:
        print("\n" + format_eval_summary(report))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
