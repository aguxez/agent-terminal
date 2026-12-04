#!/usr/bin/env bash
# Downloads the speech models redil-voice serve loads, checks their sha256 and
# unpacks them. Idempotent: a model already unpacked is left alone.
#
#   scripts/voice-models.sh [dir]    (default: $XDG_DATA_HOME/redil-voice/models)
set -euo pipefail

dir=${1:-${XDG_DATA_HOME:-$HOME/.local/share}/redil-voice/models}
base=https://github.com/k2-fsa/sherpa-onnx/releases/download

# release tag, archive name, sha256 (GitHub's release digest, checked again here)
models=(
  "asr-models sherpa-onnx-nemo-parakeet-tdt-0.6b-v3-int8 1495e91b59d7fc53ddca91f3431758ec99f8fa253fdb0e1e851be0f72b14b0f9"
  "tts-models vits-piper-es_ES-davefx-medium a3f6beb54a9cb893279f72978a22f807a4d9fc9c7848157b524d5cc7b7f58b22"
  "tts-models vits-piper-en_GB-cori-medium 49c9a5361bbdd95d7ca9687c4de11e5908481f65e7c7c368960df79949fdac2b"
)

mkdir -p "$dir"
for entry in "${models[@]}"; do
  read -r tag name sha <<<"$entry"
  if [[ -d "$dir/$name" ]]; then
    echo "have $name"
    continue
  fi
  archive="$dir/$name.tar.bz2.part"
  echo "downloading $name"
  curl -fL --retry 3 -o "$archive" "$base/$tag/$name.tar.bz2"
  echo "$sha  $archive" | sha256sum -c --quiet -
  tar -xjf "$archive" -C "$dir"
  rm "$archive"
done

# Pipecat smart-turn-v3.2 (acoustic end-of-turn ONNX, ~8.7 MB)
turn_name="smart-turn-v3.2-cpu.onnx"
turn_sha="2bb026316b14a660486a75b1733cd3fbab8c2fd0314dc9af7be49f8cca967e4f"
if [[ -f "$dir/$turn_name" ]]; then
  echo "have $turn_name"
else
  part="$dir/$turn_name.part"
  echo "downloading $turn_name"
  curl -fL --retry 3 -o "$part" "https://huggingface.co/pipecat-ai/smart-turn-v3/resolve/main/$turn_name"
  echo "$turn_sha  $part" | sha256sum -c --quiet -
  mv "$part" "$dir/$turn_name"
fi
echo "models in $dir"
