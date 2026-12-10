"""Control-token vocabulary extension for Moshi's text embeddings and LM head.

Moshi's base SentencePiece vocabulary has `text_card = 32_000` (with
`text_emb` and `depformer_text_emb` sized to `text_card + 1` for
`text_initial_token_id` and `text_linear` sized to `text_card`), whereas our
4 single-token control markers occupy 32_000..32_003. This module resizes
`lm.text_emb`, `lm.depformer_text_emb`, and `lm.text_linear` independently,
keeps the base rows frozen via gradient masking, and saves/loads only the newly
added rows alongside the PEFT LoRA adapter.
"""

from __future__ import annotations

from dataclasses import dataclass
from pathlib import Path
from typing import Any

from voice_router.schema import DEFAULT_TOKENS, ControlTokens

CONTROL_WEIGHTS_FILENAME = "control_tokens.pt"


@dataclass(frozen=True)
class BaseVocabSizes:
    """Original row counts prior to control-token vocabulary extension."""

    text_emb_rows: int
    depformer_text_emb_rows: int
    text_linear_rows: int


def required_text_vocab_size(tokens: ControlTokens = DEFAULT_TOKENS) -> int:
    """Minimum text_linear / text_card size needed to index all control tokens."""
    return max(tokens.special_str_to_id().values()) + 1


def required_text_embedding_size(tokens: ControlTokens = DEFAULT_TOKENS) -> int:
    """Minimum text_emb / depformer_text_emb size (text_card + 1 for text_initial_token_id)."""
    return required_text_vocab_size(tokens) + 1


def _row_grad_mask(base_rows: int) -> Any:
    def _hook(grad: Any) -> Any:
        if grad is None:
            return None
        masked = grad.clone()
        masked[:base_rows] = 0
        return masked

    return _hook


def _build_resized_embedding(old_emb: Any, new_rows: int) -> Any:
    """Create a resized embedding preserving ScaledEmbedding when present."""
    import torch

    dim = int(old_emb.embedding_dim)
    device = old_emb.weight.device
    dtype = old_emb.weight.dtype
    cls = old_emb.__class__

    if cls is not torch.nn.Embedding and hasattr(old_emb, "zero_idx"):
        try:
            return cls(
                new_rows,
                dim,
                zero_idx=old_emb.zero_idx,
                device=device,
                dtype=dtype,
            )
        except TypeError:
            pass
    return torch.nn.Embedding(new_rows, dim, device=device, dtype=dtype)


def _extend_embedding(old_emb: Any, new_rows: int, trainable: bool) -> tuple[Any, int]:
    import torch

    old_rows = int(old_emb.num_embeddings)
    if old_rows >= new_rows:
        return old_emb, old_rows

    extra = new_rows - old_rows
    dim = int(old_emb.embedding_dim)
    device = old_emb.weight.device
    dtype = old_emb.weight.dtype
    new_emb = _build_resized_embedding(old_emb, new_rows)
    with torch.no_grad():
        new_emb.weight[:old_rows].copy_(old_emb.weight)
        mean_emb = old_emb.weight.mean(dim=0, keepdim=True)
        noise = torch.randn((extra, dim), device=device, dtype=dtype) * 0.01
        new_emb.weight[old_rows:].copy_(mean_emb + noise)
    new_emb.weight.requires_grad_(trainable)
    if trainable:
        new_emb.weight.register_hook(_row_grad_mask(old_rows))
    return new_emb, old_rows


def extend_text_vocab_for_control_tokens(
    lm: Any,
    tokens: ControlTokens = DEFAULT_TOKENS,
    trainable: bool = True,
) -> BaseVocabSizes:
    """Resize `lm.text_emb`, `lm.depformer_text_emb`, and `lm.text_linear` if needed."""
    import torch

    needed_lin = required_text_vocab_size(tokens)
    needed_emb = required_text_embedding_size(tokens)

    lm.text_emb, old_emb_rows = _extend_embedding(lm.text_emb, needed_emb, trainable=trainable)

    if hasattr(lm, "depformer_text_emb") and lm.depformer_text_emb is not None:
        # Depth Transformer stays frozen; only extend rows so control/initial token IDs stay in-bounds.
        lm.depformer_text_emb, old_dep_rows = _extend_embedding(
            lm.depformer_text_emb, needed_emb, trainable=False
        )
    else:
        old_dep_rows = old_emb_rows

    old_lin_rows = (
        int(lm.text_linear.out_features)
        if hasattr(lm, "text_linear") and isinstance(lm.text_linear, torch.nn.Linear)
        else old_emb_rows
    )
    if (
        hasattr(lm, "text_linear")
        and isinstance(lm.text_linear, torch.nn.Linear)
        and old_lin_rows < needed_lin
    ):
        old_lin = lm.text_linear
        extra = needed_lin - old_lin_rows
        in_features = int(old_lin.in_features)
        has_bias = old_lin.bias is not None
        device = old_lin.weight.device
        dtype = old_lin.weight.dtype
        new_lin = torch.nn.Linear(
            in_features, needed_lin, bias=has_bias, device=device, dtype=dtype
        )
        with torch.no_grad():
            new_lin.weight[:old_lin_rows].copy_(old_lin.weight)
            mean_w = old_lin.weight.mean(dim=0, keepdim=True)
            new_lin.weight[old_lin_rows:].copy_(
                mean_w + torch.randn((extra, in_features), device=device, dtype=dtype) * 0.01
            )
            if has_bias and old_lin.bias is not None and new_lin.bias is not None:
                new_lin.bias[:old_lin_rows].copy_(old_lin.bias)
                new_lin.bias[old_lin_rows:].zero_()
        new_lin.weight.requires_grad_(trainable)
        if trainable:
            new_lin.weight.register_hook(_row_grad_mask(old_lin_rows))
            if has_bias and new_lin.bias is not None:
                new_lin.bias.requires_grad_(True)
                new_lin.bias.register_hook(_row_grad_mask(old_lin_rows))
        lm.text_linear = new_lin

    if hasattr(lm, "text_card"):
        lm.text_card = max(int(lm.text_card), needed_lin)

    return BaseVocabSizes(
        text_emb_rows=old_emb_rows,
        depformer_text_emb_rows=old_dep_rows,
        text_linear_rows=old_lin_rows,
    )


