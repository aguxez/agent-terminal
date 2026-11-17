#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.10"
# dependencies = ["numpy", "onnxruntime", "faster-whisper"]
# ///
"""Reads the recordings of armed voice sessions and takes the numbers.

    scripts/voice_lab.py list
    scripts/voice_lab.py label <session> --condition indoor|outdoor|wired|bluetooth
        --day N --script said.txt [--holdout]
    scripts/voice_lab.py check <session>      is the recording whole and trustworthy
    scripts/voice_lab.py align <session>      where each sentence Miguel wrote is in the audio
    scripts/voice_lab.py score [--final]      the baseline numbers, over every labelled day
    scripts/voice_lab.py purge <session>|--all

Recordings live in $REDIL_VOICE_CAPTURES (default
~/.local/share/redil-voice/captures), outside the repository; `purge` is the
only thing that deletes them. A recording labelled `--holdout` is not read by
any command unless `--final` is passed: it is scored once, at the end.

`docs/exec-plans/active/voice-loss.md` says what each number means and what
the recordings are for.
"""
import argparse
import difflib
import json
import os
import shutil
import subprocess
import sys
import unicodedata
import wave
from pathlib import Path

import numpy as np

REPO = Path(__file__).resolve().parent.parent
CAPTURES = Path(os.environ.get("REDIL_VOICE_CAPTURES") or Path(os.environ.get("XDG_DATA_HOME") or Path.home() / ".local/share") / "redil-voice/captures")
SILERO = REPO / "app/assets/models/silero_vad.onnx"
EARS = Path(os.environ.get("REDIL_VOICE_BIN") or REPO / "target/release/redil-voice")
RATE = 16000
BLOCK = 320
CONDITIONS = ["indoor", "outdoor", "wired", "bluetooth"]

# The phone's detector, as `SileroDetector.load` configures it.
VAD_THRESHOLD = 0.5
VAD_MIN_SILENCE = 0.6
VAD_MIN_SPEECH = 0.2
VAD_WINDOW = 512

# The stronger recogniser every clip is also read by.
STRONG = os.environ.get("VOICE_LAB_STRONG", "large-v3")

# A sentence and a segment are the same speech when they share this much time.
OVERLAP_SECONDS = 0.2

ASKING_TOOLS = ("terminate", "stop", "close_workspace", "answer")


def die(message):
    sys.exit(f"voice_lab: {message}")


def jsonl(path):
    if not path.exists():
        return []
    with open(path, encoding="utf-8") as lines:
        return [json.loads(line) for line in lines if line.strip()]


def pcm(path):
    if not path.exists():
        return np.zeros(0, dtype=np.int16)
    return np.fromfile(path, dtype="<i2")


def wav_samples(path):
    with wave.open(str(path), "rb") as w:
        return np.frombuffer(w.readframes(w.getnframes()), dtype="<i2")


def write_wav(path, samples):
    with wave.open(str(path), "wb") as w:
        w.setnchannels(1)
        w.setsampwidth(2)
        w.setframerate(RATE)
        w.writeframes(np.asarray(samples, dtype="<i2").tobytes())


class Recording:
    """One session's folder. Reading a held-out one needs `final`."""

    def __init__(self, session, final=False):
        self.dir = CAPTURES / session
        if not self.dir.is_dir():
            die(f"no recording named {session} in {CAPTURES}")
        self.session = session
        label = self.dir / "label.json"
        self.label = json.loads(label.read_text(encoding="utf-8")) if label.exists() else None
        if self.label and self.label.get("holdout") and not final:
            die(f"{session} is held out; it is read once, with --final")
        self.host = jsonl(self.dir / "host.jsonl")
        self.phone = jsonl(self.dir / "phone/phone.jsonl")

    @property
    def mic(self):
        return pcm(self.dir / "phone/mic.pcm")

    @property
    def raw(self):
        return pcm(self.dir / "phone/raw.pcm")

    def events(self, source, kind):
        return [event for event in source if event.get("k") == kind]

    def phone_segments(self):
        """Each segment the phone sent, in samples of mic.pcm: (start, end, start event)."""
        out = []
        feed = None
        start = None
        for event in self.phone:
            kind = event.get("k")
            if kind == "feed":
                feed = event["mic"]
            elif kind == "segment_start" and feed is not None:
                start = event
            elif kind == "segment_end" and start is not None and feed is not None:
                out.append((feed + start["block"] * BLOCK, feed + event["block"] * BLOCK, start))
                start = None
            elif kind == "reset":
                start = None
        return out

    def host_segments(self):
        """Each segment the host transcribed: (number, text, seconds)."""
        return [(event["segment"], event["text"], event["seconds"]) for event in self.events(self.host, "stt") if event.get("segment")]

    def alignment(self):
        path = self.dir / "align.json"
        return json.loads(path.read_text(encoding="utf-8")) if path.exists() else None


