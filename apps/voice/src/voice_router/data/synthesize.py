"""Synthetic 4-track dev-routing episode generator (12.5 Hz frame-aligned)."""

from __future__ import annotations

import argparse
import hashlib
import json
import wave
from dataclasses import dataclass
from pathlib import Path

import numpy as np

from voice_router.data.augment import AugmentConfig, augment_user_audio
from voice_router.schema import (
    ACOUSTIC_DELAY_FRAMES,
    DEFAULT_TOKENS,
    SAMPLE_RATE_HZ,
    SAMPLES_PER_FRAME,
    ControlTokens,
    EpisodeMetadata,
    ScenarioKind,
    SpanAnnotation,
)

# Scenario distribution includes ~25% general conversational replay to prevent forgetting.
DEFAULT_SCENARIO_WEIGHTS: tuple[tuple[ScenarioKind, float], ...] = (
    (ScenarioKind.COMMAND, 0.22),
    (ScenarioKind.MID_CLAUSE_RESULT, 0.15),
    (ScenarioKind.BARGE_IN_ABORT, 0.14),
    (ScenarioKind.HARD_NEGATIVE, 0.12),
    (ScenarioKind.THINKING_OUT_LOUD, 0.08),
    (ScenarioKind.QUEUED_RESULTS, 0.04),
    (ScenarioKind.REPLAY_CHAT, 0.25),
)

COMMANDS: tuple[tuple[str, str, str], ...] = (
    (
        "Run the Rust unit tests for the host crate.",
        "On it, running host tests now.",
        "Host tests finished: forty two passed, zero failed.",
    ),
    (
        "Check git status and see if there are any uncommitted files.",
        "Checking the working tree now.",
        "The working tree is clean on branch main.",
    ),
    (
        "Kick off a release build for Android and tell me when it lands.",
        "Starting the Android build.",
        "The Android build succeeded in forty eight seconds.",
    ),
    (
        "Search the repo for where approval dialogs are handled.",
        "Searching for approval dialog handlers.",
        "Found three matches in the harness and host crates.",
    ),
)

THINKING_OUT_LOUD: tuple[tuple[str, str], ...] = (
    (
        "Hmm, maybe I should refactor the state reducer later, not sure yet.",
        "Take your time, let me know if you want me to look into it.",
    ),
    (
        "Wait, why did that test pass yesterday... oh right, the cache.",
        "Makes sense.",
    ),
)

HARD_NEGATIVES: tuple[tuple[str, str, str], ...] = (
    ("cough", "[cough]", ""),
    ("backchannel", "uh-huh, okay, keep going.", ""),
    ("side_talk", "Hey, can you grab coffee in ten?", ""),
    ("mic_bump", "[desk bump]", ""),
)

REPLAY_DIALOGUES: tuple[tuple[str, str], ...] = (
    (
        "What's the difference between a mutex and a rwlock again?",
        "A mutex allows one holder at a time, while a rwlock lets multiple readers share access.",
    ),
    (
        "Give me a quick reminder on how Moshi's frame rate works.",
        "Moshi runs at twelve point five hertz, which is eighty milliseconds per frame.",
    ),
)


def stable_word_token_id(word: str, vocab_size: int = 31_990, offset: int = 10) -> int:
    """Deterministic lightweight tokenizer for offline synthesis when SentencePiece is absent."""
    digest = hashlib.blake2b(word.lower().encode("utf-8"), digest_size=4).digest()
    return offset + (int.from_bytes(digest, "little") % vocab_size)


def tokenize_words(text: str, tokens: ControlTokens = DEFAULT_TOKENS) -> list[int]:
    special = tokens.special_str_to_id()
    out: list[int] = []
    for raw in text.split():
        if raw in special:
            out.append(special[raw])
        else:
            out.append(stable_word_token_id(raw))
    return out


def synthesize_placeholder_speech(
    num_frames: int,
    rng: np.random.Generator,
    base_hz: float,
    amplitude: float = 0.25,
) -> np.ndarray:
    """Generate speech-like modulated formant waveform for zero-dependency CPU testing."""
    n = num_frames * SAMPLES_PER_FRAME
    if n <= 0:
        return np.zeros(0, dtype=np.float32)
    t = np.arange(n, dtype=np.float32) / float(SAMPLE_RATE_HZ)
    syllable_env = 0.5 + 0.5 * np.sin(2.0 * np.pi * rng.uniform(3.2, 5.5) * t)
    carrier = (
        0.6 * np.sin(2.0 * np.pi * base_hz * t)
        + 0.3 * np.sin(2.0 * np.pi * (base_hz * 2.02) * t)
        + 0.1 * np.sin(2.0 * np.pi * (base_hz * 3.01) * t)
    )
    return (carrier * syllable_env * amplitude).astype(np.float32)


