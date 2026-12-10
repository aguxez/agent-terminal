"""BF16 LoRA training harness targeting Moshi's Temporal Transformer.

Freezes Mimi and the Depth Transformer, extends Moshi's text embedding/head for
control tokens, enables gradient checkpointing for 48 GB L40S / 80 GB A100
portability, and supports `--dry-run` on CPU without torch.
"""

from __future__ import annotations

import argparse
import json
import math
import os
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any

import numpy as np

from voice_router.schema import DEFAULT_TOKENS, ControlTokens, InjectionMode
from voice_router.train.dataset import ReplayMixingDataset
from voice_router.train.loss import LossConfig, compute_masked_loss_numpy, compute_masked_loss_torch
from voice_router.train.vocab import (
    BaseVocabSizes,
    extend_text_vocab_for_control_tokens,
    save_control_token_weights,
)

MOSHI_DEFAULT_TARGET_MODULES = (
    r".*(self_attn\.(in_projs|out_projs)\.0|gating\.(linear_in|linear_out))$"
)


@dataclass
class TrainConfig:
    checkpoint: str = "kyutai/moshiko-pytorch-bf16"
    freeze_mimi: bool = True
    freeze_depth_transformer: bool = True
    event_injection_mode: str = InjectionMode.INLINE_FORCE_DECODE.value
    lora_rank: int = 16
    lora_alpha: int = 32
    lora_dropout: float = 0.05
    target_modules: str | list[str] = MOSHI_DEFAULT_TARGET_MODULES
    gradient_checkpointing: bool = True
    micro_batch_size: int = 2
    gradient_accumulation_steps: int = 8
    learning_rate: float = 1.5e-4
    weight_decay: float = 0.01
    warmup_steps: int = 50
    max_steps: int = 1000
    max_frames_per_sample: int = 750
    replay_ratio: float = 0.25
    val_ratio: float = 0.1
    save_every_steps: int = 200
    eval_every_steps: int = 100
    loss: LossConfig = field(default_factory=LossConfig)


def compute_lr(
    step: int,
    max_steps: int,
    base_lr: float,
    warmup_steps: int = 0,
    min_lr_ratio: float = 0.1,
) -> float:
    """Linear warmup followed by cosine decay down to `base_lr * min_lr_ratio`."""
    if step <= 0:
        return 0.0
    if warmup_steps > 0 and step <= warmup_steps:
        return base_lr * (step / float(warmup_steps))
    if max_steps <= warmup_steps:
        return base_lr
    progress = min(1.0, max(0.0, (step - warmup_steps) / float(max_steps - warmup_steps)))
    cosine = 0.5 * (1.0 + math.cos(math.pi * progress))
    return base_lr * (min_lr_ratio + (1.0 - min_lr_ratio) * cosine)


def _parse_scalar(raw: str) -> Any:
    val = raw.strip()
    if val.lower() == "true":
        return True
    if val.lower() == "false":
        return False
    try:
        return int(val)
    except ValueError:
        pass
    try:
        return float(val)
    except ValueError:
        return val.strip("'\"")


def _load_yaml_fallback(text: str) -> dict[str, Any]:
    """Minimal nested-section YAML reader used only when PyYAML is not installed."""
    root: dict[str, Any] = {}
    section: str | None = None
    list_key: str | None = None
    for raw_line in text.splitlines():
        line = raw_line.split("#", 1)[0].rstrip()
        if not line.strip():
            continue
        indent = len(line) - len(line.lstrip())
        stripped = line.strip()
        if indent == 0 and stripped.endswith(":"):
            section = stripped[:-1]
            root[section] = {}
            list_key = None
        elif section is not None and stripped.startswith("- ") and list_key is not None:
            root[section][list_key].append(_parse_scalar(stripped[2:]))
        elif section is not None and ":" in stripped:
            k, v = stripped.split(":", 1)
            k = k.strip()
            if not v.strip():
                root[section][k] = []
                list_key = k
            else:
                root[section][k] = _parse_scalar(v)
                list_key = None
    return root


