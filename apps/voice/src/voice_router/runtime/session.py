"""12.5 Hz streaming runtime loop coupling Moshi LM, SystemEventInjector, and orchestrator."""

from __future__ import annotations

import json
import os
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any, Protocol

import numpy as np

from voice_router.data.tokenizer import HashWordTokenizer, TextTokenizer
from voice_router.eval.metrics import (
    CANCEL_DEBOUNCE_FRAMES,
    HANDOFF_DEBOUNCE_FRAMES,
    EpisodePrediction,
)
from voice_router.eval.mock_orchestrator import MockAsyncOrchestrator
from voice_router.schema import (
    AUDIO_CODEBOOKS,
    DEFAULT_TOKENS,
    ControlTokens,
    InjectionMode,
    TrackSample,
)
from voice_router.train.injection import SystemEventInjector, create_injector
from voice_router.train.vocab import load_control_token_weights


@dataclass
class FrameOutput:
    """Single 80 ms frame emitted by the voice model."""

    text_token: int
    audio_codes: np.ndarray  # [K] int32


class FrameStepModel(Protocol):
    """Frame-synchronous model interface for streaming voice routing."""

    def reset(self) -> None: ...

    def step(
        self,
        frame_idx: int,
        user_audio_frame: np.ndarray,
        forced_text_token: int | None = None,
    ) -> FrameOutput: ...


class OracleStepModel:
    """Deterministic CPU model that replays a TrackSample while honoring forced tokens."""

    def __init__(self, sample: TrackSample, tokens: ControlTokens = DEFAULT_TOKENS) -> None:
        self.sample = sample
        self.tokens = tokens

    def reset(self) -> None:
        return None

    def step(
        self,
        frame_idx: int,
        user_audio_frame: np.ndarray,
        forced_text_token: int | None = None,
    ) -> FrameOutput:
        del user_audio_frame
        if frame_idx >= self.sample.num_frames:
            return FrameOutput(
                text_token=self.tokens.pad_id,
                audio_codes=np.zeros(self.sample.num_codebooks, dtype=np.int32),
            )
        tok = (
            forced_text_token
            if forced_text_token is not None
            else int(self.sample.agent_text_tokens[frame_idx])
        )
        # If the episode originally had an inline <RESULT>, let the live injector drive it instead.
        if forced_text_token is None and bool(self.sample.system_event_mask[frame_idx]):
            tok = self.tokens.pad_id
        audio = self.sample.agent_audio_codes[:, frame_idx].copy()
        return FrameOutput(text_token=tok, audio_codes=audio)


def suppress_unforced_result_markers(
    text_token: int,
    forced_text_token: int | None,
    pad_id: int,
    tokens: ControlTokens = DEFAULT_TOKENS,
) -> int:
    """Return pad for a <RESULT_START>/<RESULT_END> the model sampled on its own.

    Only the injector may open or close a result span; a self-sampled marker
    would duplicate the forced <RESULT_END> and confuse narration extraction.
    """
    if forced_text_token is None and text_token in (tokens.result_start_id, tokens.result_end_id):
        return pad_id
    return text_token


