"""Mocked async orchestrator: speech normalization, worker scheduling, and coalescing."""

from __future__ import annotations

import re
from dataclasses import dataclass, field

from voice_router.data.synthesize import tokenize_words
from voice_router.data.tokenizer import TextTokenizer
from voice_router.schema import DEFAULT_TOKENS, ControlTokens
from voice_router.train.injection import FrameStepContext, SystemEventInjector

_PATH_RE = re.compile(r"(?:/[\w.\-]+)+")
_HEX_RE = re.compile(r"\b[0-9a-f]{7,40}\b", re.IGNORECASE)
_SPACE_RE = re.compile(r"\s+")


def normalize_for_speech(raw_output: str, max_words: int = 24) -> str:
    """Convert raw developer tool output into short, speakable plain English.

    Strips file paths, hex hashes, and multi-line stack traces before the text
    ever reaches the voice front-end's <RESULT> stream.
    """
    first_line = ""
    for line in raw_output.splitlines():
        stripped = line.strip()
        if stripped and not stripped.startswith(("Traceback", "File ", "at ")):
            first_line = stripped
            break
    if not first_line:
        return "The task finished with no summary output."

    cleaned = _PATH_RE.sub("the workspace", first_line)
    cleaned = _HEX_RE.sub("the latest commit", cleaned)
    cleaned = cleaned.replace("_", " ").replace("::", " ")
    cleaned = _SPACE_RE.sub(" ", cleaned).strip()

    words = cleaned.split()
    if len(words) > max_words:
        words = words[:max_words]
    return " ".join(words)


@dataclass
class PendingJob:
    job_id: int
    command: str
    due_frame: int
    raw_result: str
    cancelled: bool = False


@dataclass
class MockAsyncOrchestrator:
    """Simulates async worker execution and <RESULT> injection at exact 12.5 Hz ticks."""

    injector: SystemEventInjector
    tokens: ControlTokens = DEFAULT_TOKENS
    tokenizer: TextTokenizer | None = None
    _next_id: int = 1
    _jobs: list[PendingJob] = field(default_factory=list)
    completed_summaries: list[tuple[int, str]] = field(default_factory=list)
    cancelled_job_ids: list[int] = field(default_factory=list)

    def on_handoff(
        self,
        frame_idx: int,
        command: str,
        raw_result: str,
        delay_frames: int = 12,
    ) -> int:
        job_id = self._next_id
        self._next_id += 1
        self._jobs.append(
            PendingJob(
                job_id=job_id,
                command=command,
                due_frame=frame_idx + delay_frames,
                raw_result=raw_result,
            )
        )
        return job_id

    def on_cancel(self) -> int | None:
        """Cancel the most recently launched active worker."""
        for job in reversed(self._jobs):
            if not job.cancelled:
                job.cancelled = True
                self.cancelled_job_ids.append(job.job_id)
                return job.job_id
        return None

    def step(self, frame_idx: int, in_active_clause: bool) -> int | None:
        """Advance one 80 ms frame; coalesce any due jobs and return any forced token."""
        due: list[PendingJob] = []
        remaining: list[PendingJob] = []
        for job in self._jobs:
            if job.cancelled:
                continue
            if job.due_frame <= frame_idx:
                due.append(job)
            else:
                remaining.append(job)
        self._jobs = remaining

        if due:
            summaries = [normalize_for_speech(j.raw_result) for j in due]
            combined = " ".join(summaries)
            self.completed_summaries.append((frame_idx, combined))
            encoded = (
                self.tokenizer.encode(combined)
                if self.tokenizer is not None
                else tokenize_words(combined, self.tokens)
            )
            self.injector.enqueue_result(encoded)

        return self.injector.next_forced_text_token(
            FrameStepContext(frame_idx=frame_idx, in_active_clause=in_active_clause)
        )
