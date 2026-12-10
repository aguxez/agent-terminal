"""Offline evaluation metrics covering all 5 voice-router quality criteria."""

from __future__ import annotations

from dataclasses import asdict, dataclass, field
from typing import Any

import numpy as np

from voice_router.schema import DEFAULT_TOKENS, FRAME_MS, ControlTokens, TrackSample


@dataclass
class EpisodePrediction:
    """Model (or oracle) predictions for a single episode."""

    episode_id: str
    pred_text_tokens: np.ndarray  # [T]
    pred_audio_codes: np.ndarray  # [K, T]
    narrated_results: list[str] = field(default_factory=list)
    utmos_score: float | None = None
    base_utmos_score: float | None = None


@dataclass
class EvalReport:
    episodes_evaluated: int
    handoff_precision: float
    handoff_recall: float
    handoff_f1: float
    handoff_latency_p50_ms: float
    handoff_latency_p95_ms: float
    barge_in_abort_p50_ms: float
    barge_in_abort_p95_ms: float
    false_barge_in_rate: float
    result_wer: float
    clause_integrity_rate: float
    voice_utmos_delta: float | None = None

    def to_dict(self) -> dict[str, Any]:
        return asdict(self)


def word_error_rate(reference: str, hypothesis: str) -> float:
    """Standard Levenshtein word error rate (case-insensitive, punctuation-trimmed)."""
    ref = [w.strip(".,!?;:\"'").lower() for w in reference.split() if w.strip(".,!?;:\"'")]
    hyp = [w.strip(".,!?;:\"'").lower() for w in hypothesis.split() if w.strip(".,!?;:\"'")]
    if not ref:
        return 0.0 if not hyp else 1.0

    dp = list(range(len(hyp) + 1))
    for i, r_word in enumerate(ref, start=1):
        prev = dp[0]
        dp[0] = i
        for j, h_word in enumerate(hyp, start=1):
            temp = dp[j]
            cost = 0 if r_word == h_word else 1
            dp[j] = min(dp[j] + 1, dp[j - 1] + 1, prev + cost)
            prev = temp
    return dp[-1] / len(ref)


def _match_events(
    expected_frames: list[int],
    predicted_frames: list[int],
    tolerance_frames: int = 4,
) -> tuple[int, int, int, list[tuple[int, int]]]:
    """Greedy nearest-neighbor matching within ±tolerance_frames."""
    used_pred: set[int] = set()
    matches: list[tuple[int, int]] = []
    for exp in expected_frames:
        best_idx = -1
        best_dist = tolerance_frames + 1
        for idx, pred in enumerate(predicted_frames):
            if idx in used_pred:
                continue
            dist = abs(pred - exp)
            if dist <= tolerance_frames and dist < best_dist:
                best_dist = dist
                best_idx = idx
        if best_idx >= 0:
            used_pred.add(best_idx)
            matches.append((exp, predicted_frames[best_idx]))

    tp = len(matches)
    fp = len(predicted_frames) - tp
    fn = len(expected_frames) - tp
    return tp, fp, fn, matches


def _percentile(values: list[float], pct: float) -> float:
    if not values:
        return 0.0
    return float(np.percentile(np.asarray(values, dtype=np.float64), pct))