def sessions(final=False):
    """Every labelled recording a command may read, oldest first."""
    out = []
    for path in sorted(CAPTURES.glob("cap-*")):
        label = path / "label.json"
        if not label.exists():
            continue
        if json.loads(label.read_text(encoding="utf-8")).get("holdout") and not final:
            continue
        out.append(Recording(path.name, final=final))
    return out


def words(text):
    """Lower-cased words without punctuation or accents: Parakeet writes `si` for `sí`."""
    plain = "".join(c for c in unicodedata.normalize("NFD", text.lower()) if unicodedata.category(c) != "Mn")
    return "".join(c if c.isalnum() else " " for c in plain).split()


def word_errors(reference, hypothesis):
    """Edits to turn the hypothesis into the reference, by words."""
    ref, hyp = words(reference), words(hypothesis)
    row = list(range(len(hyp) + 1))
    for i, r in enumerate(ref, 1):
        last, row[0] = row[0], i
        for j, h in enumerate(hyp, 1):
            last, row[j] = row[j], min(row[j] + 1, row[j - 1] + 1, last + (r != h))
    return row[-1], len(ref)


def detector(samples):
    """The phone's detector over one fed stream: the app's Silero model in
    512-sample windows with sherpa-onnx's hysteresis. Returns the probability
    of each window and the windows at which speech turned on and off, counted
    as the app counts them (windows accepted so far)."""
    import onnxruntime

    options = onnxruntime.SessionOptions()
    options.intra_op_num_threads = 1
    model = onnxruntime.InferenceSession(str(SILERO), options, providers=["CPUExecutionProvider"])
    h = np.zeros((2, 1, 64), dtype=np.float32)
    c = np.zeros((2, 1, 64), dtype=np.float32)
    floats = samples.astype(np.float32) / 32768.0
    probabilities = []
    turns = []
    min_silence = int(VAD_MIN_SILENCE * RATE)
    min_speech = int(VAD_MIN_SPEECH * RATE)
    triggered = False
    speech = False
    temp_start = temp_end = 0
    current = 0
    for n in range(len(floats) // VAD_WINDOW):
        window = floats[n * VAD_WINDOW:(n + 1) * VAD_WINDOW][None, :]
        probability, h, c = model.run(None, {"x": window, "h": h, "c": c})
        probability = float(probability[0][0])
        probabilities.append(probability)
        current += VAD_WINDOW
        if probability > VAD_THRESHOLD and temp_end != 0:
            temp_end = 0
        if probability > VAD_THRESHOLD and temp_start == 0:
            temp_start = current
        elif probability > VAD_THRESHOLD and not triggered:
            if current - temp_start >= min_speech:
                triggered = True
        elif probability < VAD_THRESHOLD - 0.15 and not triggered:
            temp_start = 0
        if probability < VAD_THRESHOLD - 0.15 and triggered:
            if temp_end == 0:
                temp_end = current
            if current - temp_end >= min_silence:
                temp_start = temp_end = 0
                triggered = False
        if triggered != speech:
            speech = triggered
            turns.append((n + 1, speech))
    return np.array(probabilities, dtype=np.float32), turns


def cmd_list(args):
    if not CAPTURES.is_dir():
        print(f"no recordings in {CAPTURES}")
        return
    for path in sorted(CAPTURES.glob("cap-*")):
        label = path / "label.json"
        meta = json.loads(label.read_text(encoding="utf-8")) if label.exists() else None
        tag = "unlabelled" if meta is None else f"{meta['condition']} day {meta['day']}" + (" HELD OUT" if meta.get("holdout") else "")
        mic = path / "phone/mic.pcm"
        minutes = mic.stat().st_size / 2 / RATE / 60 if mic.exists() else 0
        print(f"{path.name}  {tag}  {len(list((path / 'segments').glob('*.wav')))} segments  {minutes:.1f} min of mic  phone files: {' '.join(sorted(p.name for p in (path / 'phone').glob('*'))) or 'none yet'}")


def cmd_label(args):
    recording = Recording(args.session, final=True)
    lines = [line.strip() for line in Path(args.script).read_text(encoding="utf-8").splitlines() if line.strip()]
    if not lines:
        die(f"{args.script} has no sentences")
    label = {"condition": args.condition, "day": args.day, "holdout": bool(args.holdout), "script": lines}
    (recording.dir / "label.json").write_text(json.dumps(label, ensure_ascii=False, indent=1) + "\n", encoding="utf-8")
    os.chmod(recording.dir / "label.json", 0o600)
    print(f"{args.session}: {args.condition}, day {args.day}, {len(lines)} sentences" + (", held out" if args.holdout else ""))


def route(info, twin_session):
    """One line per active recording and the speaker, from an `audio` event."""
    lines = []
    for rec in info.get("recordings", []):
        who = "twin" if rec.get("session") == twin_session else "mic"
        device = rec.get("device") or {}
        lines.append(
            f"    {who}: source {rec.get('source')}, device {device.get('name')} ({device.get('product')}), "
            f"device {rec.get('device_rate')} Hz x{rec.get('device_channels')}, client {rec.get('client_rate')} Hz, "
            f"effects {rec.get('effects')}, silenced {rec.get('silenced')}"
        )
    speaker = info.get("speaker") or {}
    routed = speaker.get("routed") or {}
    lines.append(f"    speaker: {routed.get('name')} ({routed.get('product')}), {speaker.get('rate')} Hz, underruns {speaker.get('underruns')}")
    lines.append(f"    mode {info.get('mode')}, sco {info.get('sco_on')}, communication device {(info.get('communication_device') or {}).get('name')}, phone {info.get('model')} (sdk {info.get('sdk')})")
    return lines


def cmd_check(args):
    recording = Recording(args.session, final=args.final)
    mic, raw = recording.mic, recording.raw
    problems = []
    begin = next(iter(recording.events(recording.phone, "begin")), {})
    print(f"{args.session}: build {begin.get('build')}, mic {len(mic) / RATE:.1f} s, twin {len(raw) / RATE:.1f} s, {len(recording.host_segments())} segments transcribed")
    if not len(mic):
        problems.append("no mic.pcm: the phone's files were not uploaded")

    twin = next(iter(recording.events(recording.phone, "raw")), None)
    twin_info = (twin or {}).get("info") or {}
    twin_session = twin_info.get("session") if isinstance(twin_info, dict) else None
    if twin is None:
        print("  twin: not asked for")
    elif not isinstance(twin_info, dict) or not twin_info.get("opened"):
        problems.append(f"the unprocessed twin did not open: {twin.get('error') or twin_info}")
    else:
        print(f"  twin: opened on source {twin_info.get('source')} at {twin_info.get('rate')} Hz, routed to {(twin_info.get('routed') or {}).get('name')}")
        if len(raw) and not np.any(raw):
            problems.append("the twin is all zeros: Android silenced it")
        if len(mic) and len(raw) and abs(len(mic) - len(raw)) > 2 * RATE:
            problems.append(f"the twin and the mic differ by {abs(len(mic) - len(raw)) / RATE:.1f} s")

    for n, event in enumerate(recording.events(recording.phone, "audio")):
        info = event.get("info")
        if not isinstance(info, dict):
            continue
        print(f"  route at {event['t'] / 1000:.1f} s" + (" (changed)" if n else "") + ":")
        print("\n".join(route(info, twin_session)))
        for rec in info.get("recordings", []):
            if rec.get("silenced"):
                problems.append(f"Android silenced the {'twin' if rec.get('session') == twin_session else 'mic'} at {event['t'] / 1000:.1f} s")

    sent = recording.phone_segments()
    heard = [event for event in recording.events(recording.host, "speech_end") if event.get("segment")]
    print(f"  transport: the phone sent {len(sent)} segments, the host filed {len(heard)}")
    stray = sum(event.get("stray", 0) + event.get("corrupt", 0) for event in recording.events(recording.host, "speech_end"))
    if stray:
        problems.append(f"{stray} frames reached the host outside a segment or did not decode")
    if len(sent) != len(heard):
        problems.append("the phone and the host count different segments (a relink splits a recording across two host folders)")
    different = missing = 0
    for (start, end, _), event in zip(sent, heard):
        path = recording.dir / "segments" / f"{event['segment']:04d}.wav"
        if not path.exists():
            missing += 1
            continue
        if not np.array_equal(wav_samples(path), mic[start:end]):
            different += 1
    if missing:
        problems.append(f"{missing} segments reached the host and were never transcribed (the ears fell behind and dropped them)")
    if different:
        problems.append(f"{different} segments differ between what the phone sent and what the host transcribed")
    elif sent and not missing:
        print("  transport: every segment the host transcribed is the phone's samples, bit for bit")

    feeds = recording.events(recording.phone, "feed")
    resets = recording.events(recording.phone, "reset")
    matched = total = 0
    worst = 0
    for n, feed in enumerate(feeds):
        ends = [event["mic"] for event in resets if event["mic"] > feed["mic"]]
        stop = min(ends) if ends else len(mic)
        _, turns = detector(mic[feed["mic"]:stop])
        mine = [window for window, speech in turns if speech]
        theirs = [event["window"] for event in recording.events(recording.phone, "segment_start") if feed["mic"] <= event["mic"] <= stop]
        total += len(theirs)
        for window in theirs:
            near = min(mine, key=lambda w: abs(w - window), default=None)
            if near is not None and abs(near - window) <= 1:
                matched += 1
            if near is not None:
                worst = max(worst, abs(near - window))
    if total:
        print(f"  detector replay: {matched} of {total} speech starts fall on the phone's own window (worst gap {worst} windows)")
        if matched < total:
            problems.append("the detector replayed on devbox does not start speech where the phone's did: its probabilities are not the phone's")
    else:
        print("  detector replay: the phone started no segment in this recording")

    asked, landed = confirmations(recording)
    print(f"  confirmations: {landed} landed of {asked} asked")
    for problem in problems:
        print(f"  PROBLEM: {problem}")
    print("  the recording is whole" if not problems else f"  {len(problems)} problems")


def confirmations(recording):
    """(asked, landed): a request answered `Not done yet` asks; a `confirm` that ran lands."""
    calls = {}
    asked = landed = 0
    for event in recording.host:
        if event.get("k") == "tool":
            calls[(event.get("turn"), event.get("name"))] = event
        if event.get("k") != "tool_result":
            continue
        name = (event.get("name") or "").rsplit("__", 1)[-1]
        if name in ASKING_TOOLS and "Not done yet" in (event.get("output") or ""):
            asked += 1
        if name == "confirm" and not event.get("is_error"):
            landed += 1
    return asked, landed


def strong_words(samples, cache):
    """The stronger recogniser's words over a whole stream, with their times."""
    if cache.exists():
        return json.loads(cache.read_text(encoding="utf-8"))
    from faster_whisper import WhisperModel

    model = WhisperModel(STRONG, device="cpu", compute_type="int8", cpu_threads=6)
    segments, _ = model.transcribe(samples.astype(np.float32) / 32768.0, word_timestamps=True, vad_filter=False, condition_on_previous_text=False, beam_size=5)
    out = [{"w": word.word.strip(), "s": float(word.start), "e": float(word.end)} for segment in segments for word in segment.words]
    cache.write_text(json.dumps(out, ensure_ascii=False) + "\n", encoding="utf-8")
    os.chmod(cache, 0o600)
    return out


def cmd_align(args):
    recording = Recording(args.session, final=args.final)
    if recording.label is None:
        die(f"label {args.session} first: there is no script to align")
    stream = recording.raw if len(recording.raw) and np.any(recording.raw) else recording.mic
    if not len(stream):
        die("no audio to align")
    heard = strong_words(stream, recording.dir / f"strong-{STRONG}.json")
    heard_words = [(part, n) for n, word in enumerate(heard) for part in words(word["w"])]
    script = [(word, line) for line, sentence in enumerate(recording.label["script"]) for word in words(sentence)]
    matcher = difflib.SequenceMatcher(a=[word for word, _ in script], b=[word for word, _ in heard_words], autojunk=False)
    spans = {}
    hits = {}
    for a, b, size in matcher.get_matching_blocks():
        for k in range(size):
            line = script[a + k][1]
            word = heard[heard_words[b + k][1]]
            start, end = spans.get(line, (word["s"], word["e"]))
            spans[line] = (min(start, word["s"]), max(end, word["e"]))
            hits[line] = hits.get(line, 0) + 1
    sentences = []
    for line, sentence in enumerate(recording.label["script"]):
        need = len(words(sentence))
        found = hits.get(line, 0)
        span = spans.get(line) if found * 2 >= need else None
        sentences.append({"line": line + 1, "text": sentence, "start": span[0] if span else None, "end": span[1] if span else None, "matched": found, "words": need})
        where = f"{span[0]:7.2f} to {span[1]:7.2f} s" if span else "  NOT FOUND (set it by hand in align.json)"
        print(f"  {line + 1:2d}. {where}  {found}/{need} words  {sentence}")
    path = recording.dir / "align.json"
    path.write_text(json.dumps({"by": STRONG, "sentences": sentences}, ensure_ascii=False, indent=1) + "\n", encoding="utf-8")
    os.chmod(path, 0o600)
    print(f"written to {path}; listen to any span that looks wrong and correct its start and end there")


def ears(paths):
    """The host's own Parakeet build over wavs: {path: text}."""
    if not paths:
        return {}
    if not EARS.exists():
        die(f"{EARS} is missing: cargo build --release -p redil-voice")
    done = subprocess.run([str(EARS), "transcribe", *map(str, paths)], capture_output=True, text=True, check=False)
    if done.returncode != 0:
        die(f"redil-voice transcribe failed: {done.stderr.strip()[-400:]}")
    return {json.loads(line)["file"]: json.loads(line)["text"] for line in done.stdout.splitlines() if line.startswith("{")}


def score_recording(recording):
    """One session's counts, from what the host lived and from replays of the
    same audio through the host's ears."""
    alignment = recording.alignment()
    if alignment is None:
        die(f"align {recording.session} first")
    sent = recording.phone_segments()
    lived = recording.host_segments()
    spans = [(s["start"], s["end"]) for s in alignment["sentences"]]
    mic = recording.mic

    def sentence_of(start, end):
        best, most = None, OVERLAP_SECONDS
        for n, (a, b) in enumerate(spans):
            if a is None:
                continue
            shared = min(end, b) - max(start, a)
            if shared >= most:
                best, most = n, shared
        return best

    by_sentence = {}
    empty = empty_speech = false_triggers = 0
    for (start, end, _), (_, text, _) in zip(sent, lived):
        line = sentence_of(start / RATE, end / RATE)
        if not text.strip():
            empty += 1
            empty_speech += line is not None
        if line is None:
            false_triggers += 1
        else:
            by_sentence.setdefault(line, []).append(text)

    # The whole sentence with half a second around it, as the detector could
    # have sent it: what the recogniser does when nothing is cut.
    clips = recording.dir / "clips"
    clips.mkdir(exist_ok=True)
    os.chmod(clips, 0o700)
    wide = {}
    for n, (a, b) in enumerate(spans):
        if a is None:
            continue
        path = clips / f"sentence-{n + 1:02d}.wav"
        write_wav(path, mic[max(0, int((a - 0.5) * RATE)):int((b + 0.5) * RATE)])
        wide[n] = path
    replayed = ears(list(wide.values()))

    errors = total = wide_errors = 0
    missing = 0
    for n, sentence in enumerate(alignment["sentences"]):
        if spans[n][0] is None:
            missing += 1
            continue
        e, t = word_errors(sentence["text"], " ".join(by_sentence.get(n, [])))
        errors += e
        total += t
        wide_errors += word_errors(sentence["text"], replayed.get(str(wide[n]), ""))[0]
    asked, landed = confirmations(recording)
    return {
        "segments": len(lived),
        "empty": empty,
        "empty_with_speech": empty_speech,
        "false_triggers": false_triggers,
        "minutes": len(mic) / RATE / 60,
        "word_errors": errors,
        "word_errors_whole_sentence": wide_errors,
        "words": total,
        "sentences_not_found": missing,
        "asked": asked,
        "landed": landed,
    }


def rate(part, whole, unit="%"):
    if not whole:
        return "n/a"
    return f"{100 * part / whole:.0f}% ({part}/{whole})" if unit == "%" else f"{part / whole:.2f} ({part} in {whole:.1f} min)"


def cmd_score(args):
    recordings = sessions(final=args.final)
    if not recordings:
        die("no labelled recordings to score" + ("" if args.final else " (held-out ones need --final)"))
    by_condition = {}
    for recording in recordings:
        counts = score_recording(recording)
        key = (recording.label["day"], bool(recording.label.get("holdout")), recording.label["condition"])
        merged = by_condition.setdefault(key, dict.fromkeys(counts, 0))
        for name, value in counts.items():
            merged[name] += value
    print("day  condition   empty segments   of them speech   WER as lived   WER whole sentence   false triggers/min   confirmations landed")
    totals = {}
    for (day, holdout, condition), c in sorted(by_condition.items()):
        tag = f"{day}{'*' if holdout else ' '}"
        print(
            f"{tag:<4} {condition:<11} {rate(c['empty'], c['segments']):<16} {rate(c['empty_with_speech'], c['empty']):<16} "
            f"{rate(c['word_errors'], c['words']):<14} {rate(c['word_errors_whole_sentence'], c['words']):<20} "
            f"{rate(c['false_triggers'], c['minutes'], '/min'):<20} {rate(c['landed'], c['asked'])}"
        )
        for name, value in c.items():
            totals[name] = totals.get(name, 0) + value
    print(
        f"all  {'':<11} {rate(totals['empty'], totals['segments']):<16} {rate(totals['empty_with_speech'], totals['empty']):<16} "
        f"{rate(totals['word_errors'], totals['words']):<14} {rate(totals['word_errors_whole_sentence'], totals['words']):<20} "
        f"{rate(totals['false_triggers'], totals['minutes'], '/min'):<20} {rate(totals['landed'], totals['asked'])}"
    )
    if totals["sentences_not_found"]:
        print(f"{totals['sentences_not_found']} sentences have no span in align.json and are in no rate above")
    if any(holdout for _, holdout, _ in by_condition):
        print("* held-out day")
    if args.json:
        Path(args.json).write_text(json.dumps({f"{d}/{c}{'/holdout' if h else ''}": v for (d, h, c), v in by_condition.items()}, indent=1) + "\n", encoding="utf-8")


def cmd_purge(args):
    targets = sorted(CAPTURES.glob("cap-*")) if args.all else [CAPTURES / args.session] if args.session else []
    if not targets:
        die("name a recording, or --all")
    for path in targets:
        if not path.is_dir() or path.parent != CAPTURES:
            die(f"{path} is not a recording")
        shutil.rmtree(path)
        print(f"deleted {path.name}")


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    commands = parser.add_subparsers(dest="command", required=True)
    commands.add_parser("list").set_defaults(run=cmd_list)
    label = commands.add_parser("label")
    label.add_argument("session")
    label.add_argument("--condition", required=True, choices=CONDITIONS)
    label.add_argument("--day", required=True, type=int)
    label.add_argument("--script", required=True, help="what Miguel said, one sentence per line, in order")
    label.add_argument("--holdout", action="store_true")
    label.set_defaults(run=cmd_label)
    for name, run in (("check", cmd_check), ("align", cmd_align)):
        command = commands.add_parser(name)
        command.add_argument("session")
        command.add_argument("--final", action="store_true")
        command.set_defaults(run=run)
    score = commands.add_parser("score")
    score.add_argument("--final", action="store_true", help="include the held-out day: once, at the end")
    score.add_argument("--json", help="also write the counts here")
    score.set_defaults(run=cmd_score)
    purge = commands.add_parser("purge")
    purge.add_argument("session", nargs="?")
    purge.add_argument("--all", action="store_true")
    purge.set_defaults(run=cmd_purge)
    args = parser.parse_args()
    args.run(args)


if __name__ == "__main__":
    main()
