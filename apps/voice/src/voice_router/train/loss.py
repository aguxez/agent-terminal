"""Masked loss computation with control-token upweighting (NumPy reference + PyTorch)."""

from __future__ import annotations

from dataclasses import dataclass
from typing import Any

import numpy as np

from voice_router.schema import DEFAULT_TOKENS, ControlTokens


@dataclass(frozen=True)
class LossConfig:
    text_weight: float = 1.0
    audio_weight: float = 1.0
    handoff_token_weight: float = 12.0
    cancel_token_weight: float = 15.0
    post_result_first_token_weight: float = 6.0
    pad_token_weight: float = 0.1


def build_text_token_weights(
    agent_text_tokens: np.ndarray,
    system_event_mask: np.ndarray,
    cfg: LossConfig = LossConfig(),
    tokens: ControlTokens = DEFAULT_TOKENS,
) -> np.ndarray:
    """Compute per-frame weights for agent_text_tokens.

    Rules:
    - Any frame inside `system_event_mask` gets weight 0.0 (no loss on injected <RESULT>).
    - <HANDOFF> and <CANCEL> are upweighted to counter 99%+ pad/audio dominance.
    - The first spoken non-pad token after <RESULT_END> is upweighted to reinforce clean narration onset.
    - PAD / EPAD tokens are downweighted.
    """
    text = np.asarray(agent_text_tokens, dtype=np.int64)
    mask = np.asarray(system_event_mask, dtype=np.bool_)
    weights = np.ones(text.shape, dtype=np.float32)

    is_pad = (text == tokens.pad_id) | (text == tokens.epad_id)
    weights = np.where(is_pad, cfg.pad_token_weight, weights)
    weights = np.where(text == tokens.handoff_id, cfg.handoff_token_weight, weights)
    weights = np.where(text == tokens.cancel_id, cfg.cancel_token_weight, weights)

    # Boost the first non-pad spoken token immediately following each <RESULT_END>.
    if text.ndim == 1:
        _boost_post_result_1d(text, mask, weights, cfg, tokens)
    elif text.ndim == 2:
        for b in range(text.shape[0]):
            _boost_post_result_1d(text[b], mask[b], weights[b], cfg, tokens)
    else:
        raise ValueError(f"Expected 1D or 2D agent_text_tokens, got {text.shape}")

    # Strictly zero loss on all injected system event frames.
    weights = np.where(mask, 0.0, weights)
    return weights


def _boost_post_result_1d(
    text: np.ndarray,
    mask: np.ndarray,
    weights: np.ndarray,
    cfg: LossConfig,
    tokens: ControlTokens,
) -> None:
    t_len = text.shape[0]
    i = 0
    while i < t_len:
        if mask[i] and int(text[i]) == tokens.result_end_id:
            j = i + 1
            while j < t_len and not mask[j]:
                tok = int(text[j])
                if tok not in (tokens.pad_id, tokens.epad_id):
                    weights[j] = max(float(weights[j]), cfg.post_result_first_token_weight)
                    break
                j += 1
            i = j
        else:
            i += 1


def _log_softmax_last(logits: np.ndarray) -> np.ndarray:
    shifted = logits - np.max(logits, axis=-1, keepdims=True)
    return shifted - np.log(np.sum(np.exp(shifted), axis=-1, keepdims=True))