class MoshiCheckpointModel:
    """Loads a saved Temporal Transformer LoRA + control-token checkpoint for eval/inference."""

    def __init__(
        self,
        checkpoint_dir: Path,
        device: str | None = None,
        tokens: ControlTokens = DEFAULT_TOKENS,
    ) -> None:
        os.environ.setdefault("NO_TORCH_COMPILE", "1")
        try:
            import torch
            from huggingface_hub import hf_hub_download
            from moshi.models import loaders
            from peft import PeftModel
        except ImportError as exc:
            raise RuntimeError(
                "Checkpoint inference requires `pip install -e '.[train]'` (torch, moshi, peft)."
            ) from exc

        self._torch = torch
        self.tokens = tokens
        self.device = device or ("cuda" if torch.cuda.is_available() else "cpu")

        cfg_path = checkpoint_dir / "train_config.json"
        repo_id = loaders.DEFAULT_REPO
        if cfg_path.exists():
            raw_cfg = json.loads(cfg_path.read_text(encoding="utf-8"))
            repo_id = str(raw_cfg.get("checkpoint", loaders.DEFAULT_REPO))

        moshi_weight = hf_hub_download(repo_id, loaders.MOSHI_NAME)
        lm = loaders.get_moshi_lm(moshi_weight, device=self.device)
        lm.to(dtype=torch.bfloat16)
        load_control_token_weights(lm, checkpoint_dir, tokens=tokens)
        # Fold LoRA adapters into native nn.Linear so Moshi's LMGen streaming accepts them with zero overhead.
        lm.transformer = PeftModel.from_pretrained(lm.transformer, str(checkpoint_dir)).merge_and_unload()
        lm.eval()
        self.lm = lm
        self._lm_gen: Any | None = None
        self._streaming_ctx: Any | None = None
        self._pending_forced_text_token: int | None = None

    def reset(self) -> None:
        """Initialize or reset Moshi's autoregressive LMGen streaming state."""
        from moshi.models.lm import LMGen

        if self._streaming_ctx is not None:
            self._streaming_ctx.__exit__(None, None, None)
            self._streaming_ctx = None
        self._pending_forced_text_token = None

        # Moshi's own text pad, so the cache sees exactly what an unforced silent frame looks like.
        moshi_pad_id = int(getattr(self.lm, "existing_text_padding_id", self.tokens.epad_id))
        marker_ids = (self.tokens.result_start_id, self.tokens.result_end_id)

        def _on_text_hook(text_token: Any) -> None:
            if self._pending_forced_text_token is not None:
                text_token.fill_(int(self._pending_forced_text_token))
                return
            is_marker = (text_token == marker_ids[0]) | (text_token == marker_ids[1])
            text_token.masked_fill_(is_marker, moshi_pad_id)

        self._lm_gen = LMGen(
            self.lm,
            temp=0.7,
            temp_text=0.5,
            top_k=50,
            top_k_text=25,
            on_text_hook=_on_text_hook,
        )
        self._streaming_ctx = self._lm_gen.streaming(batch_size=1)
        self._streaming_ctx.__enter__()

    def close(self) -> None:
        if self._streaming_ctx is not None:
            self._streaming_ctx.__exit__(None, None, None)
            self._streaming_ctx = None
        self._lm_gen = None

    def step(
        self,
        frame_idx: int,
        user_audio_frame: np.ndarray,
        forced_text_token: int | None = None,
    ) -> FrameOutput:
        """Run one autoregressive 80 ms frame through Moshi LMGen.

        When `forced_text_token` is supplied (inline <RESULT_START>..<RESULT_END>
        injection), forces the inner-monologue text token in the LMGen cache so
        subsequent frames condition directly on the injected result.
        """
        del frame_idx
        if self._lm_gen is None:
            self.reset()
        torch = self._torch
        user_t = (
            torch.from_numpy(np.asarray(user_audio_frame, dtype=np.int64))
            .view(1, -1, 1)
            .to(self.device)
        )
        with torch.no_grad():
            with torch.amp.autocast(
                "cuda", dtype=torch.bfloat16, enabled=(self.device == "cuda")
            ):
                self._pending_forced_text_token = forced_text_token
                try:
                    tokens_out = self._lm_gen.step(user_t)
                finally:
                    self._pending_forced_text_token = None

        if tokens_out is None:
            return FrameOutput(
                text_token=forced_text_token if forced_text_token is not None else self.tokens.pad_id,
                audio_codes=np.zeros(AUDIO_CODEBOOKS, dtype=np.int32),
            )
        arr = tokens_out[0, :, 0].detach().cpu().numpy().astype(np.int32)
        emitted_text = forced_text_token if forced_text_token is not None else int(arr[0])
        audio_codes = arr[1 : 1 + AUDIO_CODEBOOKS]
        return FrameOutput(text_token=emitted_text, audio_codes=audio_codes)

    def predict_episode(
        self,
        sample: TrackSample,
        tokenizer: TextTokenizer | None = None,
    ) -> EpisodePrediction:
        """Run teacher-forced evaluation pass over a full 4-track shard."""
        torch = self._torch
        tok = tokenizer or HashWordTokenizer(tokens=self.tokens)

        text_tgt = torch.from_numpy(sample.agent_text_tokens).unsqueeze(0).to(self.device)
        user_codes = torch.from_numpy(sample.user_audio_codes).unsqueeze(0).to(self.device)
        agent_codes = torch.from_numpy(sample.agent_audio_codes).unsqueeze(0).to(self.device)
        codes = torch.cat([text_tgt.unsqueeze(1), agent_codes, user_codes], dim=1)

        with torch.no_grad():
            with torch.amp.autocast(
                "cuda", dtype=torch.bfloat16, enabled=(self.device == "cuda")
            ):
                out = self.lm(codes)
            text_logits = out.text_logits
            if text_logits.ndim == 4 and text_logits.shape[1] == 1:
                text_logits = text_logits.squeeze(1)
            safe_tl = torch.nan_to_num(text_logits, nan=-1e9)
            pred_text = safe_tl.argmax(dim=-1)[0].cpu().numpy().astype(np.int32)
            audio_logits = getattr(out, "logits", None)
            if audio_logits is not None:
                safe_al = torch.nan_to_num(audio_logits, nan=-1e9)
                pred_audio = safe_al.argmax(dim=-1)[0].cpu().numpy().astype(np.int32)
            else:
                pred_audio = np.zeros_like(sample.agent_audio_codes)

        # Preserve ground-truth injected spans in the predicted text stream so downstream
        # narration extraction locates post-<RESULT_END> segments consistently.
        pred_text = np.where(sample.system_event_mask, sample.agent_text_tokens, pred_text)
        self_marker = ~sample.system_event_mask & np.isin(
            pred_text, (self.tokens.result_start_id, self.tokens.result_end_id)
        )
        pred_text = np.where(self_marker, self.tokens.pad_id, pred_text)
        narrated = extract_narrated_results(pred_text, sample, tok, self.tokens)
        return EpisodePrediction(
            episode_id=sample.metadata.episode_id,
            pred_text_tokens=pred_text,
            pred_audio_codes=pred_audio,
            narrated_results=narrated,
        )


