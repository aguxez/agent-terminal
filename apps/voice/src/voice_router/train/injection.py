"""Pluggable system-event injection strategies for <RESULT> payloads."""

from __future__ import annotations

from collections import deque
from dataclasses import dataclass, field
from typing import Protocol

from voice_router.schema import DEFAULT_TOKENS, ControlTokens, InjectionMode


@dataclass
class FrameStepContext:
    """Per-frame state passed to an event injector during streaming inference."""

    frame_idx: int
    in_active_clause: bool


class SystemEventInjector(Protocol):
    """Interface decoupling <RESULT> injection from the Temporal Transformer loop."""

    mode: InjectionMode

    def enqueue_result(self, token_ids: list[int]) -> None: ...

    def next_forced_text_token(self, ctx: FrameStepContext) -> int | None: ...

    def pending_count(self) -> int: ...


@dataclass
class InlineForceDecodeInjector:
    """Prototype default: force-decode <RESULT_START>..<RESULT_END> into inner monologue.

    Waits for `in_active_clause == False` before starting a queued result so the
    agent finishes its current spoken clause cleanly without mid-word cutoffs.
    """

    tokens: ControlTokens = DEFAULT_TOKENS
    mode: InjectionMode = InjectionMode.INLINE_FORCE_DECODE
    _queue: deque[list[int]] = field(default_factory=deque)
    _active: deque[int] = field(default_factory=deque)

    def enqueue_result(self, token_ids: list[int]) -> None:
        framed = [self.tokens.result_start_id, *token_ids, self.tokens.result_end_id]
        self._queue.append(framed)

    def next_forced_text_token(self, ctx: FrameStepContext) -> int | None:
        if self._active:
            return self._active.popleft()
        if self._queue and not ctx.in_active_clause:
            self._active.extend(self._queue.popleft())
            return self._active.popleft()
        return None

    def pending_count(self) -> int:
        return len(self._queue) + (1 if self._active else 0)


@dataclass
class ResidualStreamInjector:
    """Extension point for a zero-initialized 4th input embedding stream.

    Unlike inline force-decoding, a dedicated residual stream can emit tokens
    immediately even while `in_active_clause` is True; the Temporal Transformer
    learns to finish the clause before narrating.
    """

    tokens: ControlTokens = DEFAULT_TOKENS
    mode: InjectionMode = InjectionMode.RESIDUAL_STREAM
    _queue: deque[int] = field(default_factory=deque)

    def enqueue_result(self, token_ids: list[int]) -> None:
        self._queue.append(self.tokens.result_start_id)
        self._queue.extend(token_ids)
        self._queue.append(self.tokens.result_end_id)

    def next_forced_text_token(self, ctx: FrameStepContext) -> int | None:
        del ctx
        if self._queue:
            return self._queue.popleft()
        return None

    def pending_count(self) -> int:
        return 1 if self._queue else 0


def create_injector(mode: InjectionMode, tokens: ControlTokens = DEFAULT_TOKENS) -> SystemEventInjector:
    if mode == InjectionMode.INLINE_FORCE_DECODE:
        return InlineForceDecodeInjector(tokens=tokens)
    if mode == InjectionMode.RESIDUAL_STREAM:
        return ResidualStreamInjector(tokens=tokens)
    raise ValueError(f"Unsupported injection mode: {mode}")
