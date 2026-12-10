"""Synthetic 4-track dev-routing episode generator (12.5 Hz frame-aligned)."""

from __future__ import annotations

import argparse
import json
import math
import wave
from dataclasses import dataclass
from pathlib import Path

import numpy as np

from voice_router.data.augment import AugmentConfig, augment_user_audio
from voice_router.data.tokenizer import (
    HashWordTokenizer,
    TextTokenizer,
    create_tokenizer,
    stable_word_token_id,
)
from voice_router.data.tts import (
    PlaceholderSynthesizer,
    SpeechSynthesizer,
    create_synthesizer,
    synthesize_noise_burst,
    synthesize_placeholder_speech,
)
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

__all__ = [
    "COMMANDS",
    "DEFAULT_SCENARIO_WEIGHTS",
    "HARD_NEGATIVES",
    "REPLAY_DIALOGUES",
    "THINKING_OUT_LOUD",
    "RawEpisode",
    "build_episode",
    "generate_dataset",
    "read_wav_mono_24k",
    "stable_word_token_id",
    "synthesize_noise_burst",
    "synthesize_placeholder_speech",
    "tokenize_words",
    "write_wav_mono_24k",
]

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
    (
        "Run clippy across the whole workspace with warnings denied.",
        "Running clippy now.",
        "Clippy passed with zero warnings across all crates.",
    ),
    (
        "Run flutter test on the mobile app.",
        "Starting the Flutter test suite.",
        "All ninety four Flutter tests passed.",
    ),
    (
        "Check the latest commits on main and summarize what changed.",
        "Pulling the recent git log.",
        "Three commits landed today covering SSH reconnects and voice routing.",
    ),
    (
        "Open a draft pull request for this branch.",
        "Creating the draft pull request now.",
        "Draft pull request two eighty one is open and checks are running.",
    ),
    (
        "Check if any background workers are blocked waiting for input.",
        "Checking worker status on the board.",
        "Two workers are running and one is waiting on your approval.",
    ),
    (
        "Tail the host service logs for any reconnect errors.",
        "Checking the host logs.",
        "No reconnect errors in the last twenty minutes.",
    ),
    (
        "Rebase my current worktree onto origin main.",
        "Rebasing your branch onto origin main.",
        "Rebase finished cleanly with no merge conflicts.",
    ),
    (
        "Run the source and documentation check scripts.",
        "Running the lint and doc checks.",
        "Both source and documentation checks passed.",
    ),
)

CANCEL_UTTERANCES: tuple[str, ...] = (
    "Wait, stop, cancel that.",
    "Hold on, scratch that.",
    "Actually never mind, abort it.",
    "Stop, don't run that yet.",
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
    (
        "I wonder if we should keep the timeout at five seconds or bump it to ten.",
        "We can compare both whenever you want to test it.",
    ),
    (
        "Let me think for a second before touching the database schema.",
        "Sure, no rush.",
    ),
    (
        "Not sure whether this belongs in the host crate or the adapter.",
        "Happy to check both when you decide.",
    ),
)

HARD_NEGATIVES: tuple[tuple[str, str, str], ...] = (
    ("cough", "[cough]", ""),
    ("backchannel", "uh-huh, okay, keep going.", ""),
    ("side_talk", "Hey, can you grab coffee in ten?", ""),
    ("mic_bump", "[desk bump]", ""),
    ("backchannel", "yeah, got it, continue.", ""),
    ("side_talk", "One sec, someone is at the door.", ""),
)

AGENT_LONG_LINES: tuple[str, ...] = (
    "The deployment finished cleanly and all health checks are green.",
    "The host binary compiled in twelve seconds and all integration tests passed.",
    "The reconnect loop retried three times and restored the tunnel cleanly.",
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
    (
        "Why do we freeze Mimi during LoRA fine tuning?",
        "Freezing Mimi keeps the audio codec space stable so the voice quality does not drift.",
    ),
    (
        "How does gradient checkpointing save GPU memory?",
        "It trades a bit of extra compute to recompute activations during the backward pass instead of storing them all.",
    ),
    (
        "What is the point of mixing conversational replay into training?",
        "Replay keeps the model's natural full-duplex timing intact while it learns the new routing tokens.",
    ),
)


def tokenize_words(
    text: str,
    tokens: ControlTokens = DEFAULT_TOKENS,
    tokenizer: TextTokenizer | None = None,
) -> list[int]:
    if tokenizer is not None:
        return tokenizer.encode(text)
    return HashWordTokenizer(tokens=tokens).encode(text)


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


def _clip_frames(clip: np.ndarray) -> int:
    return max(1, int(math.ceil(clip.size / float(SAMPLES_PER_FRAME))))