def extract_narrated_results(
    pred_text: np.ndarray,
    sample: TrackSample,
    tokenizer: TextTokenizer,
    tokens: ControlTokens = DEFAULT_TOKENS,
) -> list[str]:
    """Extract and decode spoken narration spans immediately after each <RESULT_END>."""
    narrated: list[str] = []
    t_len = int(pred_text.shape[0])
    spans = sample.metadata.result_spans
    for idx, span in enumerate(spans):
        start = span.end_frame
        next_limit = spans[idx + 1].start_frame if idx + 1 < len(spans) else t_len
        window: list[int] = []
        for f in range(start, min(next_limit, t_len)):
            tid = int(pred_text[f])
            if tid in (tokens.handoff_id, tokens.cancel_id, tokens.result_start_id):
                break
            if tid not in (tokens.pad_id, tokens.epad_id):
                window.append(tid)
        narrated.append(tokenizer.decode(window))
    return narrated


@dataclass
class SessionTrace:
    """Recorded 12.5 Hz outputs and routing events from a VoiceRouterSession run."""

    emitted_text_tokens: list[int] = field(default_factory=list)
    emitted_audio_codes: list[np.ndarray] = field(default_factory=list)
    handoff_frames: list[int] = field(default_factory=list)
    cancel_frames: list[int] = field(default_factory=list)
    injected_frames: list[tuple[int, int]] = field(default_factory=list)
    completed_summaries: list[tuple[int, str]] = field(default_factory=list)