def load_train_config(path: Path) -> TrainConfig:
    text = path.read_text(encoding="utf-8")
    try:
        import yaml  # type: ignore[import-untyped]

        raw = yaml.safe_load(text) or {}
    except ImportError:
        raw = _load_yaml_fallback(text)

    model = raw.get("model", {})
    lora = raw.get("lora", {})
    tr = raw.get("training", {})
    ls = raw.get("loss", {})

    raw_targets = lora.get("target_modules", MOSHI_DEFAULT_TARGET_MODULES)
    target_modules: str | list[str] = (
        str(raw_targets) if isinstance(raw_targets, str) else list(raw_targets)
    )

    return TrainConfig(
        checkpoint=str(model.get("checkpoint", TrainConfig.checkpoint)),
        freeze_mimi=bool(model.get("freeze_mimi", True)),
        freeze_depth_transformer=bool(model.get("freeze_depth_transformer", True)),
        event_injection_mode=str(
            model.get("event_injection_mode", InjectionMode.INLINE_FORCE_DECODE.value)
        ),
        lora_rank=int(lora.get("rank", 16)),
        lora_alpha=int(lora.get("alpha", 32)),
        lora_dropout=float(lora.get("dropout", 0.05)),
        target_modules=target_modules,
        gradient_checkpointing=bool(tr.get("gradient_checkpointing", True)),
        micro_batch_size=int(tr.get("micro_batch_size", 2)),
        gradient_accumulation_steps=int(tr.get("gradient_accumulation_steps", 8)),
        learning_rate=float(tr.get("learning_rate", 1.5e-4)),
        weight_decay=float(tr.get("weight_decay", 0.01)),
        warmup_steps=int(tr.get("warmup_steps", 50)),
        max_steps=int(tr.get("max_steps", 1000)),
        max_frames_per_sample=int(tr.get("max_frames_per_sample", 750)),
        replay_ratio=float(tr.get("replay_ratio", 0.25)),
        val_ratio=float(tr.get("val_ratio", 0.1)),
        save_every_steps=int(tr.get("save_every_steps", 200)),
        eval_every_steps=int(tr.get("eval_every_steps", 100)),
        loss=LossConfig(
            text_weight=float(ls.get("text_weight", 1.0)),
            audio_weight=float(ls.get("audio_weight", 1.0)),
            handoff_token_weight=float(ls.get("handoff_token_weight", 12.0)),
            cancel_token_weight=float(ls.get("cancel_token_weight", 15.0)),
            post_result_first_token_weight=float(ls.get("post_result_first_token_weight", 6.0)),
            pad_token_weight=float(ls.get("pad_token_weight", 0.1)),
        ),
    )


def run_dry_run(
    shard_dir: Path,
    cfg: TrainConfig,
    steps: int = 5,
    seed: int = 7,
    tokens: ControlTokens = DEFAULT_TOKENS,
) -> dict[str, float]:
    """Verify data loading, train/val split, LR schedule, and masked loss on CPU without torch."""
    train_ds = ReplayMixingDataset(
        shard_dir=shard_dir,
        replay_ratio=cfg.replay_ratio,
        max_frames=cfg.max_frames_per_sample,
        split="train",
        val_ratio=cfg.val_ratio,
    )
    val_ds = ReplayMixingDataset(
        shard_dir=shard_dir,
        replay_ratio=cfg.replay_ratio,
        max_frames=cfg.max_frames_per_sample,
        split="val",
        val_ratio=cfg.val_ratio,
    )
    rng = np.random.default_rng(seed)
    vocab_size = tokens.result_end_id + 16
    losses: list[float] = []
    replay_count = 0
    total_samples = 0

    for step in range(1, steps + 1):
        lr = compute_lr(step, cfg.max_steps, cfg.learning_rate, cfg.warmup_steps)
        batch = train_ds.sample_batch(cfg.micro_batch_size, rng)
        bsz, t_len = batch.agent_text_tokens.shape
        # Small synthetic logits just to exercise the masked loss math end-to-end.
        fake_logits = rng.standard_normal((bsz, t_len, vocab_size)).astype(np.float32) * 0.05
        metrics = compute_masked_loss_numpy(
            text_logits=fake_logits,
            agent_text_tokens=batch.agent_text_tokens,
            system_event_mask=batch.system_event_mask,
            cfg=cfg.loss,
            tokens=tokens,
        )
        losses.append(metrics["total_loss"])
        replay_count += sum(1 for r in batch.is_replay if r)
        total_samples += bsz
        print(
            f"[dry-run step {step}/{steps}] lr={lr:.2e} "
            f"loss={metrics['total_loss']:.4f} "
            f"active_weight={metrics['active_text_weight']:.1f} "
            f"episodes={batch.episode_ids}"
        )

    val_losses: list[float] = []
    for vbatch in val_ds.iter_batches(cfg.micro_batch_size):
        bsz, t_len = vbatch.agent_text_tokens.shape
        fake_logits = rng.standard_normal((bsz, t_len, vocab_size)).astype(np.float32) * 0.05
        vmetrics = compute_masked_loss_numpy(
            text_logits=fake_logits,
            agent_text_tokens=vbatch.agent_text_tokens,
            system_event_mask=vbatch.system_event_mask,
            cfg=cfg.loss,
            tokens=tokens,
        )
        val_losses.append(vmetrics["total_loss"])

    return {
        "mean_loss": float(np.mean(losses)),
        "mean_val_loss": float(np.mean(val_losses)) if val_losses else 0.0,
        "observed_replay_ratio": replay_count / max(total_samples, 1),
        "train_shards": float(len(train_ds.all_paths)),
        "val_shards": float(len(val_ds.all_paths)),
    }