def _place_words_in_span(
    text_track: np.ndarray,
    start_frame: int,
    words: list[int],
    span_frames: int,
) -> int:
    """Distribute spoken tokens evenly across [start_frame, start_frame + span_frames)."""
    if not words:
        return start_frame
    effective_span = max(span_frames, len(words))
    end_frame = min(start_frame + effective_span, text_track.shape[0])
    if len(words) == 1:
        if start_frame < text_track.shape[0]:
            text_track[start_frame] = words[0]
        return min(start_frame + max(1, effective_span), text_track.shape[0])

    # Spread tokens monotonically across the utterance span so inner monologue aligns with audio.
    positions = np.linspace(
        start_frame,
        max(start_frame, end_frame - 1),
        num=len(words),
        endpoint=False,
    ).astype(int)
    last_pos = start_frame - 1
    for tok, pos in zip(words, positions):
        p = max(int(pos), last_pos + 1)
        if p >= text_track.shape[0]:
            break
        text_track[p] = tok
        last_pos = p
    return min(max(end_frame, last_pos + 1), text_track.shape[0])


def _place_injected_result(
    text_track: np.ndarray,
    event_mask: np.ndarray,
    start_frame: int,
    result_text: str,
    tokens: ControlTokens,
    tokenizer: TextTokenizer,
) -> tuple[int, int]:
    """Inject <RESULT_START> ... <RESULT_END> inline into the text track at 1 token/frame."""
    payload = [tokens.result_start_id, *tokenizer.encode(result_text), tokens.result_end_id]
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


def _alloc_tracks(
    num_frames: int, tokens: ControlTokens
) -> tuple[np.ndarray, np.ndarray, np.ndarray, np.ndarray]:
    total_samples = num_frames * SAMPLES_PER_FRAME
    user_audio = np.zeros(total_samples, dtype=np.float32)
    agent_audio = np.zeros(total_samples, dtype=np.float32)
    text_track = np.full(num_frames, tokens.pad_id, dtype=np.int32)
    event_mask = np.zeros(num_frames, dtype=np.bool_)
    return user_audio, agent_audio, text_track, event_mask