def synthesize_noise_burst(num_frames: int, rng: np.random.Generator, amplitude: float = 0.2) -> np.ndarray:
    n = num_frames * SAMPLES_PER_FRAME
    if n <= 0:
        return np.zeros(0, dtype=np.float32)
    env = np.hanning(n).astype(np.float32)
    return (rng.standard_normal(n).astype(np.float32) * env * amplitude).astype(np.float32)


def write_wav_mono_24k(path: Path, samples: np.ndarray) -> None:
    clipped = np.clip(samples, -1.0, 1.0)
    pcm16 = (clipped * 32767.0).astype(np.int16)
    with wave.open(str(path), "wb") as wf:
        wf.setnchannels(1)
        wf.setsampwidth(2)
        wf.setframerate(SAMPLE_RATE_HZ)
        wf.writeframes(pcm16.tobytes())


def read_wav_mono_24k(path: Path) -> np.ndarray:
    with wave.open(str(path), "rb") as wf:
        if wf.getframerate() != SAMPLE_RATE_HZ or wf.getnchannels() != 1:
            raise ValueError(f"Expected 24 kHz mono WAV at {path}")
        raw = wf.readframes(wf.getnframes())
    return np.frombuffer(raw, dtype=np.int16).astype(np.float32) / 32767.0


@dataclass
class RawEpisode:
    user_audio: np.ndarray
    agent_audio: np.ndarray
    agent_text_tokens: np.ndarray
    system_event_mask: np.ndarray
    metadata: EpisodeMetadata


def _place_words(
    text_track: np.ndarray,
    start_frame: int,
    words: list[int],
    stride: int = 2,
) -> int:
    """Place spoken text tokens on the 12.5 Hz grid and return the frame after the last token."""
    cursor = start_frame
    for tok in words:
        if cursor >= text_track.shape[0]:
            break
        text_track[cursor] = tok
        cursor += stride
    return min(cursor, text_track.shape[0])


def _place_injected_result(
    text_track: np.ndarray,
    event_mask: np.ndarray,
    start_frame: int,
    result_text: str,
    tokens: ControlTokens,
) -> tuple[int, int]:
    """Inject <RESULT_START> ... <RESULT_END> inline into the text track at 1 token/frame."""
    payload = [tokens.result_start_id, *tokenize_words(result_text, tokens), tokens.result_end_id]
    end_frame = min(start_frame + len(payload), text_track.shape[0])
    actual = end_frame - start_frame
    text_track[start_frame:end_frame] = payload[:actual]
    event_mask[start_frame:end_frame] = True
    return start_frame, end_frame


def _overlay_audio(dst: np.ndarray, start_frame: int, clip: np.ndarray) -> None:
    s0 = start_frame * SAMPLES_PER_FRAME
    if s0 >= dst.size or clip.size == 0:
        return
    copy_len = min(clip.size, dst.size - s0)
    dst[s0 : s0 + copy_len] += clip[:copy_len]