def _evaluate_val_loss_torch(
    lm: Any,
    val_ds: ReplayMixingDataset,
    cfg: TrainConfig,
    device: str,
    tokens: ControlTokens,
) -> float:
    import torch

    lm.eval()
    losses: list[float] = []
    with torch.no_grad():
        for batch in val_ds.iter_batches(cfg.micro_batch_size):
            text_tgt = torch.from_numpy(batch.agent_text_tokens).to(device)
            event_mask = torch.from_numpy(batch.system_event_mask).to(device)
            user_codes = torch.from_numpy(batch.user_audio_codes).to(device)
            agent_codes = torch.from_numpy(batch.agent_audio_codes).to(device)
            codes = torch.cat([text_tgt.unsqueeze(1), agent_codes, user_codes], dim=1)
            with torch.amp.autocast("cuda", dtype=torch.bfloat16, enabled=(device == "cuda")):
                out = lm(codes)
                _, metrics = compute_masked_loss_torch(
                    text_logits=out.text_logits,
                    agent_text_tokens=text_tgt,
                    system_event_mask=event_mask,
                    audio_logits=getattr(out, "logits", None),
                    agent_audio_codes=agent_codes,
                    text_valid_mask=getattr(out, "text_mask", None),
                    audio_valid_mask=getattr(out, "mask", None),
                    cfg=cfg.loss,
                    tokens=tokens,
                )
            losses.append(metrics["total_loss"])
    lm.train()
    return float(np.mean(losses)) if losses else 0.0


def _save_checkpoint(
    lm: Any,
    base_vocab_sizes: BaseVocabSizes,
    cfg: TrainConfig,
    ckpt_dir: Path,
    tokens: ControlTokens,
) -> None:
    ckpt_dir.mkdir(parents=True, exist_ok=True)
    lm.transformer.save_pretrained(str(ckpt_dir))
    save_control_token_weights(lm, base_vocab_sizes, ckpt_dir, tokens=tokens)
    (ckpt_dir / "train_config.json").write_text(
        json.dumps(cfg.__dict__, default=str, indent=2), encoding="utf-8"
    )