def compute_masked_loss_numpy(
    text_logits: np.ndarray,
    agent_text_tokens: np.ndarray,
    system_event_mask: np.ndarray,
    audio_logits: np.ndarray | None = None,
    agent_audio_codes: np.ndarray | None = None,
    cfg: LossConfig = LossConfig(),
    tokens: ControlTokens = DEFAULT_TOKENS,
) -> dict[str, float]:
    """Pure-NumPy reference implementation of masked text + audio loss.

    Note: user_audio_codes is intentionally omitted from this function's targets;
    loss is computed strictly on non-injected agent_text_tokens and agent_audio_codes.
    """
    weights = build_text_token_weights(agent_text_tokens, system_event_mask, cfg=cfg, tokens=tokens)
    log_probs = _log_softmax_last(text_logits.astype(np.float64))
    flat_lp = log_probs.reshape(-1, log_probs.shape[-1])
    flat_tgt = agent_text_tokens.reshape(-1)
    nll = -flat_lp[np.arange(flat_tgt.size), flat_tgt].reshape(agent_text_tokens.shape)

    weight_sum = float(np.sum(weights))
    text_loss = float(np.sum(nll * weights) / max(weight_sum, 1e-8))

    audio_loss = 0.0
    if audio_logits is not None and agent_audio_codes is not None:
        a_lp = _log_softmax_last(audio_logits.astype(np.float64))
        a_flat_lp = a_lp.reshape(-1, a_lp.shape[-1])
        a_flat_tgt = agent_audio_codes.reshape(-1)
        a_nll = -a_flat_lp[np.arange(a_flat_tgt.size), a_flat_tgt]
        audio_loss = float(np.mean(a_nll))

    total = cfg.text_weight * text_loss + cfg.audio_weight * audio_loss
    return {
        "total_loss": total,
        "text_loss": text_loss,
        "audio_loss": audio_loss,
        "active_text_weight": weight_sum,
    }


def compute_masked_loss_torch(
    text_logits: Any,
    agent_text_tokens: Any,
    system_event_mask: Any,
    audio_logits: Any | None = None,
    agent_audio_codes: Any | None = None,
    text_valid_mask: Any | None = None,
    audio_valid_mask: Any | None = None,
    cfg: LossConfig = LossConfig(),
    tokens: ControlTokens = DEFAULT_TOKENS,
) -> tuple[Any, dict[str, float]]:
    """PyTorch masked loss mirroring `compute_masked_loss_numpy` for GPU LoRA runs.

    Handles Moshi `LMOutput` conventions: `[B, 1, T, V]` text logits and `NaN`
    values at invalid delayed positions guarded by `text_valid_mask`/`audio_valid_mask`.
    """
    import torch
    import torch.nn.functional as F

    if text_logits.ndim == 4 and text_logits.shape[1] == 1:
        text_logits = text_logits.squeeze(1)
    safe_text_logits = torch.nan_to_num(text_logits, nan=0.0)

    weights_np = build_text_token_weights(
        agent_text_tokens.detach().cpu().numpy(),
        system_event_mask.detach().cpu().numpy(),
        cfg=cfg,
        tokens=tokens,
    )
    weights = torch.from_numpy(weights_np).to(
        device=safe_text_logits.device, dtype=safe_text_logits.dtype
    )
    if text_valid_mask is not None:
        t_mask = text_valid_mask.squeeze(1) if text_valid_mask.ndim == 3 else text_valid_mask
        weights = weights * t_mask.to(device=weights.device, dtype=weights.dtype)

    nll = F.cross_entropy(
        safe_text_logits.reshape(-1, safe_text_logits.shape[-1]),
        agent_text_tokens.reshape(-1).long(),
        reduction="none",
    ).reshape_as(weights)
    text_loss = (nll * weights).sum() / weights.sum().clamp_min(1e-8)

    if audio_logits is not None and agent_audio_codes is not None:
        safe_audio_logits = torch.nan_to_num(audio_logits, nan=0.0)
        a_nll = F.cross_entropy(
            safe_audio_logits.reshape(-1, safe_audio_logits.shape[-1]),
            agent_audio_codes.reshape(-1).long(),
            reduction="none",
        ).reshape_as(agent_audio_codes)
        if audio_valid_mask is not None:
            a_mask = audio_valid_mask.to(device=a_nll.device, dtype=a_nll.dtype)
            audio_loss = (a_nll * a_mask).sum() / a_mask.sum().clamp_min(1e-8)
        else:
            audio_loss = a_nll.mean()
    else:
        audio_loss = text_loss.new_zeros(())

    total = cfg.text_weight * text_loss + cfg.audio_weight * audio_loss
    metrics = {
        "total_loss": float(total.detach().cpu().item()),
        "text_loss": float(text_loss.detach().cpu().item()),
        "audio_loss": float(audio_loss.detach().cpu().item()),
        "active_text_weight": float(weights.sum().detach().cpu().item()),
    }
    return total, metrics
