"""Frame-alignment validator and ASCII timeline visualizer for 4-track shards."""

from __future__ import annotations

import argparse
from pathlib import Path

import numpy as np

from voice_router.schema import (
    DEFAULT_TOKENS,
    ControlTokens,
    TrackSample,
    list_shards,
    load_shard,
)


def validate_sample(sample: TrackSample, tokens: ControlTokens = DEFAULT_TOKENS) -> list[str]:
    """Check shapes, <RESULT_START>/<RESULT_END> pairing, and event mask alignment."""
    errors = sample.validate_shapes()
    if errors:
        return errors

    text = sample.agent_text_tokens
    mask = sample.system_event_mask

    # Every True span in system_event_mask must start with <RESULT_START> and end with <RESULT_END>.
    in_span = False
    span_start = -1
    for i, flag in enumerate(mask.tolist()):
        if flag and not in_span:
            in_span = True
            span_start = i
            if int(text[i]) != tokens.result_start_id:
                errors.append(f"{sample.metadata.episode_id}: event span at frame {i} missing <RESULT_START>")
        elif not flag and in_span:
            if int(text[i - 1]) != tokens.result_end_id:
                errors.append(
                    f"{sample.metadata.episode_id}: event span [{span_start},{i}) missing <RESULT_END>"
                )
            in_span = False
    if in_span and int(text[-1]) != tokens.result_end_id:
        errors.append(f"{sample.metadata.episode_id}: unterminated event span starting at {span_start}")

    # Control tokens <HANDOFF> and <CANCEL> must never sit inside a masked system event span.
    handoff_masked = np.any((text == tokens.handoff_id) & mask)
    cancel_masked = np.any((text == tokens.cancel_id) & mask)
    if handoff_masked:
        errors.append(f"{sample.metadata.episode_id}: <HANDOFF> overlaps system_event_mask")
    if cancel_masked:
        errors.append(f"{sample.metadata.episode_id}: <CANCEL> overlaps system_event_mask")

    return errors


def render_timeline(sample: TrackSample, tokens: ControlTokens = DEFAULT_TOKENS, width: int = 120) -> str:
    """Render a compact 4-track ASCII timeline at 12.5 Hz (1 char = 1 frame, up to width)."""
    n = min(sample.num_frames, width)
    u_active = np.any(sample.user_audio_codes[:, :n] != 0, axis=0)
    a_active = np.any(sample.agent_audio_codes[:, :n] != 0, axis=0)
    mask = sample.system_event_mask[:n]
    text = sample.agent_text_tokens[:n]

    u_row = "".join("#" if x else "." for x in u_active)
    e_row = "".join("R" if x else "." for x in mask)
    a_row = "".join("=" if x else "." for x in a_active)

    t_chars: list[str] = []
    for i in range(n):
        tok = int(text[i])
        if tok == tokens.handoff_id:
            t_chars.append("H")
        elif tok == tokens.cancel_id:
            t_chars.append("X")
        elif tok == tokens.result_start_id:
            t_chars.append("[")
        elif tok == tokens.result_end_id:
            t_chars.append("]")
        elif tok == tokens.pad_id or tok == tokens.epad_id:
            t_chars.append(".")
        else:
            t_chars.append("w")
    t_row = "".join(t_chars)

    return "\n".join(
        [
            f"Episode: {sample.metadata.episode_id} ({sample.metadata.scenario}, {sample.num_frames} frames @ 12.5Hz)",
            f"  USER  : {u_row}",
            f"  EVENT : {e_row}",
            f"  TEXT  : {t_row}  (H=<HANDOFF>, X=<CANCEL>, [..]=<RESULT>, w=word)",
            f"  AGENT : {a_row}",
        ]
    )


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Validate and visualize 4-track shards.")
    parser.add_argument("--shards", type=Path, required=True)
    parser.add_argument("--visualize", type=int, default=2, help="Number of timelines to print")
    args = parser.parse_args(argv)

    shard_paths = list_shards(args.shards)
    if not shard_paths:
        print(f"No shards found in {args.shards}")
        return 1

    all_errors: list[str] = []
    for idx, path in enumerate(shard_paths):
        sample = load_shard(path)
        all_errors.extend(validate_sample(sample))
        if idx < args.visualize:
            print(render_timeline(sample))
            print()

    if all_errors:
        for err in all_errors:
            print(f"ERROR: {err}")
        return 1

    print(f"Validated {len(shard_paths)} shards: all aligned.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
