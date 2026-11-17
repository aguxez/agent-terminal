#!/usr/bin/env bash
# The stack a recorded voice session talks to: its own herdr session, its own
# host and a redil-voice that records. Nothing here touches session `pi`, the
# live host (7461/7462) or the deployed redil-voice (7463).
#
#   scripts/voice-lab.sh up       start herdr `at-voice-lab`, a host on 27461/27462
#                                 and redil-voice on 27463 with --capture-dir
#   scripts/voice-lab.sh status   what is running, and the recordings on disk
#   scripts/voice-lab.sh down     stop all three
#
# Recordings go to $REDIL_VOICE_CAPTURES (default
# ~/.local/share/redil-voice/captures), outside the repository.
# `scripts/voice_lab.py purge` deletes them.
set -euo pipefail

repo=$(cd "$(dirname "$0")/.." && pwd)
session=at-voice-lab
run=${XDG_RUNTIME_DIR:-/tmp}/$session
data=${XDG_DATA_HOME:-$HOME/.local/share}/redil-voice
captures=${REDIL_VOICE_CAPTURES:-$data/captures}
fleet=$data/lab-fleet
gateway_port=27461
pair_port=27462
audio_port=27463
bin=${VOICE_LAB_BIN:-$repo/target/release}

herdr_lab() { herdr --session "$session" "$@"; }

alive() { [[ -f "$run/$1.pid" ]] && kill -0 "$(cat "$run/$1.pid")" 2>/dev/null; }

listening() { ss -ltn 2>/dev/null | grep -q "127.0.0.1:$1\b"; }

wait_for() {
  local what=$1
  shift
  for _ in $(seq 1 100); do
    if "$@"; then return 0; fi
    sleep 0.2
  done
  echo "$what did not come up; see $run/*.log" >&2
  return 1
}

start() {
  local name=$1
  shift
  if alive "$name"; then
    echo "$name already runs (pid $(cat "$run/$name.pid"))"
    return
  fi
  setsid nohup "$@" >"$run/$name.log" 2>&1 </dev/null &
  echo $! >"$run/$name.pid"
  echo "$name started (pid $!)"
}

stop() {
  local name=$1
  if alive "$name"; then
    kill "$(cat "$run/$name.pid")" 2>/dev/null || true
    echo "$name stopped"
  fi
  rm -f "$run/$name.pid"
}

herdr_up() { herdr_lab status 2>/dev/null | grep -q "status: running"; }

up() {
  for binary in redil-voice agent-terminal-host; do
    [[ -x "$bin/$binary" ]] || { echo "$bin/$binary is missing: cargo build --release -p redil-voice -p agent-terminal-host" >&2; exit 1; }
  done
  for port in $gateway_port $pair_port $audio_port; do
    if listening "$port" && ! alive host && ! alive voice; then
      echo "port $port is taken by something else" >&2
      exit 1
    fi
  done
  mkdir -p "$run" "$fleet/notes" "$fleet/lab"
  chmod 700 "$run"

  if ! herdr_up; then
    setsid nohup herdr --session "$session" server >"$run/herdr.log" 2>&1 </dev/null &
    wait_for herdr herdr_up
    echo "herdr session $session started"
  else
    echo "herdr session $session already runs"
  fi
  # herdr restores a session's workspaces when it starts again: a second
  # `notes` makes the conductor ask which one, in every recording.
  for label in notes lab; do
    if ! herdr_lab workspace list | grep -q "\"label\":\"$label\""; then
      herdr_lab workspace create --cwd "$fleet/$label" --label "$label" --no-focus >/dev/null
      echo "workspace $label created"
    fi
  done

  # Nothing pairs with this host in a recording session: Miguel's phone stays
  # paired with the real one and only its audio comes here. An emulator test
  # pairs through VOICE_LAB_PAIR_URL (http://10.0.2.2:27462/pair); the default
  # pairing URL is the real host's and must never be minted here.
  AT_DEVICE_NAME_PREFIX=at-dev- start host "$bin/agent-terminal-host" serve \
    --session "$session" --host-name voice-lab \
    --gateway-port $gateway_port --pair-port $pair_port \
    --mint-socket "$run/pair.sock" --device-name-prefix at-dev- \
    --pair-url "${VOICE_LAB_PAIR_URL:-http://127.0.0.1:$pair_port/pair}"
  wait_for "the host" listening $gateway_port

  # The deployed unit's flags, plus the recording folder and the lab's ports.
  start voice "$bin/redil-voice" serve \
    --gateway 127.0.0.1:$gateway_port --audio-port $audio_port \
    --session-dir "$run/voice" --capture-dir "$captures" \
    --brain claude --claude "$HOME/.local/bin/claude" --effort low
  wait_for "redil-voice" listening $audio_port
  echo "recording host ready on 127.0.0.1:$audio_port; recordings in $captures"
}

down() {
  stop voice
  stop host
  if herdr_up; then
    herdr_lab server stop >/dev/null 2>&1 || true
    echo "herdr session $session stopped"
  fi
}

status() {
  for name in host voice; do
    if alive "$name"; then echo "$name: running (pid $(cat "$run/$name.pid"))"; else echo "$name: stopped"; fi
  done
  if herdr_up; then echo "herdr $session: running"; else echo "herdr $session: stopped"; fi
  if [[ -d "$captures" ]]; then
    echo "recordings in $captures:"
    for dir in "$captures"/cap-*; do
      [[ -d "$dir" ]] || continue
      printf '  %s  %s segments  phone: %s\n' "$(basename "$dir")" "$(find "$dir/segments" -name '*.wav' | wc -l)" "$(ls "$dir/phone" 2>/dev/null | tr '\n' ' ')"
    done
  fi
}

case "${1:-}" in
  up) up ;;
  down) down ;;
  status) status ;;
  *)
    echo "usage: $0 up|down|status" >&2
    exit 2
    ;;
esac