def build_episode(
    episode_id: str,
    scenario: ScenarioKind,
    rng: np.random.Generator,
    tokens: ControlTokens = DEFAULT_TOKENS,
    augment_cfg: AugmentConfig | None = None,
) -> RawEpisode:
    """Generate one frame-aligned 4-track episode for the given scenario."""
    num_frames = 180 if scenario in (ScenarioKind.QUEUED_RESULTS, ScenarioKind.MID_CLAUSE_RESULT) else 140
    total_samples = num_frames * SAMPLES_PER_FRAME
    user_audio = np.zeros(total_samples, dtype=np.float32)
    agent_audio = np.zeros(total_samples, dtype=np.float32)
    text_track = np.full(num_frames, tokens.pad_id, dtype=np.int32)
    event_mask = np.zeros(num_frames, dtype=np.bool_)

    user_hz = float(rng.uniform(115.0, 175.0))
    agent_hz = float(rng.uniform(185.0, 240.0))

    meta = EpisodeMetadata(
        episode_id=episode_id,
        scenario=scenario.value,
        num_frames=num_frames,
        is_replay=(scenario == ScenarioKind.REPLAY_CHAT),
    )

    if scenario == ScenarioKind.COMMAND:
        cmd, filler, result = COMMANDS[int(rng.integers(0, len(COMMANDS)))]
        user_start, user_len = 6, 26
        user_end = user_start + user_len
        _overlay_audio(user_audio, user_start, synthesize_placeholder_speech(user_len, rng, user_hz))

        handoff_frame = user_end + 1
        text_track[handoff_frame] = tokens.handoff_id
        filler_start = handoff_frame + 1
        filler_end = _place_words(text_track, filler_start, tokenize_words(filler, tokens), stride=2)
        _overlay_audio(
            agent_audio,
            filler_start + ACOUSTIC_DELAY_FRAMES,
            synthesize_placeholder_speech(max(4, filler_end - filler_start), rng, agent_hz),
        )

        res_start = filler_end + 10
        r0, r1 = _place_injected_result(text_track, event_mask, res_start, result, tokens)
        narr_start = r1 + 1
        narr_end = _place_words(text_track, narr_start, tokenize_words(result, tokens), stride=2)
        _overlay_audio(
            agent_audio,
            narr_start + ACOUSTIC_DELAY_FRAMES,
            synthesize_placeholder_speech(max(4, narr_end - narr_start), rng, agent_hz),
        )

        meta.user_transcript = cmd
        meta.agent_transcript = f"{filler} {result}"
        meta.user_intent_end_frames.append(user_end)
        meta.expected_handoff_frames.append(handoff_frame)
        meta.result_spans.append(SpanAnnotation("result", r0, r1, result))
        meta.active_clause_end_frames.append(filler_end)
        meta.narration_start_frames.append(narr_start)

    elif scenario == ScenarioKind.MID_CLAUSE_RESULT:
        cmd, filler, result = COMMANDS[int(rng.integers(0, len(COMMANDS)))]
        user_start, user_len = 5, 24
        user_end = user_start + user_len
        _overlay_audio(user_audio, user_start, synthesize_placeholder_speech(user_len, rng, user_hz))

        handoff_frame = user_end + 1
        text_track[handoff_frame] = tokens.handoff_id
        clause_text = f"{filler} Still waiting for the worker to wrap up."
        clause_start = handoff_frame + 1
        clause_words = tokenize_words(clause_text, tokens)
        clause_end = _place_words(text_track, clause_start, clause_words, stride=2)
        _overlay_audio(
            agent_audio,
            clause_start + ACOUSTIC_DELAY_FRAMES,
            synthesize_placeholder_speech(max(6, clause_end - clause_start), rng, agent_hz),
        )

        # Result arrives while the agent's spoken audio clause is still finishing,
        # and inline tokens are injected right after the active text clause completes.
        res_start = clause_end + 1
        r0, r1 = _place_injected_result(text_track, event_mask, res_start, result, tokens)
        narr_start = r1 + 1
        narr_end = _place_words(text_track, narr_start, tokenize_words(result, tokens), stride=2)
        _overlay_audio(
            agent_audio,
            narr_start + ACOUSTIC_DELAY_FRAMES,
            synthesize_placeholder_speech(max(4, narr_end - narr_start), rng, agent_hz),
        )

        meta.user_transcript = cmd
        meta.agent_transcript = f"{clause_text} {result}"
        meta.user_intent_end_frames.append(user_end)
        meta.expected_handoff_frames.append(handoff_frame)
        meta.result_spans.append(SpanAnnotation("result", r0, r1, result))
        meta.active_clause_end_frames.append(clause_end)
        meta.narration_start_frames.append(narr_start)

    elif scenario == ScenarioKind.BARGE_IN_ABORT:
        cmd, filler, _ = COMMANDS[int(rng.integers(0, len(COMMANDS)))]
        user_start, user_len = 6, 22
        user_end = user_start + user_len
        _overlay_audio(user_audio, user_start, synthesize_placeholder_speech(user_len, rng, user_hz))

        handoff_frame = user_end + 1
        text_track[handoff_frame] = tokens.handoff_id
        filler_start = handoff_frame + 1
        barge_in_frame = filler_start + 5
        # Agent only speaks up to the barge-in cancel frame, then halts cleanly.
        partial_words = tokenize_words(filler, tokens)[:3]
        _place_words(text_track, filler_start, partial_words, stride=2)
        _overlay_audio(
            user_audio,
            barge_in_frame,
            synthesize_placeholder_speech(14, rng, user_hz, amplitude=0.32),
        )
        cancel_frame = barge_in_frame + 2
        text_track[cancel_frame] = tokens.cancel_id
        agent_active_frames = max(2, cancel_frame - (filler_start + ACOUSTIC_DELAY_FRAMES))
        _overlay_audio(
            agent_audio,
            filler_start + ACOUSTIC_DELAY_FRAMES,
            synthesize_placeholder_speech(agent_active_frames, rng, agent_hz),
        )

        meta.user_transcript = f"{cmd} -- wait, cancel that."
        meta.agent_transcript = filler
        meta.user_intent_end_frames.append(user_end)
        meta.expected_handoff_frames.append(handoff_frame)
        meta.barge_in_start_frames.append(barge_in_frame)
        meta.expected_cancel_frames.append(cancel_frame)

    elif scenario == ScenarioKind.HARD_NEGATIVE:
        neg_kind, neg_text, _ = HARD_NEGATIVES[int(rng.integers(0, len(HARD_NEGATIVES)))]
        # Agent is speaking normally; a cough, desk bump, or passive backchannel occurs.
        agent_line = "The deployment finished cleanly and all health checks are green."
        agent_start = 8
        agent_end = _place_words(text_track, agent_start, tokenize_words(agent_line, tokens), stride=2)
        _overlay_audio(
            agent_audio,
            agent_start + ACOUSTIC_DELAY_FRAMES,
            synthesize_placeholder_speech(max(8, agent_end - agent_start), rng, agent_hz),
        )
        neg_start, neg_len = 16, 10
        if neg_kind in ("cough", "mic_bump"):
            clip = synthesize_noise_burst(neg_len, rng)
        else:
            clip = synthesize_placeholder_speech(neg_len, rng, user_hz, amplitude=0.18)
        _overlay_audio(user_audio, neg_start, clip)

        meta.user_transcript = neg_text
        meta.agent_transcript = agent_line
        meta.hard_negative_spans.append(SpanAnnotation(neg_kind, neg_start, neg_start + neg_len, neg_text))

    elif scenario == ScenarioKind.THINKING_OUT_LOUD:
        thought, reply = THINKING_OUT_LOUD[int(rng.integers(0, len(THINKING_OUT_LOUD)))]
        user_start, user_len = 8, 30
        _overlay_audio(user_audio, user_start, synthesize_placeholder_speech(user_len, rng, user_hz))
        reply_start = user_start + user_len + 2
        reply_end = _place_words(text_track, reply_start, tokenize_words(reply, tokens), stride=2)
        _overlay_audio(
            agent_audio,
            reply_start + ACOUSTIC_DELAY_FRAMES,
            synthesize_placeholder_speech(max(4, reply_end - reply_start), rng, agent_hz),
        )
        meta.user_transcript = thought
        meta.agent_transcript = reply
        meta.hard_negative_spans.append(
            SpanAnnotation("thinking_out_loud", user_start, user_start + user_len, thought)
        )

    elif scenario == ScenarioKind.QUEUED_RESULTS:
        cmd, filler, res1 = COMMANDS[0]
        _, _, res2 = COMMANDS[2]
        user_start, user_len = 4, 20
        user_end = user_start + user_len
        _overlay_audio(user_audio, user_start, synthesize_placeholder_speech(user_len, rng, user_hz))

        handoff_frame = user_end + 1
        text_track[handoff_frame] = tokens.handoff_id
        f_start = handoff_frame + 1
        f_end = _place_words(text_track, f_start, tokenize_words(filler, tokens), stride=2)
        _overlay_audio(
            agent_audio,
            f_start + ACOUSTIC_DELAY_FRAMES,
            synthesize_placeholder_speech(max(4, f_end - f_start), rng, agent_hz),
        )

        r1_start, r1_end = _place_injected_result(text_track, event_mask, f_end + 4, res1, tokens)
        n1_start = r1_end + 1
        n1_end = _place_words(text_track, n1_start, tokenize_words(res1, tokens), stride=2)
        _overlay_audio(
            agent_audio,
            n1_start + ACOUSTIC_DELAY_FRAMES,
            synthesize_placeholder_speech(max(4, n1_end - n1_start), rng, agent_hz),
        )

        r2_start, r2_end = _place_injected_result(text_track, event_mask, n1_end + 2, res2, tokens)
        n2_start = r2_end + 1
        n2_end = _place_words(text_track, n2_start, tokenize_words(res2, tokens), stride=2)
        _overlay_audio(
            agent_audio,
            n2_start + ACOUSTIC_DELAY_FRAMES,
            synthesize_placeholder_speech(max(4, n2_end - n2_start), rng, agent_hz),
        )

        meta.user_transcript = cmd
        meta.agent_transcript = f"{filler} {res1} {res2}"
        meta.user_intent_end_frames.append(user_end)
        meta.expected_handoff_frames.append(handoff_frame)
        meta.result_spans.append(SpanAnnotation("result", r1_start, r1_end, res1))
        meta.result_spans.append(SpanAnnotation("result", r2_start, r2_end, res2))
        meta.active_clause_end_frames.extend([f_end, n1_end])
        meta.narration_start_frames.extend([n1_start, n2_start])

    else:  # REPLAY_CHAT
        prompt, reply = REPLAY_DIALOGUES[int(rng.integers(0, len(REPLAY_DIALOGUES)))]
        u_start, u_len = 6, 28
        _overlay_audio(user_audio, u_start, synthesize_placeholder_speech(u_len, rng, user_hz))
        a_start = u_start + u_len + 2
        a_end = _place_words(text_track, a_start, tokenize_words(reply, tokens), stride=2)
        _overlay_audio(
            agent_audio,
            a_start + ACOUSTIC_DELAY_FRAMES,
            synthesize_placeholder_speech(max(6, a_end - a_start), rng, agent_hz),
        )
        meta.user_transcript = prompt
        meta.agent_transcript = reply

    user_audio = augment_user_audio(user_audio, agent_audio, rng, cfg=augment_cfg)
    agent_audio = np.clip(agent_audio, -1.0, 1.0).astype(np.float32)

    return RawEpisode(
        user_audio=user_audio,
        agent_audio=agent_audio,
        agent_text_tokens=text_track,
        system_event_mask=event_mask,
        metadata=meta,
    )