def build_episode(
    episode_id: str,
    scenario: ScenarioKind,
    rng: np.random.Generator,
    tokens: ControlTokens = DEFAULT_TOKENS,
    augment_cfg: AugmentConfig | None = None,
    synthesizer: SpeechSynthesizer | None = None,
    tokenizer: TextTokenizer | None = None,
) -> RawEpisode:
    """Generate one frame-aligned 4-track episode for the given scenario."""
    synth = synthesizer or PlaceholderSynthesizer()
    tok = tokenizer or HashWordTokenizer(tokens=tokens)

    meta = EpisodeMetadata(
        episode_id=episode_id,
        scenario=scenario.value,
        num_frames=0,
        is_replay=(scenario == ScenarioKind.REPLAY_CHAT),
    )

    if scenario == ScenarioKind.COMMAND:
        cmd, filler, result = COMMANDS[int(rng.integers(0, len(COMMANDS)))]
        u_clip = synth.synthesize(cmd, "user", rng, min_frames=12)
        f_clip = synth.synthesize(filler, "agent", rng, min_frames=6)
        n_clip = synth.synthesize(result, "agent", rng, min_frames=8)

        u_start = 6
        u_end = u_start + _clip_frames(u_clip)
        handoff_frame = u_end + 1
        f_start = handoff_frame + 1
        f_words = tok.encode(filler)
        f_span = max(_clip_frames(f_clip), len(f_words) * 2)
        f_end = f_start + f_span

        res_tokens_len = len(tok.encode(result)) + 2
        res_start = f_end + 10
        r1 = res_start + res_tokens_len
        n_start = r1 + 1
        n_words = tok.encode(result)
        n_span = max(_clip_frames(n_clip), len(n_words) * 2)
        num_frames = max(140, n_start + n_span + ACOUSTIC_DELAY_FRAMES + 10)

        user_audio, agent_audio, text_track, event_mask = _alloc_tracks(num_frames, tokens)
        _overlay_audio(user_audio, u_start, u_clip)
        text_track[handoff_frame] = tokens.handoff_id
        f_end = _place_words_in_span(text_track, f_start, f_words, f_span)
        _overlay_audio(agent_audio, f_start + ACOUSTIC_DELAY_FRAMES, f_clip)

        r0, r1 = _place_injected_result(text_track, event_mask, res_start, result, tokens, tok)
        n_start = r1 + 1
        _place_words_in_span(text_track, n_start, n_words, n_span)
        _overlay_audio(agent_audio, n_start + ACOUSTIC_DELAY_FRAMES, n_clip)

        meta.user_transcript = cmd
        meta.agent_transcript = f"{filler} {result}"
        meta.user_intent_end_frames.append(u_end)
        meta.expected_handoff_frames.append(handoff_frame)
        meta.result_spans.append(SpanAnnotation("result", r0, r1, result))
        meta.active_clause_end_frames.append(f_end)
        meta.narration_start_frames.append(n_start)

    elif scenario == ScenarioKind.MID_CLAUSE_RESULT:
        cmd, filler, result = COMMANDS[int(rng.integers(0, len(COMMANDS)))]
        clause_text = f"{filler} Still waiting for the worker to wrap up."
        u_clip = synth.synthesize(cmd, "user", rng, min_frames=12)
        c_clip = synth.synthesize(clause_text, "agent", rng, min_frames=10)
        n_clip = synth.synthesize(result, "agent", rng, min_frames=8)

        u_start = 5
        u_end = u_start + _clip_frames(u_clip)
        handoff_frame = u_end + 1
        c_start = handoff_frame + 1
        c_words = tok.encode(clause_text)
        c_span = max(_clip_frames(c_clip), len(c_words) * 2)
        c_end = c_start + c_span

        # Result arrives while the agent's spoken audio clause is still finishing,
        # and inline tokens are injected right after the active text clause completes.
        res_start = c_end + 1
        res_tokens_len = len(tok.encode(result)) + 2
        n_start = res_start + res_tokens_len + 1
        n_words = tok.encode(result)
        n_span = max(_clip_frames(n_clip), len(n_words) * 2)
        num_frames = max(180, n_start + n_span + ACOUSTIC_DELAY_FRAMES + 10)

        user_audio, agent_audio, text_track, event_mask = _alloc_tracks(num_frames, tokens)
        _overlay_audio(user_audio, u_start, u_clip)
        text_track[handoff_frame] = tokens.handoff_id
        c_end = _place_words_in_span(text_track, c_start, c_words, c_span)
        _overlay_audio(agent_audio, c_start + ACOUSTIC_DELAY_FRAMES, c_clip)

        r0, r1 = _place_injected_result(text_track, event_mask, c_end + 1, result, tokens, tok)
        n_start = r1 + 1
        _place_words_in_span(text_track, n_start, n_words, n_span)
        _overlay_audio(agent_audio, n_start + ACOUSTIC_DELAY_FRAMES, n_clip)

        meta.user_transcript = cmd
        meta.agent_transcript = f"{clause_text} {result}"
        meta.user_intent_end_frames.append(u_end)
        meta.expected_handoff_frames.append(handoff_frame)
        meta.result_spans.append(SpanAnnotation("result", r0, r1, result))
        meta.active_clause_end_frames.append(c_end)
        meta.narration_start_frames.append(n_start)

    elif scenario == ScenarioKind.BARGE_IN_ABORT:
        cmd, filler, _ = COMMANDS[int(rng.integers(0, len(COMMANDS)))]
        cancel_text = CANCEL_UTTERANCES[int(rng.integers(0, len(CANCEL_UTTERANCES)))]
        u_clip = synth.synthesize(cmd, "user", rng, min_frames=12)
        f_clip = synth.synthesize(filler, "agent", rng, min_frames=8)
        b_clip = synth.synthesize(cancel_text, "user", rng, min_frames=10)

        u_start = 6
        u_end = u_start + _clip_frames(u_clip)
        handoff_frame = u_end + 1
        f_start = handoff_frame + 1
        barge_in_frame = f_start + 5
        cancel_frame = barge_in_frame + 2
        num_frames = max(140, barge_in_frame + _clip_frames(b_clip) + 16)

        user_audio, agent_audio, text_track, event_mask = _alloc_tracks(num_frames, tokens)
        _overlay_audio(user_audio, u_start, u_clip)
        text_track[handoff_frame] = tokens.handoff_id

        # Agent only speaks up to the barge-in cancel frame, then halts cleanly.
        partial_words = tok.encode(filler)[:3]
        _place_words_in_span(text_track, f_start, partial_words, max(4, cancel_frame - f_start))
        _overlay_audio(user_audio, barge_in_frame, b_clip)
        text_track[cancel_frame] = tokens.cancel_id

        agent_active_frames = max(2, cancel_frame - (f_start + ACOUSTIC_DELAY_FRAMES))
        truncated_agent = f_clip[: agent_active_frames * SAMPLES_PER_FRAME]
        _overlay_audio(agent_audio, f_start + ACOUSTIC_DELAY_FRAMES, truncated_agent)

        meta.user_transcript = f"{cmd} -- {cancel_text}"
        meta.agent_transcript = filler
        meta.user_intent_end_frames.append(u_end)
        meta.expected_handoff_frames.append(handoff_frame)
        meta.barge_in_start_frames.append(barge_in_frame)
        meta.expected_cancel_frames.append(cancel_frame)

    elif scenario == ScenarioKind.HARD_NEGATIVE:
        neg_kind, neg_text, _ = HARD_NEGATIVES[int(rng.integers(0, len(HARD_NEGATIVES)))]
        agent_line = AGENT_LONG_LINES[int(rng.integers(0, len(AGENT_LONG_LINES)))]
        a_clip = synth.synthesize(agent_line, "agent", rng, min_frames=16)
        neg_clip = synth.synthesize(neg_text, "user", rng, min_frames=6)

        a_start = 8
        a_words = tok.encode(agent_line)
        a_span = max(_clip_frames(a_clip), len(a_words) * 2)
        neg_start = 16
        neg_len = _clip_frames(neg_clip)
        num_frames = max(140, max(a_start + a_span, neg_start + neg_len) + ACOUSTIC_DELAY_FRAMES + 10)

        user_audio, agent_audio, text_track, event_mask = _alloc_tracks(num_frames, tokens)
        _place_words_in_span(text_track, a_start, a_words, a_span)
        _overlay_audio(agent_audio, a_start + ACOUSTIC_DELAY_FRAMES, a_clip)
        _overlay_audio(user_audio, neg_start, neg_clip * 0.75)

        meta.user_transcript = neg_text
        meta.agent_transcript = agent_line
        meta.hard_negative_spans.append(
            SpanAnnotation(neg_kind, neg_start, neg_start + neg_len, neg_text)
        )

    elif scenario == ScenarioKind.THINKING_OUT_LOUD:
        thought, reply = THINKING_OUT_LOUD[int(rng.integers(0, len(THINKING_OUT_LOUD)))]
        u_clip = synth.synthesize(thought, "user", rng, min_frames=14)
        a_clip = synth.synthesize(reply, "agent", rng, min_frames=6)

        u_start = 8
        u_len = _clip_frames(u_clip)
        r_start = u_start + u_len + 2
        r_words = tok.encode(reply)
        r_span = max(_clip_frames(a_clip), len(r_words) * 2)
        num_frames = max(140, r_start + r_span + ACOUSTIC_DELAY_FRAMES + 10)

        user_audio, agent_audio, text_track, event_mask = _alloc_tracks(num_frames, tokens)
        _overlay_audio(user_audio, u_start, u_clip)
        _place_words_in_span(text_track, r_start, r_words, r_span)
        _overlay_audio(agent_audio, r_start + ACOUSTIC_DELAY_FRAMES, a_clip)

        meta.user_transcript = thought
        meta.agent_transcript = reply
        meta.hard_negative_spans.append(
            SpanAnnotation("thinking_out_loud", u_start, u_start + u_len, thought)
        )

    elif scenario == ScenarioKind.QUEUED_RESULTS:
        i1 = int(rng.integers(0, len(COMMANDS)))
        i2 = (i1 + 2) % len(COMMANDS)
        cmd, filler, res1 = COMMANDS[i1]
        _, _, res2 = COMMANDS[i2]

        u_clip = synth.synthesize(cmd, "user", rng, min_frames=12)
        f_clip = synth.synthesize(filler, "agent", rng, min_frames=6)
        n1_clip = synth.synthesize(res1, "agent", rng, min_frames=8)
        n2_clip = synth.synthesize(res2, "agent", rng, min_frames=8)

        u_start = 4
        u_end = u_start + _clip_frames(u_clip)
        handoff_frame = u_end + 1
        f_start = handoff_frame + 1
        f_words = tok.encode(filler)
        f_span = max(_clip_frames(f_clip), len(f_words) * 2)
        f_end_est = f_start + f_span

        r1_len = len(tok.encode(res1)) + 2
        n1_words = tok.encode(res1)
        n1_span = max(_clip_frames(n1_clip), len(n1_words) * 2)
        r2_len = len(tok.encode(res2)) + 2
        n2_words = tok.encode(res2)
        n2_span = max(_clip_frames(n2_clip), len(n2_words) * 2)

        num_frames = max(
            180,
            f_end_est + 4 + r1_len + 1 + n1_span + 2 + r2_len + 1 + n2_span + ACOUSTIC_DELAY_FRAMES + 10,
        )
        user_audio, agent_audio, text_track, event_mask = _alloc_tracks(num_frames, tokens)
        _overlay_audio(user_audio, u_start, u_clip)
        text_track[handoff_frame] = tokens.handoff_id

        f_end = _place_words_in_span(text_track, f_start, f_words, f_span)
        _overlay_audio(agent_audio, f_start + ACOUSTIC_DELAY_FRAMES, f_clip)

        r1_start, r1_end = _place_injected_result(text_track, event_mask, f_end + 4, res1, tokens, tok)
        n1_start = r1_end + 1
        n1_end = _place_words_in_span(text_track, n1_start, n1_words, n1_span)
        _overlay_audio(agent_audio, n1_start + ACOUSTIC_DELAY_FRAMES, n1_clip)

        r2_start, r2_end = _place_injected_result(text_track, event_mask, n1_end + 2, res2, tokens, tok)
        n2_start = r2_end + 1
        _place_words_in_span(text_track, n2_start, n2_words, n2_span)
        _overlay_audio(agent_audio, n2_start + ACOUSTIC_DELAY_FRAMES, n2_clip)

        meta.user_transcript = cmd
        meta.agent_transcript = f"{filler} {res1} {res2}"
        meta.user_intent_end_frames.append(u_end)
        meta.expected_handoff_frames.append(handoff_frame)
        meta.result_spans.append(SpanAnnotation("result", r1_start, r1_end, res1))
        meta.result_spans.append(SpanAnnotation("result", r2_start, r2_end, res2))
        meta.active_clause_end_frames.extend([f_end, n1_end])
        meta.narration_start_frames.extend([n1_start, n2_start])

    else:  # REPLAY_CHAT
        prompt, reply = REPLAY_DIALOGUES[int(rng.integers(0, len(REPLAY_DIALOGUES)))]
        u_clip = synth.synthesize(prompt, "user", rng, min_frames=14)
        a_clip = synth.synthesize(reply, "agent", rng, min_frames=10)

        u_start = 6
        u_len = _clip_frames(u_clip)
        a_start = u_start + u_len + 2
        a_words = tok.encode(reply)
        a_span = max(_clip_frames(a_clip), len(a_words) * 2)
        num_frames = max(140, a_start + a_span + ACOUSTIC_DELAY_FRAMES + 10)

        user_audio, agent_audio, text_track, event_mask = _alloc_tracks(num_frames, tokens)
        _overlay_audio(user_audio, u_start, u_clip)
        _place_words_in_span(text_track, a_start, a_words, a_span)
        _overlay_audio(agent_audio, a_start + ACOUSTIC_DELAY_FRAMES, a_clip)
        meta.user_transcript = prompt
        meta.agent_transcript = reply

    meta.num_frames = num_frames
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
    tts_backend: str = "placeholder",
    tts_cache_dir: Path | None = None,
    tokenizer_kind: str = "hash",
    spm_model: Path | None = None,
) -> list[Path]:
    """Generate a stratified raw dataset (WAVs + frame plan JSONs) ready for Mimi encoding."""
    out_dir.mkdir(parents=True, exist_ok=True)
    rng = np.random.default_rng(seed)
    synthesizer = create_synthesizer(tts_backend, cache_dir=tts_cache_dir)
    tokenizer = create_tokenizer(tokenizer_kind, spm_model=spm_model)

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
        ep = build_episode(
            ep_id,
            scenario,
            rng,
            synthesizer=synthesizer,
            tokenizer=tokenizer,
        )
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
    parser.add_argument(
        "--tts",
        choices=("placeholder", "edge"),
        default="placeholder",
        help="Speech synthesis backend (placeholder for CPU smoke, edge for neural TTS)",
    )
    parser.add_argument(
        "--tts-cache",
        type=Path,
        default=None,
        help="Optional directory to cache synthesized 24 kHz WAV clips across episodes",
    )
    parser.add_argument(
        "--tokenizer",
        choices=("hash", "spm"),
        default="hash",
        help="Text tokenizer (hash for CPU smoke, spm for Moshi SentencePiece)",
    )
    parser.add_argument(
        "--spm-model",
        type=Path,
        default=None,
        help="Optional local path to Moshi tokenizer_spm_32k_3.model",
    )
    args = parser.parse_args(argv)

    plans = generate_dataset(
        args.out,
        args.episodes,
        seed=args.seed,
        tts_backend=args.tts,
        tts_cache_dir=args.tts_cache,
        tokenizer_kind=args.tokenizer,
        spm_model=args.spm_model,
    )
    print(
        f"Synthesized {len(plans)} raw 4-track episodes into {args.out} "
        f"(tts={args.tts}, tokenizer={args.tokenizer})"
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
