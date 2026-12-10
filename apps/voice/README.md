# Full-Duplex Voice Router Prototype (`apps/voice`)

Lightweight full-duplex speech front-end and intent router built around **Kyutai Moshi** (12.5 Hz / 80 ms frame rate) and **Mimi** (frozen RVQ audio codec), decoupled from an asynchronous text orchestrator.

## Layout

- `configs/moshi_lora_48gb.yaml`: Default BF16 LoRA + gradient checkpointing config sized for 1× L40S (48 GB) or A100 (80 GB).
- `src/voice_router/schema.py`: 12.5 Hz frame-aligned 4-track schema, single-token control vocabulary (`<HANDOFF>`, `<CANCEL>`, `<RESULT_START>`, `<RESULT_END>`), and `.npz`/`.safetensors` shard I/O.
- `src/voice_router/data/`:
  - `synthesize.py`: 4-track synthetic dev-routing episode generator (commands, thinking-out-loud, mid-sentence aborts, hard negatives, mid-clause `<RESULT>`, queued back-to-back results, replay mix).
  - `tokenizer.py`: Pluggable `TextTokenizer` (`hash` fallback for CPU smoke; `spm` for Moshi's 32k SentencePiece model).
  - `tts.py`: Pluggable `SpeechSynthesizer` (`placeholder` formants for CPU smoke; cached `edge-tts` neural voices for GPU runs).
  - `augment.py`: Audio augmentations (room reverb, mic noise, gain jitter, light acoustic echo bleed) applied before Mimi encoding.
  - `encode_mimi.py`: Frozen Mimi encoder (uses real `moshi` Mimi when installed, deterministic stub codec for CPU smoke tests).
  - `validate.py`: Frame-alignment validator and ASCII timeline visualizer.
- `src/voice_router/train/`:
  - `loss.py`: Masked cross-entropy (zero loss on `user_audio_codes` and injected `<RESULT>` spans) with control-token upweighting.
  - `vocab.py`: Control-token vocabulary extension for Moshi's `text_emb` and `text_linear` (freezes base 32k rows, persists `control_tokens.pt`).
  - `injection.py`: `SystemEventInjector` interface (`InlineForceDecodeInjector` default; `ResidualStreamInjector` extension point).
  - `dataset.py`: Shard loader with deterministic `train`/`val` split and configurable general-conversation replay mix (default 25%).
  - `train_lora.py`: Temporal Transformer BF16 LoRA trainer (Mimi + Depth Transformer frozen) with warmup/cosine LR schedule, periodic validation & checkpointing, gradient checkpointing, and dry-run mode.
- `src/voice_router/runtime/`:
  - `session.py`: 12.5 Hz frame-synchronous `VoiceRouterSession` coupling `FrameStepModel` (`MoshiCheckpointModel` with `LMGen` autoregressive stepping or `OracleStepModel`), `SystemEventInjector`, and async orchestrator.
  - `demo.py`: Playable 24 kHz stereo WAV (Left = user mic, Right = agent voice) + JSON event-timeline exporter (`stub` or frozen `mimi` decoder).
- `src/voice_router/eval/`:
  - `metrics.py`: Handoff P/R/F1, cancel P/R/F1, handoff latency p50/p95, barge-in abort speed & false-barge-in rate, `<RESULT>` WER & clause-boundary integrity, per-scenario breakdowns, failure-case diagnostics, and voice regression comparison.
  - `mock_orchestrator.py`: Speech-normalizing async orchestrator mock with result queuing/coalescing.
  - `run_eval.py`: Offline evaluation CLI (`oracle`, `runtime-smoke`, and `checkpoint` modes with `--split all|train|val`, `--summary`, and `--out` JSON report).
- `colab_train.ipynb`: Thin Google Colab Pro (A100) notebook wrapper invoking the same CLI scripts.

## Quickstart (Local CPU Smoke Test)

```bash
cd apps/voice
PYTHONPATH=src python3 -m unittest discover -s tests -v

# Generate synthetic 4-track episodes + encode with stub codec + validate alignment
PYTHONPATH=src python3 -m voice_router.data.synthesize --out /tmp/vr-data --episodes 24 --seed 7
PYTHONPATH=src python3 -m voice_router.data.encode_mimi --in /tmp/vr-data --out /tmp/vr-shards --codec stub
PYTHONPATH=src python3 -m voice_router.data.validate --shards /tmp/vr-shards --visualize 2

# Dry-run training loop (verifies loss masking, weighting, replay mix without GPU)
PYTHONPATH=src python3 -m voice_router.train.train_lora --shards /tmp/vr-shards --config configs/moshi_lora_48gb.yaml --dry-run

# Offline eval + mock orchestrator end-to-end check
PYTHONPATH=src python3 -m voice_router.eval.run_eval --shards /tmp/vr-shards --mode oracle
```

## RunPod (1× L40S 48 GB or A100 80 GB)

```bash
pip install -e ".[train,tts]"
python -m voice_router.data.synthesize --out ./work/raw --episodes 1000 --tts edge --tts-cache ./work/tts-cache --tokenizer spm
python -m voice_router.data.encode_mimi --in ./work/raw --out ./work/shards --codec mimi --device cuda
python -m voice_router.train.train_lora --shards ./work/shards --config configs/moshi_lora_48gb.yaml --out ./work/ckpt
python -m voice_router.eval.run_eval --shards ./work/shards --mode checkpoint --checkpoint ./work/ckpt --tokenizer spm --split val --summary --out ./work/eval.json
python -m voice_router.runtime.demo --shards ./work/shards --out ./work/demo --mode checkpoint --checkpoint ./work/ckpt --codec mimi --tokenizer spm --limit 3
```

## Google Colab (Pro / Pro+ A100)

Open `colab_train.ipynb` in Colab, select an A100 runtime, and run the cells. The notebook delegates directly to the CLI modules above.
