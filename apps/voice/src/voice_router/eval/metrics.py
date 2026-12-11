"""Offline evaluation metrics covering all 5 voice-router quality criteria and diagnostics."""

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
class ScenarioBreakdown:
    """Per-scenario counts and error summary for targeted training iteration."""

    episodes: int = 0
    handoff_tp: int = 0
    handoff_fp: int = 0
    handoff_fn: int = 0
    cancel_tp: int = 0
    cancel_fp: int = 0
    cancel_fn: int = 0
    false_barge_ins: int = 0
    mean_result_wer: float | None = None


@dataclass
class FailureCase:
    """Single actionable error surfaced during evaluation."""

    episode_id: str
    scenario: str
    kind: str
    detail: str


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
    cancel_precision: float = 1.0
    cancel_recall: float = 1.0
    cancel_f1: float = 1.0
    per_scenario: dict[str, ScenarioBreakdown] = field(default_factory=dict)
    failure_cases: list[FailureCase] = field(default_factory=list)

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


def _prf(tp: int, fp: int, fn: int) -> tuple[float, float, float]:
    if tp == 0 and fp == 0 and fn == 0:
        return 1.0, 1.0, 1.0
    precision = tp / max(tp + fp, 1)
    recall = tp / max(tp + fn, 1)
    f1 = 2 * precision * recall / max(precision + recall, 1e-8)
    return precision, recall, f1


# Shared with VoiceRouterSession so offline eval scores what the runtime acts on.
HANDOFF_DEBOUNCE_FRAMES = 12
CANCEL_DEBOUNCE_FRAMES = 12


def _debounce_frames(frames: list[int], min_gap: int) -> list[int]:
    """Collapse bursty adjacent trigger frames within min_gap into the earliest fire."""
    if min_gap <= 0 or not frames:
        return list(frames)
    out: list[int] = []
    for f in sorted(frames):
        if not out or f - out[-1] >= min_gap:
            out.append(f)
    return out


def evaluate_predictions(
    samples: list[TrackSample],
    predictions: list[EpisodePrediction],
    tokens: ControlTokens = DEFAULT_TOKENS,
    match_tolerance_frames: int = 4,
    max_failure_cases: int = 20,
    handoff_debounce_frames: int = HANDOFF_DEBOUNCE_FRAMES,
    cancel_debounce_frames: int = CANCEL_DEBOUNCE_FRAMES,
) -> EvalReport:
    """Compute all 5 evaluation metric groups plus per-scenario breakdown and failures."""
    pred_by_id = {p.episode_id: p for p in predictions}

    tp_h = fp_h = fn_h = 0
    tp_c = fp_c = fn_c = 0
    handoff_latencies_ms: list[float] = []
    abort_latencies_ms: list[float] = []

    hard_neg_total = 0
    hard_neg_false_cancels = 0

    result_wers: list[float] = []
    clause_checks = 0
    clause_passed = 0

    utmos_deltas: list[float] = []
    per_scenario: dict[str, ScenarioBreakdown] = {}
    scenario_wers: dict[str, list[float]] = {}
    failure_cases: list[FailureCase] = []

    def _record_failure(ep_id: str, scenario: str, kind: str, detail: str) -> None:
        if len(failure_cases) < max_failure_cases:
            failure_cases.append(FailureCase(ep_id, scenario, kind, detail))

    for sample in samples:
        pred = pred_by_id.get(sample.metadata.episode_id)
        if pred is None:
            continue

        meta = sample.metadata
        sc = meta.scenario
        bucket = per_scenario.setdefault(sc, ScenarioBreakdown())
        bucket.episodes += 1

        pred_text = pred.pred_text_tokens
        pred_audio = pred.pred_audio_codes

        pred_handoffs = _debounce_frames(
            np.where(pred_text == tokens.handoff_id)[0].tolist(),
            min_gap=handoff_debounce_frames,
        )
        pred_cancels = _debounce_frames(
            np.where(pred_text == tokens.cancel_id)[0].tolist(),
            min_gap=cancel_debounce_frames,
        )

        # 1 & 2. Handoff precision/recall/F1 + latency from user end-of-intent.
        tp, fp, fn, matched = _match_events(
            meta.expected_handoff_frames,
            pred_handoffs,
            tolerance_frames=match_tolerance_frames,
        )
        tp_h += tp
        fp_h += fp
        fn_h += fn
        bucket.handoff_tp += tp
        bucket.handoff_fp += fp
        bucket.handoff_fn += fn
        if fp > 0:
            _record_failure(
                meta.episode_id,
                sc,
                "fp_handoff",
                f"expected={meta.expected_handoff_frames}, predicted={pred_handoffs}",
            )
        if fn > 0:
            _record_failure(
                meta.episode_id,
                sc,
                "fn_handoff",
                f"expected={meta.expected_handoff_frames}, predicted={pred_handoffs}",
            )
        for idx, (_, pred_frame) in enumerate(matched):
            if idx < len(meta.user_intent_end_frames):
                delta_frames = max(0, pred_frame - meta.user_intent_end_frames[idx])
                handoff_latencies_ms.append(delta_frames * FRAME_MS)

        # 3a. Barge-in abort speed (from barge-in start to <CANCEL> + audio/text halt).
        # Stub shards encode silence as all-zero RVQ frames; real Mimi encodes silence
        # as non-zero time-varying RVQ codes, so when no all-zero frames exist after
        # cancel_frame we measure halt by the first non-speaking text frame (pad/epad/cancel)
        # or matching Mimi silence semantic code.
        has_stub_zeros = bool(
            pred_audio.size > 0 and np.any(np.all(pred_audio == 0, axis=0))
        )
        silence_code0 = (
            int(sample.agent_audio_codes[0, 0])
            if sample.agent_audio_codes.size > 0
            else 0
        )
        c_tp, c_fp, c_fn, cancel_matches = _match_events(
            meta.expected_cancel_frames,
            pred_cancels,
            tolerance_frames=match_tolerance_frames,
        )
        tp_c += c_tp
        fp_c += c_fp
        fn_c += c_fn
        bucket.cancel_tp += c_tp
        bucket.cancel_fp += c_fp
        bucket.cancel_fn += c_fn
        if c_fp > 0:
            _record_failure(
                meta.episode_id,
                sc,
                "fp_cancel",
                f"expected={meta.expected_cancel_frames}, predicted={pred_cancels}",
            )
        if c_fn > 0:
            _record_failure(
                meta.episode_id,
                sc,
                "fn_cancel",
                f"expected={meta.expected_cancel_frames}, predicted={pred_cancels}",
            )
        for idx, (_, cancel_frame) in enumerate(cancel_matches):
            if idx < len(meta.barge_in_start_frames):
                barge_start = meta.barge_in_start_frames[idx]
                silent_frame = cancel_frame
                first_text_halt: int | None = None
                while silent_frame < pred_audio.shape[1]:
                    all_zero = not np.any(pred_audio[:, silent_frame] != 0)
                    text_halted = int(pred_text[silent_frame]) in (
                        tokens.pad_id,
                        tokens.epad_id,
                        tokens.cancel_id,
                    )
                    if first_text_halt is None and silent_frame > cancel_frame and text_halted:
                        first_text_halt = silent_frame
                    if has_stub_zeros:
                        if all_zero:
                            break
                    elif int(pred_audio[0, silent_frame]) == silence_code0 and text_halted:
                        break
                    silent_frame += 1
                if not has_stub_zeros and silent_frame >= pred_audio.shape[1] and first_text_halt is not None:
                    silent_frame = first_text_halt
                abort_latencies_ms.append(max(0, silent_frame - barge_start) * FRAME_MS)

        # 3b. False barge-in rate on hard-negative spans (noise, coughs, backchannels).
        for span in meta.hard_negative_spans:
            hard_neg_total += 1
            triggered = any(span.start_frame <= c <= span.end_frame + 4 for c in pred_cancels)
            if triggered:
                hard_neg_false_cancels += 1
                bucket.false_barge_ins += 1

        # 4. Result narration WER and clause-boundary integrity.
        for idx, span in enumerate(meta.result_spans):
            if idx < len(pred.narrated_results):
                wer = word_error_rate(span.text, pred.narrated_results[idx])
                result_wers.append(wer)
                scenario_wers.setdefault(sc, []).append(wer)
                if wer > 0.25:
                    _record_failure(
                        meta.episode_id,
                        sc,
                        "high_wer",
                        f"wer={wer:.2f} ref={span.text!r} hyp={pred.narrated_results[idx]!r}",
                    )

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

    for sc, wers in scenario_wers.items():
        if wers and sc in per_scenario:
            per_scenario[sc].mean_result_wer = float(np.mean(wers))

    precision, recall, f1 = _prf(tp_h, fp_h, fn_h)
    c_prec, c_rec, c_f1 = _prf(tp_c, fp_c, fn_c)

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
        cancel_precision=c_prec,
        cancel_recall=c_rec,
        cancel_f1=c_f1,
        per_scenario=per_scenario,
        failure_cases=failure_cases,
    )