def evaluate_predictions(
    samples: list[TrackSample],
    predictions: list[EpisodePrediction],
    tokens: ControlTokens = DEFAULT_TOKENS,
    match_tolerance_frames: int = 4,
) -> EvalReport:
    """Compute all 5 evaluation metric groups across a dataset split."""
    pred_by_id = {p.episode_id: p for p in predictions}

    tp_h = fp_h = fn_h = 0
    handoff_latencies_ms: list[float] = []
    abort_latencies_ms: list[float] = []

    hard_neg_total = 0
    hard_neg_false_cancels = 0

    result_wers: list[float] = []
    clause_checks = 0
    clause_passed = 0

    utmos_deltas: list[float] = []

    for sample in samples:
        pred = pred_by_id.get(sample.metadata.episode_id)
        if pred is None:
            continue

        meta = sample.metadata
        pred_text = pred.pred_text_tokens
        pred_audio = pred.pred_audio_codes

        pred_handoffs = np.where(pred_text == tokens.handoff_id)[0].tolist()
        pred_cancels = np.where(pred_text == tokens.cancel_id)[0].tolist()

        # 1 & 2. Handoff precision/recall/F1 + latency from user end-of-intent.
        tp, fp, fn, matched = _match_events(
            meta.expected_handoff_frames,
            pred_handoffs,
            tolerance_frames=match_tolerance_frames,
        )
        tp_h += tp
        fp_h += fp
        fn_h += fn
        for idx, (_, pred_frame) in enumerate(matched):
            if idx < len(meta.user_intent_end_frames):
                delta_frames = max(0, pred_frame - meta.user_intent_end_frames[idx])
                handoff_latencies_ms.append(delta_frames * FRAME_MS)

        # 3a. Barge-in abort speed (from barge-in start to <CANCEL> + audio silence).
        # Real Mimi encodes silence as non-zero RVQ codes, so treat a frame as silent
        # when all codebooks are 0 (stub codec) or when semantic codebook 0 matches
        # the episode's silent leading frame with no spoken text token.
        silence_code0 = (
            int(sample.agent_audio_codes[0, 0])
            if sample.agent_audio_codes.size > 0
            else 0
        )
        _, _, _, cancel_matches = _match_events(
            meta.expected_cancel_frames,
            pred_cancels,
            tolerance_frames=match_tolerance_frames,
        )
        for idx, (_, cancel_frame) in enumerate(cancel_matches):
            if idx < len(meta.barge_in_start_frames):
                barge_start = meta.barge_in_start_frames[idx]
                silent_frame = cancel_frame
                while silent_frame < pred_audio.shape[1]:
                    all_zero = not np.any(pred_audio[:, silent_frame] != 0)
                    mimi_silent = (
                        int(pred_audio[0, silent_frame]) == silence_code0
                        and int(pred_text[silent_frame])
                        in (tokens.pad_id, tokens.epad_id, tokens.cancel_id)
                    )
                    if all_zero or mimi_silent:
                        break
                    silent_frame += 1
                abort_latencies_ms.append(max(0, silent_frame - barge_start) * FRAME_MS)

        # 3b. False barge-in rate on hard-negative spans (noise, coughs, backchannels).
        for span in meta.hard_negative_spans:
            hard_neg_total += 1
            triggered = any(span.start_frame <= c <= span.end_frame + 4 for c in pred_cancels)
            if triggered:
                hard_neg_false_cancels += 1

        # 4. Result narration WER and clause-boundary integrity.
        for idx, span in enumerate(meta.result_spans):
            if idx < len(pred.narrated_results):
                result_wers.append(word_error_rate(span.text, pred.narrated_results[idx]))

            clause_checks += 1
            clause_end = (
                meta.active_clause_end_frames[idx]
                if idx < len(meta.active_clause_end_frames)
                else span.start_frame
            )
            # First non-pad, non-control token after <RESULT_END> must occur after clause_end.
            after_result = pred_text[span.end_frame :]
            spoken_rel = [
                i
                for i, tok in enumerate(after_result.tolist())
                if tok
                not in (
                    tokens.pad_id,
                    tokens.epad_id,
                    tokens.result_start_id,
                    tokens.result_end_id,
                )
            ]
            if spoken_rel and (span.end_frame + spoken_rel[0]) >= clause_end:
                clause_passed += 1

        # 5. Voice regression delta (when UTMOS scores are supplied).
        if pred.utmos_score is not None and pred.base_utmos_score is not None:
            utmos_deltas.append(pred.utmos_score - pred.base_utmos_score)

    precision = tp_h / max(tp_h + fp_h, 1)
    recall = tp_h / max(tp_h + fn_h, 1)
    f1 = 2 * precision * recall / max(precision + recall, 1e-8)

    return EvalReport(
        episodes_evaluated=len(samples),
        handoff_precision=precision,
        handoff_recall=recall,
        handoff_f1=f1,
        handoff_latency_p50_ms=_percentile(handoff_latencies_ms, 50.0),
        handoff_latency_p95_ms=_percentile(handoff_latencies_ms, 95.0),
        barge_in_abort_p50_ms=_percentile(abort_latencies_ms, 50.0),
        barge_in_abort_p95_ms=_percentile(abort_latencies_ms, 95.0),
        false_barge_in_rate=hard_neg_false_cancels / max(hard_neg_total, 1),
        result_wer=float(np.mean(result_wers)) if result_wers else 0.0,
        clause_integrity_rate=clause_passed / max(clause_checks, 1),
        voice_utmos_delta=float(np.mean(utmos_deltas)) if utmos_deltas else None,
    )
