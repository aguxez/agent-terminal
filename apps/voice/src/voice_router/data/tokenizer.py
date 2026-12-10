"""Text tokenizers for 12.5 Hz inner-monologue and <RESULT> streams.

Provides a zero-dependency deterministic hash tokenizer for CPU smoke runs and
a SentencePiece wrapper for Moshi's real 32k tokenizer on GPU/RunPod/Colab.
"""

from __future__ import annotations

import hashlib
from pathlib import Path
from typing import Protocol

from voice_router.schema import DEFAULT_TOKENS, ControlTokens


class TextTokenizer(Protocol):
    """Interface shared by hash fallback and Moshi SentencePiece tokenizers."""

    @property
    def vocab_size(self) -> int: ...

    def encode(self, text: str) -> list[int]: ...

    def decode(self, token_ids: list[int]) -> str: ...


def stable_word_token_id(word: str, vocab_size: int = 31_990, offset: int = 10) -> int:
    """Deterministic lightweight tokenizer for offline synthesis when SentencePiece is absent."""
    digest = hashlib.blake2b(word.lower().encode("utf-8"), digest_size=4).digest()
    return offset + (int.from_bytes(digest, "little") % vocab_size)


class HashWordTokenizer:
    """Deterministic word-level tokenizer with in-memory reverse table for decode()."""

    def __init__(
        self,
        tokens: ControlTokens = DEFAULT_TOKENS,
        base_vocab_size: int = 31_990,
        offset: int = 10,
    ) -> None:
        self.tokens = tokens
        self._base_vocab_size = base_vocab_size
        self._offset = offset
        self._special_to_id = tokens.special_str_to_id()
        self._id_to_special = tokens.id_to_special_str()
        self._id_to_word: dict[int, str] = {}

    @property
    def vocab_size(self) -> int:
        return self.tokens.result_end_id + 1

    def encode(self, text: str) -> list[int]:
        out: list[int] = []
        for raw in text.split():
            if raw in self._special_to_id:
                out.append(self._special_to_id[raw])
            else:
                tid = stable_word_token_id(
                    raw, vocab_size=self._base_vocab_size, offset=self._offset
                )
                self._id_to_word.setdefault(tid, raw)
                out.append(tid)
        return out

    def decode(self, token_ids: list[int]) -> str:
        words: list[str] = []
        for tid in token_ids:
            if tid in (self.tokens.pad_id, self.tokens.epad_id):
                continue
            if tid in self._id_to_special:
                words.append(self._id_to_special[tid])
            elif tid in self._id_to_word:
                words.append(self._id_to_word[tid])
            else:
                words.append(f"<tok_{tid}>")
        return " ".join(words)


class SentencePieceTokenizer:
    """Moshi SentencePiece tokenizer with explicit single-token control IDs."""

    def __init__(
        self,
        model_path: Path | None = None,
        hf_repo: str = "kyutai/moshiko-pytorch-bf16",
        spm_filename: str = "tokenizer_spm_32k_3.model",
        tokens: ControlTokens = DEFAULT_TOKENS,
    ) -> None:
        try:
            import sentencepiece as spm
        except ImportError as exc:
            raise RuntimeError(
                "SentencePiece tokenizer requires `pip install -e '.[train]'` (sentencepiece)."
            ) from exc

        resolved = model_path
        if resolved is None:
            try:
                from huggingface_hub import hf_hub_download
            except ImportError as exc:
                raise RuntimeError(
                    "Downloading Moshi's SentencePiece model requires huggingface_hub "
                    "or passing --spm-model <local_path>."
                ) from exc
            resolved = Path(hf_hub_download(hf_repo, spm_filename))

        self.tokens = tokens
        self._special_to_id = tokens.special_str_to_id()
        self._id_to_special = tokens.id_to_special_str()
        self._sp = spm.SentencePieceProcessor()
        self._sp.load(str(resolved))

    @property
    def vocab_size(self) -> int:
        return max(int(self._sp.get_piece_size()), self.tokens.result_end_id + 1)

    def encode(self, text: str) -> list[int]:
        out: list[int] = []
        buf: list[str] = []
        for raw in text.split():
            if raw in self._special_to_id:
                if buf:
                    out.extend(int(x) for x in self._sp.encode(" ".join(buf)))
                    buf.clear()
                out.append(self._special_to_id[raw])
            else:
                buf.append(raw)
        if buf:
            out.extend(int(x) for x in self._sp.encode(" ".join(buf)))
        return out

    def decode(self, token_ids: list[int]) -> str:
        parts: list[str] = []
        piece_buf: list[int] = []
        sp_size = int(self._sp.get_piece_size())

        def _flush() -> None:
            if piece_buf:
                decoded = self._sp.decode(piece_buf).strip()
                if decoded:
                    parts.append(decoded)
                piece_buf.clear()

        for tid in token_ids:
            if tid in (self.tokens.pad_id, self.tokens.epad_id):
                continue
            if tid in self._id_to_special:
                _flush()
                parts.append(self._id_to_special[tid])
            elif 0 <= tid < sp_size:
                piece_buf.append(tid)
        _flush()
        return " ".join(parts)


def create_tokenizer(
    kind: str = "hash",
    spm_model: Path | None = None,
    hf_repo: str = "kyutai/moshiko-pytorch-bf16",
    tokens: ControlTokens = DEFAULT_TOKENS,
) -> TextTokenizer:
    if kind == "hash":
        return HashWordTokenizer(tokens=tokens)
    if kind == "spm":
        return SentencePieceTokenizer(model_path=spm_model, hf_repo=hf_repo, tokens=tokens)
    raise ValueError(f"Unsupported tokenizer kind: {kind!r} (expected 'hash' or 'spm')")
