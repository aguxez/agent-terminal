"""Offline evaluation CLI supporting oracle smoke tests and checkpoint runs."""

from __future__ import annotations

import argparse
import json
from pathlib import Path

from voice_router.eval.metrics import EpisodePrediction, evaluate_predictions
from voice_router.eval.mock_orchestrator import MockAsyncOrchestrator
from voice_router.schema import DEFAULT_TOKENS, InjectionMode, TrackSample, list_shards, load_shard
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


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Run offline voice-router evaluation.")
    parser.add_argument("--shards", type=Path, required=True)
    parser.add_argument("--mode", choices=("oracle", "checkpoint"), default="oracle")
    parser.add_argument("--checkpoint", type=Path, default=None)
    args = parser.parse_args(argv)

    shard_paths = list_shards(args.shards)
    if not shard_paths:
        print(f"No shards found in {args.shards}")
        return 1
    samples = [load_shard(p) for p in shard_paths]

    if args.mode == "checkpoint":
        raise RuntimeError(
            "Checkpoint inference requires a GPU environment with `pip install -e '.[train]'` "
            "and a saved LoRA adapter directory."
        )

    predictions = build_oracle_predictions(samples)
    report = evaluate_predictions(samples, predictions)
    orch_smoke = run_mock_orchestrator_smoke()

    output = {
        "eval_report": report.to_dict(),
        "mock_orchestrator_smoke": orch_smoke,
    }
    print(json.dumps(output, indent=2))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