def save_control_token_weights(
    lm: Any,
    base_sizes: BaseVocabSizes,
    out_dir: Path,
    tokens: ControlTokens = DEFAULT_TOKENS,
) -> Path:
    """Persist only the newly added control-token embedding/head rows."""
    import torch

    payload: dict[str, Any] = {
        "base_emb_rows": base_sizes.text_emb_rows,
        "base_dep_emb_rows": base_sizes.depformer_text_emb_rows,
        "base_lin_rows": base_sizes.text_linear_rows,
        "vocab_size": required_text_vocab_size(tokens),
        "text_emb_rows": lm.text_emb.weight.detach()[base_sizes.text_emb_rows :].cpu(),
    }
    if hasattr(lm, "depformer_text_emb") and lm.depformer_text_emb is not None:
        payload["depformer_text_emb_rows"] = (
            lm.depformer_text_emb.weight.detach()[base_sizes.depformer_text_emb_rows :].cpu()
        )
    if hasattr(lm, "text_linear") and lm.text_linear is not None:
        payload["text_linear_rows"] = (
            lm.text_linear.weight.detach()[base_sizes.text_linear_rows :].cpu()
        )
        if lm.text_linear.bias is not None:
            payload["text_linear_bias"] = (
                lm.text_linear.bias.detach()[base_sizes.text_linear_rows :].cpu()
            )
    out_path = out_dir / CONTROL_WEIGHTS_FILENAME
    torch.save(payload, out_path)
    return out_path


def load_control_token_weights(
    lm: Any,
    ckpt_dir: Path,
    tokens: ControlTokens = DEFAULT_TOKENS,
) -> bool:
    """Restore saved control-token rows into an extended Moshi LM."""
    import torch

    weights_path = ckpt_dir / CONTROL_WEIGHTS_FILENAME
    if not weights_path.exists():
        return False
    base_sizes = extend_text_vocab_for_control_tokens(lm, tokens=tokens, trainable=False)
    payload = torch.load(
        weights_path, map_location=lm.text_emb.weight.device, weights_only=True
    )
    with torch.no_grad():
        emb_rows = payload["text_emb_rows"].to(dtype=lm.text_emb.weight.dtype)
        if emb_rows.shape[0] > 0:
            s0 = base_sizes.text_emb_rows
            lm.text_emb.weight[s0 : s0 + emb_rows.shape[0]].copy_(emb_rows)
        if (
            "depformer_text_emb_rows" in payload
            and hasattr(lm, "depformer_text_emb")
            and lm.depformer_text_emb is not None
        ):
            dep_rows = payload["depformer_text_emb_rows"].to(
                dtype=lm.depformer_text_emb.weight.dtype
            )
            if dep_rows.shape[0] > 0:
                s0 = base_sizes.depformer_text_emb_rows
                lm.depformer_text_emb.weight[s0 : s0 + dep_rows.shape[0]].copy_(dep_rows)
        if "text_linear_rows" in payload and hasattr(lm, "text_linear"):
            lin_rows = payload["text_linear_rows"].to(dtype=lm.text_linear.weight.dtype)
            if lin_rows.shape[0] > 0:
                s0 = base_sizes.text_linear_rows
                lm.text_linear.weight[s0 : s0 + lin_rows.shape[0]].copy_(lin_rows)
            if "text_linear_bias" in payload and lm.text_linear.bias is not None:
                bias_rows = payload["text_linear_bias"].to(dtype=lm.text_linear.bias.dtype)
                if bias_rows.shape[0] > 0:
                    s0 = base_sizes.text_linear_rows
                    lm.text_linear.bias[s0 : s0 + bias_rows.shape[0]].copy_(bias_rows)
    return True
