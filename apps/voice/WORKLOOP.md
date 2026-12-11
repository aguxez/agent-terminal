# Voice Router Training & Testing Workloop (`apps/voice`)

Rules distilled from live Colab A100 Run 1 and Phase 3 unseen-seed evaluation so every iteration stays fast, reproducible, and verifiable.

## 1. Local CPU Gate (Before Touching a GPU)

Every code or config change must pass locally on CPU before renting or allocating GPU time:

1. `PYTHONPATH=src python3 -m unittest discover -s tests -v` — all tests pass.
2. End-to-end CPU smoke (`synthesize --tts placeholder --tokenizer hash` → `encode_mimi --codec stub` → `validate` → `train_lora --dry-run` → `run_eval --mode oracle --split val --summary` → `runtime.demo --mode oracle --codec stub`).
3. Repo gates: `scripts/check-source.sh` and `scripts/check-docs.sh`.

## 2. Live GPU Preflight (Before Any Long Training Run)

When changing model architecture, Moshi version, LoRA targets, or loss logic:

1. Run a **1-step forward + backward check** on 1 real Mimi shard before starting a multi-hundred-step run. Confirm finite `text_loss`, finite `audio_loss`, and peak VRAM.
2. Always set `NO_TORCH_COMPILE=1` on Colab/torch 2.9+ with Moshi 0.2.x to avoid TorchDynamo failures inside `StreamingTransformer`.
3. On Colab, uninstall unused `torchvision` after `pip install -e ".[train,tts]"` and restart the kernel if `torch` was upgraded.
4. Target Moshi's real `StreamingTransformer` Linear leaves (`.*(self_attn\.(in_projs|out_projs)\.0|gating\.(linear_in|linear_out))$`) and extend `text_emb` and `depformer_text_emb` to `text_card + 1` (`32005`) while extending `text_linear` to `text_card` (`32004`).

## 3. Data & Synthesis Rules

1. Always pass `--tts-cache` when running `--tts edge` so cached 24 kHz WAVs survive transient rate-limit retries (close code `1006`).
2. `EdgeTtsSynthesizer` trims each clip's leading and trailing silence (`trim_silence`, 40 ms margin) before it is placed, so `user_intent_end_frames` and `<HANDOFF>` labels sit where the speech ends, not up to a second later. The TTS cache keeps the untrimmed clip. Shards made before this change carry late labels: regenerate them, and don't compare their scores with shards made after.
3. Keep training and evaluation seeds strictly disjoint:
   - Training + in-run validation: `--seed 42` (`--split train` / `--split val`).
   - Out-of-sample benchmark: `--seed 99` (never used in training).
4. `ControlTokens.pad_id` is Moshi's text pad (`3`) and `epad_id` its end-of-pad (`0`, the frame before a word), as `LMModel.existing_text_padding_id` and `existing_text_end_padding_id` say. Run 1 had them swapped, so its silences trained toward "a word starts next".
5. Always pass `--tokenizer spm` everywhere on GPU (synthesis, eval, and `runtime.demo` / `MockAsyncOrchestrator`) so injected `<RESULT>` tokens match Moshi's SentencePiece vocabulary.

## 4. Evaluation & Promotion Gates (Before Starting Run N+1)

Every checkpoint is judged on **both** teacher-forced metrics (`run_eval --mode checkpoint --summary`) and autoregressive `LMGen` streaming demos (`runtime.demo --mode checkpoint --codec mimi`):

1. **Per-scenario table:** check `H-FP` and `FalseBarge` specifically on `hard_negative`, `thinking_out_loud`, and `replay_chat` (target: `0.0%` false barge-in, `< 2%` false handoff on non-commands).
2. **Debounce parity:** runtime (`VoiceRouterSession`) and offline eval (`evaluate_predictions`) share the same `<HANDOFF>` and `<CANCEL>` refractory debounce (`HANDOFF_DEBOUNCE_FRAMES` and `CANCEL_DEBOUNCE_FRAMES`, `12` frames ≈ 960 ms each), so a burst of cancels aborts one worker once.
3. **Autoregressive narration check:** inspect `*.trace.json` and listen to `*.stereo.wav` (Left = user mic, Right = agent voice) for at least `command`, `mid_clause_result`, `barge_in_abort`, and `hard_negative`. Verify `<RESULT_START>..<RESULT_END>` decodes as clean English and triggers coherent narration.
4. **Inference packaging & force-decode:** `MoshiCheckpointModel` calls `.merge_and_unload()` so `LMGen` sees native `nn.Linear` layers with zero adapter overhead, and injects `<RESULT>` tokens via `LMGen(..., on_text_hook=...)` so both the Depth Transformer and the ring-buffer cache receive the forced token cleanly. Only the injector opens or closes a result span: the same hook turns a `<RESULT_START>`/`<RESULT_END>` the model samples on its own into Moshi's text pad, and the session and teacher-forced eval drop them too.

## 5. Cloud VM Hygiene (Colab CLI / RunPod)

1. Use **Colab L4 (24 GB)** for eval and `LMGen` demo runs (allocates in seconds and uses fewer compute units); reserve **A100 (80 GB)** for training runs.
2. Upload archives larger than ~30 MB to Colab in `20 MB` chunks (`split -b 20M`) to avoid the 30 s `colab upload` write timeout.
3. Save every run's `adapter_model.safetensors`, `adapter_config.json`, `control_tokens.pt`, `metrics.jsonl`, `train_config.json`, `eval*.json`, and demo WAVs/traces under `~/.local/share/redil-voice/runs/<run-id>/` (outside git).
4. Always terminate the VM (`colab stop -s <name>` or `runpodctl pod remove`) immediately after downloading artifacts.