def format_eval_summary(report: EvalReport) -> str:
    """Render a compact Markdown summary table for quick iteration review."""
    lines = [
        f"Evaluated {report.episodes_evaluated} episodes",
        (
            f"Handoff P/R/F1: {report.handoff_precision:.3f} / {report.handoff_recall:.3f} / "
            f"{report.handoff_f1:.3f} (p50={report.handoff_latency_p50_ms:.0f}ms, "
            f"p95={report.handoff_latency_p95_ms:.0f}ms)"
        ),
        (
            f"Cancel  P/R/F1: {report.cancel_precision:.3f} / {report.cancel_recall:.3f} / "
            f"{report.cancel_f1:.3f} (abort p50={report.barge_in_abort_p50_ms:.0f}ms, "
            f"false_barge_in={report.false_barge_in_rate:.3f})"
        ),
        (
            f"Result WER: {report.result_wer:.3f} | "
            f"Clause integrity: {report.clause_integrity_rate:.3f}"
        ),
        "",
        "| Scenario | Eps | H-TP | H-FP | H-FN | C-TP | C-FP | C-FN | FalseBarge | WER |",
        "| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |",
    ]
    for sc in sorted(report.per_scenario):
        b = report.per_scenario[sc]
        wer_str = f"{b.mean_result_wer:.3f}" if b.mean_result_wer is not None else "-"
        lines.append(
            f"| {sc} | {b.episodes} | {b.handoff_tp} | {b.handoff_fp} | {b.handoff_fn} | "
            f"{b.cancel_tp} | {b.cancel_fp} | {b.cancel_fn} | {b.false_barge_ins} | {wer_str} |"
        )
    if report.failure_cases:
        lines.append("")
        lines.append(f"Top failure cases ({len(report.failure_cases)}):")
        for fc in report.failure_cases[:10]:
            lines.append(f"- [{fc.kind}] {fc.episode_id} ({fc.scenario}): {fc.detail}")
    return "\n".join(lines)