class VoiceRouterSession:
    """Frame-synchronous 12.5 Hz runtime connecting model, injector, and async orchestrator."""

    def __init__(
        self,
        model: FrameStepModel,
        orchestrator: MockAsyncOrchestrator | None = None,
        injector: SystemEventInjector | None = None,
        tokenizer: TextTokenizer | None = None,
        tokens: ControlTokens = DEFAULT_TOKENS,
        clause_pause_frames: int = 3,
        handoff_debounce_frames: int = HANDOFF_DEBOUNCE_FRAMES,
        cancel_debounce_frames: int = CANCEL_DEBOUNCE_FRAMES,
    ) -> None:
        self.tokens = tokens
        self.model = model
        self.injector = injector or create_injector(InjectionMode.INLINE_FORCE_DECODE, tokens)
        self.orchestrator = orchestrator or MockAsyncOrchestrator(
            injector=self.injector,
            tokens=tokens,
            tokenizer=tokenizer,
        )
        self.clause_pause_frames = clause_pause_frames
        self.handoff_debounce_frames = handoff_debounce_frames
        self.cancel_debounce_frames = cancel_debounce_frames
        self._frames_since_spoken_word = clause_pause_frames
        self._in_injected_span = False
        self._last_handoff_frame = -10_000
        self._last_cancel_frame = -10_000

    def _is_in_active_clause(self) -> bool:
        return self._frames_since_spoken_word < self.clause_pause_frames

    def run_stream(
        self,
        user_audio_codes: np.ndarray,
        default_command: str = "Run async task",
        default_result: str = "All checks passed with zero errors.",
        result_delay_frames: int = 6,
    ) -> SessionTrace:
        """Step frame-by-frame over [K, T] user Mimi codes."""
        self.model.reset()
        self._frames_since_spoken_word = self.clause_pause_frames
        self._in_injected_span = False
        self._last_handoff_frame = -10_000
        self._last_cancel_frame = -10_000

        trace = SessionTrace()
        num_frames = int(user_audio_codes.shape[1]) if user_audio_codes.ndim == 2 else 0
        for frame_idx in range(num_frames):
            in_clause = self._is_in_active_clause()
            forced_tok = self.orchestrator.step(frame_idx=frame_idx, in_active_clause=in_clause)
            if forced_tok is not None:
                trace.injected_frames.append((frame_idx, forced_tok))
                if forced_tok == self.tokens.result_start_id:
                    self._in_injected_span = True
                elif forced_tok == self.tokens.result_end_id:
                    self._in_injected_span = False

            u_frame = (
                user_audio_codes[:, frame_idx]
                if user_audio_codes.shape[0] > 0
                else np.zeros(AUDIO_CODEBOOKS, dtype=np.int32)
            )
            out = self.model.step(frame_idx, u_frame, forced_text_token=forced_tok)
            out = FrameOutput(
                text_token=suppress_unforced_result_markers(
                    out.text_token, forced_tok, self.tokens.pad_id, self.tokens
                ),
                audio_codes=out.audio_codes,
            )
            trace.emitted_text_tokens.append(out.text_token)
            trace.emitted_audio_codes.append(out.audio_codes)

            if forced_tok is None:
                if out.text_token == self.tokens.handoff_id:
                    if frame_idx - self._last_handoff_frame >= self.handoff_debounce_frames:
                        self._last_handoff_frame = frame_idx
                        trace.handoff_frames.append(frame_idx)
                        self.orchestrator.on_handoff(
                            frame_idx=frame_idx,
                            command=default_command,
                            raw_result=default_result,
                            delay_frames=result_delay_frames,
                        )
                elif out.text_token == self.tokens.cancel_id:
                    if frame_idx - self._last_cancel_frame >= self.cancel_debounce_frames:
                        self._last_cancel_frame = frame_idx
                        trace.cancel_frames.append(frame_idx)
                        self.orchestrator.on_cancel()
                    self._frames_since_spoken_word = self.clause_pause_frames
                elif out.text_token not in (self.tokens.pad_id, self.tokens.epad_id):
                    self._frames_since_spoken_word = 0
                else:
                    self._frames_since_spoken_word += 1

        trace.completed_summaries = list(self.orchestrator.completed_summaries)
        return trace