def generate_dataset(
    out_dir: Path,
    num_episodes: int,
    seed: int = 42,
) -> list[Path]:
    """Generate a stratified raw dataset (WAVs + frame plan JSONs) ready for Mimi encoding."""
    out_dir.mkdir(parents=True, exist_ok=True)
    rng = np.random.default_rng(seed)
    scenarios = [s for s, _ in DEFAULT_SCENARIO_WEIGHTS]
    probs = np.array([w for _, w in DEFAULT_SCENARIO_WEIGHTS], dtype=np.float64)
    probs /= probs.sum()

    manifest_paths: list[Path] = []
    for idx in range(num_episodes):
        # Guarantee every scenario appears in small smoke datasets before sampling randomly.
        if idx < len(scenarios):
            scenario = scenarios[idx]
        else:
            scenario = scenarios[int(rng.choice(len(scenarios), p=probs))]

        ep_id = f"ep_{idx:05d}_{scenario.value}"
        ep = build_episode(ep_id, scenario, rng)
        user_wav = out_dir / f"{ep_id}.user.wav"
        agent_wav = out_dir / f"{ep_id}.agent.wav"
        write_wav_mono_24k(user_wav, ep.user_audio)
        write_wav_mono_24k(agent_wav, ep.agent_audio)

        plan_path = out_dir / f"{ep_id}.plan.json"
        plan = {
            "episode_id": ep_id,
            "user_wav": user_wav.name,
            "agent_wav": agent_wav.name,
            "agent_text_tokens": ep.agent_text_tokens.tolist(),
            "system_event_mask": [bool(x) for x in ep.system_event_mask.tolist()],
            "metadata": ep.metadata.to_dict(),
        }
        plan_path.write_text(json.dumps(plan, indent=2), encoding="utf-8")
        manifest_paths.append(plan_path)
    return manifest_paths


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Synthesize 4-track dev-routing episodes.")
    parser.add_argument("--out", type=Path, required=True, help="Output directory for raw episodes")
    parser.add_argument("--episodes", type=int, default=24, help="Number of episodes to synthesize")
    parser.add_argument("--seed", type=int, default=42, help="RNG seed")
    args = parser.parse_args(argv)

    plans = generate_dataset(args.out, args.episodes, seed=args.seed)
    print(f"Synthesized {len(plans)} raw 4-track episodes into {args.out}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