def run_gpu_training(
    shard_dir: Path,
    cfg: TrainConfig,
    out_dir: Path,
    tokens: ControlTokens = DEFAULT_TOKENS,
) -> None:
    """Attach LoRA to Moshi's Temporal Transformer and run BF16 training."""
    os.environ.setdefault("NO_TORCH_COMPILE", "1")
    try:
        import torch
        from huggingface_hub import hf_hub_download
        from moshi.models import loaders
        from peft import LoraConfig, get_peft_model
    except ImportError as exc:
        raise RuntimeError(
            "GPU LoRA training requires `pip install -e '.[train]'` (torch, moshi, peft)."
        ) from exc

    device = "cuda" if torch.cuda.is_available() else "cpu"
    repo_id = cfg.checkpoint or loaders.DEFAULT_REPO
    moshi_weight = hf_hub_download(repo_id, loaders.MOSHI_NAME)
    lm = loaders.get_moshi_lm(moshi_weight, device=device)
    lm.to(dtype=torch.bfloat16)

    for param in lm.parameters():
        param.requires_grad_(False)

    base_vocab_sizes = extend_text_vocab_for_control_tokens(lm, tokens=tokens, trainable=True)

    if cfg.gradient_checkpointing and hasattr(lm.transformer, "gradient_checkpointing_enable"):
        lm.transformer.gradient_checkpointing_enable()

    lora_cfg = LoraConfig(
        r=cfg.lora_rank,
        lora_alpha=cfg.lora_alpha,
        lora_dropout=cfg.lora_dropout,
        target_modules=cfg.target_modules,
        bias="none",
    )
    # Apply LoRA exclusively to the Temporal Transformer; Depth Transformer remains frozen.
    lm.transformer = get_peft_model(lm.transformer, lora_cfg)
    lm.train()

    trainable = [p for p in lm.parameters() if p.requires_grad]
    optimizer = torch.optim.AdamW(trainable, lr=cfg.learning_rate, weight_decay=cfg.weight_decay)

    train_ds = ReplayMixingDataset(
        shard_dir=shard_dir,
        replay_ratio=cfg.replay_ratio,
        max_frames=cfg.max_frames_per_sample,
        split="train",
        val_ratio=cfg.val_ratio,
    )
    val_ds = ReplayMixingDataset(
        shard_dir=shard_dir,
        replay_ratio=cfg.replay_ratio,
        max_frames=cfg.max_frames_per_sample,
        split="val",
        val_ratio=cfg.val_ratio,
    )
    rng = np.random.default_rng(42)
    out_dir.mkdir(parents=True, exist_ok=True)
    metrics_log = out_dir / "metrics.jsonl"

    optimizer.zero_grad(set_to_none=True)
    for step in range(1, cfg.max_steps + 1):
        lr = compute_lr(step, cfg.max_steps, cfg.learning_rate, cfg.warmup_steps)
        for group in optimizer.param_groups:
            group["lr"] = lr

        accum_loss = 0.0
        for _ in range(cfg.gradient_accumulation_steps):
            batch = train_ds.sample_batch(cfg.micro_batch_size, rng)
            text_tgt = torch.from_numpy(batch.agent_text_tokens).to(device)
            event_mask = torch.from_numpy(batch.system_event_mask).to(device)
            user_codes = torch.from_numpy(batch.user_audio_codes).to(device)
            agent_codes = torch.from_numpy(batch.agent_audio_codes).to(device)

            # Moshi LM expects concatenated [text, agent_audio, user_audio] codes [B, 1+2K, T].
            codes = torch.cat([text_tgt.unsqueeze(1), agent_codes, user_codes], dim=1)
            with torch.amp.autocast("cuda", dtype=torch.bfloat16, enabled=(device == "cuda")):
                out = lm(codes)
                loss, metrics = compute_masked_loss_torch(
                    text_logits=out.text_logits,
                    agent_text_tokens=text_tgt,
                    system_event_mask=event_mask,
                    audio_logits=getattr(out, "logits", None),
                    agent_audio_codes=agent_codes,
                    text_valid_mask=getattr(out, "text_mask", None),
                    audio_valid_mask=getattr(out, "mask", None),
                    cfg=cfg.loss,
                    tokens=tokens,
                )
                (loss / cfg.gradient_accumulation_steps).backward()
                accum_loss += metrics["total_loss"] / cfg.gradient_accumulation_steps

        torch.nn.utils.clip_grad_norm_(trainable, 1.0)
        optimizer.step()
        optimizer.zero_grad(set_to_none=True)

        record: dict[str, Any] = {"step": step, "lr": lr, "train_loss": accum_loss}
        if cfg.eval_every_steps > 0 and step % cfg.eval_every_steps == 0:
            val_loss = _evaluate_val_loss_torch(lm, val_ds, cfg, device, tokens)
            record["val_loss"] = val_loss
            print(f"[step {step}/{cfg.max_steps}] lr={lr:.2e} train={accum_loss:.4f} val={val_loss:.4f}")
        elif step % 10 == 0 or step == 1:
            print(f"[step {step}/{cfg.max_steps}] lr={lr:.2e} train={accum_loss:.4f}")

        with metrics_log.open("a", encoding="utf-8") as mf:
            mf.write(json.dumps(record) + "\n")

        if cfg.save_every_steps > 0 and step % cfg.save_every_steps == 0 and step < cfg.max_steps:
            step_dir = out_dir / f"step-{step:04d}"
            _save_checkpoint(lm, base_vocab_sizes, cfg, step_dir, tokens)

    _save_checkpoint(lm, base_vocab_sizes, cfg, out_dir, tokens)
    print(f"Saved Temporal Transformer LoRA adapter + control tokens to {out_dir}")


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Train Moshi Temporal Transformer LoRA.")
    parser.add_argument("--shards", type=Path, required=True)
    parser.add_argument("--config", type=Path, required=True)
    parser.add_argument("--out", type=Path, default=Path("work/ckpt"))
    parser.add_argument("--dry-run", action="store_true", help="Run CPU smoke loop without torch")
    parser.add_argument("--dry-run-steps", type=int, default=4)
    args = parser.parse_args(argv)

    cfg = load_train_config(args.config)
    if args.dry_run:
        summary = run_dry_run(args.shards, cfg, steps=args.dry_run_steps)
        print(f"Dry-run summary: {json.dumps(summary)}")
        return 0

    run_gpu_training(args.shards, cfg, args.out)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
