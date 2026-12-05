# Voice: where speech is lost between the mic and the turn

Last verified: 2026-11-17

Status: implementing
Owner: orchestrator
Final outcome:

## Objective

- Task: find why about 40% of speech segments reach the host with no words,
  and why closing an agent by voice never confirmed on the morning of
  2026-11-17. Each failure is assigned to one stage before any fix is
  proposed.
- Why: the journal only holds sizes and timings (17 of 42 segments came back
  with 0 chars on 2026-11-17; `terminate` was asked five times between 09:57
  and 09:58 and `confirm` was never called). Sizes cannot say which stage lost
  the words. Raw audio can.
- Non-goals: any fix. The ranked list of fixes is the last deliverable and
  comes after the stage table and the baseline numbers.

Also left from the voice conductor (#72–#84): the 30-minute battery
measurement was never written down, and the link still carries PCM16 rather
than Opus (Android's encoder is API 29, the app's minSdk 26). Measure both
before changing the codec.

## Stages

A failure belongs to the first stage at which the words stop being
recoverable, going downstream:

| Stage | What it covers | A failure belongs here when |
| --- | --- | --- |
| capture | The mic Android routed, its gain, clipping, wind on the capsule, the Bluetooth call link's codec | The unprocessed twin (`raw.pcm`) already lacks the words: the stronger recogniser fails on it too |
| phone audio processing | Android's echo canceller, noise suppression and gain control on the `voiceCommunication` source | The unprocessed twin holds the words and the processed stream (`mic.pcm`) of the same moment does not |
| speech detector | Silero on the phone: threshold 0.5, 0.2 s minimum speech, 0.6 s minimum silence, and the preroll (200 ms when this was written, 500 ms since build c5baac5) | `mic.pcm` holds the words, and the segment sent cuts them, splits them, or is not speech at all |
| transport | Frames from the phone to the host | The segment the host transcribed is not the bytes the phone sent |
| recogniser | Parakeet TDT 0.6B v3 int8 through sherpa-onnx 1.13.8 | The segment holds the words (the stronger recogniser reads them from the same wav) and Parakeet does not |
| turn logic | The joiner, the conductor, the brain and the confirmation gate | The transcript holds the words and the action still does not happen |

## What the journal shows (context, not an assignment)

- 2026-11-17: 42 segments, 17 with 0 chars (40%). The empty ones run from 1.0
  to 11.5 s. 16 segments started as a barge-in (6 empty) and 25 did not (11
  empty), so talking over the answer is not the whole story.
- 09:57 to 09:58: `terminate` asked at 09:57:50. The question was 4.3 s of
  audio. A barge-in arrived 3 s into it, and the segment was 0.9 s and 5
  chars. The same shape twice more (1.1 s and 5 chars, then 1.7 s and 0
  chars). No `confirm` call anywhere in the session. "Sí, confirmo" is 12
  chars.
- A release APK was built from the unmerged `audio-route` branch at 09:48 that
  day. Sessions before and after may be different builds, and that branch
  changes which mic a headset session uses. A recording names its build
  (`build` in `phone.jsonl`).

## Capture mode (built)

Opt-in, on a host started for it.

- Phone: Settings, `// diagnostics`, **Record voice sessions**. While it is
  on, every session goes to port 27463 (`voiceCapturePort`), never 7463, and
  does not start, or go on after a relink, unless that host answers
  `capturing`. It spools to the app's cache and uploads once voice is off (or
  when the link next comes up), then deletes its copy, so nothing extra
  crosses the link while the session is measured. A relink opens a new folder
  on the host; the phone's files go to the first one, and its `host` events
  name the others.
  - `mic.pcm`: every chunk the mic delivered, speech or not (16 kHz PCM16,
    the `voiceCommunication` source with the echo canceller and noise
    suppression on, as in a normal session).
  - `raw.pcm`: a second `AudioRecord` on `UNPROCESSED` (or
    `VOICE_RECOGNITION` where the phone has no unprocessed source), when
    Android opens both. **Unprocessed twin** in Settings turns it off for a
    control session.
  - `phone.jsonl`: events stamped with `t` (ms) and `mic` (samples written so
    far): `feed`/`reset` (where the detector's stream starts), `segment_start`
    and `segment_end` (detector window and 20 ms block indices, preroll,
    whether it was a barge-in), `say_start`, `play_first`, `play` (ms still
    queued, each tick), `say_end`, `flush`, `drained`, `audio` (mode, input
    and output devices, each active recording's source, device, sample rates,
    effects and whether Android silenced it; the speaker's routed device and
    rate), `raw`, `mic_lost`, `link_lost`, `stop`.
- Host: `redil-voice serve --capture-dir <dir>` keeps, per session,
  `host.jsonl` (segment bounds as received, transcripts, turns, tool calls and
  results, sentences spoken), `segments/NNNN.wav` (what the transcriber got,
  bit for bit) and `speaker.pcm` (what was sent to the phone). The deployed
  unit has no such flag.
- The detector's probability per window is not exposed by sherpa-onnx's
  detector on the phone. It is recomputed on devbox by running the app's own
  `silero_vad.onnx` over `mic.pcm` from each `feed` mark in 512-sample
  windows, and checked against the phone's recorded `segment_start` and
  `segment_end` windows. A mismatch means the replay is not the phone's
  detector and its probabilities are not used.
- `scripts/voice-lab.sh up|status|down` runs the stack: herdr session
  `at-voice-lab`, a host on 27461/27462 with `--device-name-prefix at-dev-`
  and the recording `redil-voice` on 27463. Recordings live in
  `~/.local/share/redil-voice/captures`, outside the repository.

## Recording protocol

Per condition (indoors phone mic, outdoors, wired headset, Bluetooth headset):
one armed session, the same 20 sentences with about two seconds between them,
then the yes-phrases, each said once after the conductor's question has
finished and once over its last words. Miguel writes what he said, one line
per sentence, in the order said. Two recording days: day 1 is analysed, day 2
is held out (below).

## Predictions, written before any audio was recorded

Each names what it expects to see and what would prove it wrong. Thresholds
are fixed here so they cannot follow the data.

### Wind (capture)

- Expects: failures concentrate outdoors. In the unprocessed twin, failed
  clips carry at least 15 dB more energy in 50 to 300 Hz than indoor clips,
  gusty rather than steady, with clipping (more than 0.1% of samples at full
  scale) in the worst. Within the outdoor session, low-band energy separates
  failed from passed clips (AUC above 0.7). The stronger recogniser also
  fails on the twin of the worst clips.
- Check by degrading: wind cut from the outdoor session's own silences, mixed
  into clean indoor clips at rising levels, empties Parakeet's transcript at
  about the level measured in the failed outdoor clips.
- Wrong if: outdoor failed clips sit within 6 dB of outdoor passed clips in
  50 to 300 Hz; or the outdoor empty rate is within the indoor rate's 95%
  interval; or indoor clips with wind mixed in at the measured level still
  transcribe.

### Bluetooth's call link (capture)

- Expects: failures concentrate in the Bluetooth session, and the `audio`
  event shows the mic's device as `bluetooth_sco` (or `ble_headset`) with a
  device rate of 8 or 16 kHz. The spectrogram of `mic.pcm` has a wall near
  3.4 to 4 kHz (CVSD, energy above 4 kHz at least 40 dB under the 1 to 3 kHz
  band) or near 7 kHz (mSBC), and dropouts of a few packets (7.5 ms
  multiples) filled with silence or repeats.
- Check by degrading: clean indoor clips band-limited to 300 to 3400 Hz
  through 8 kHz and back reach the Bluetooth session's word error rate.
- Wrong if: the Bluetooth session's mic device is the phone's built-in mic
  (the link is then not in the path at all); or its clips carry energy to 7
  kHz and still fail with no dropouts; or band-limited clean clips transcribe
  at the indoor rate, which leaves dropouts or processing as the cause.

### Noise suppression and echo cancelling damage (phone audio processing)

- Expects: paired clips disagree. The processed clip fails where the
  unprocessed twin of the same moment passes, for both recognisers. After
  gain alignment the processed level falls more than 15 dB below the twin
  inside an utterance (gating), or the first 50 to 150 ms of the onset are
  missing. It is worse in noise (outdoors) and within two seconds of
  playback, and absent with a headset in quiet.
- Check one at a time: noise suppression off, then the `voiceRecognition`
  source, each lowers the empty rate on the same sentences.
- Wrong if: the twin fails as often as the processed stream (paired
  difference in word error rate with a 95% interval that includes 0); or the
  processed-to-twin level ratio stays within 6 dB through the utterances.
- Void if: the phone refuses the second recorder, silences one of the two
  (`silenced` in the `audio` event), or hands both the same signal (level
  ratio flat and correlation above 0.98 while one claims no effects). Then
  the comparison is run as separate sessions with **Unprocessed twin** off
  and the source changed, on the same sentences.

### A weak recogniser (recogniser)

- Expects: failures do not follow the condition. Clean indoor clips (speech
  20 dB over the noise floor, full band, nothing playing) still come back
  empty or wrong, more so under 1.5 s. On the same wavs the stronger
  recogniser is right: Parakeet's word error rate is more than double it in
  every condition, the clean one included. Padding a short clip with silence
  changes Parakeet's answer.
- Wrong if: on the clips Parakeet fails, the stronger recogniser fails too
  (the audio is the problem, upstream); or Parakeet's word error rate on
  clean indoor clips is under 10% and its failures sit in the degraded
  conditions.

### The speech detector (rival to all four)

- Expects: `mic.pcm` holds the whole sentence but the segment does not. The
  onset or the end is cut by more than 100 ms against the speech bounds in
  the twin, or one sentence arrives as two or more segments, or a segment
  overlaps no sentence Miguel said (a false trigger; these count per minute).
  Replaying the sentence with half a second of context on each side through
  Parakeet recovers it. Recomputed probabilities sit near 0.5 where it cut.
- Wrong if: every empty segment overlaps a scripted sentence, its bounds are
  within 100 ms of the speech, and the wider clip transcribes no better.

### The conductor's own voice and the timing of the answer (rival; phone audio processing or turn logic)

- Expects: empty segments begin while audio is queued (`play` pending above
  0) or within a second of `drained`, and what the mic holds there
  correlates with `speaker.pcm`. This predicts none with a headset, where
  there is no acoustic path. For the yes-phrases: said after `drained` they
  land, said over the question's last words they do not, and their twin is
  intact.
- Wrong if: empty segments are as frequent with nothing queued for two
  seconds before them; or yes-phrases fail at the same rate after the
  question has finished.

### Transport (rival)

- Expects nothing lost: every `segments/NNNN.wav` equals `mic.pcm` between
  the blocks its `segment_start` and `segment_end` name, and the host's
  `speech_end` counts no stray or corrupt frame.
- Wrong if: any segment differs by a sample. That alone would assign its
  failures to transport.

### The confirmation that never landed

Each asked confirmation is walked in order, and the first break names its
stage:

1. A segment was produced for the yes-phrase, with its whole length (speech
   detector).
2. Its transcript holds a yes word (`confirmo`, `adelante`, `confirm`): if
   not, the twin and the stronger recogniser say whether it is capture,
   processing or the recogniser.
3. The brain called `confirm` on that turn (turn logic: the brain).
4. The gate ran it (turn logic: the gate; the tool result carries the
   refusal: stale, cut, or not a confirmation).

The journal's shape (answers of about a second arriving as barge-ins, 5 or 0
chars, no `confirm` call) fits step 2 failing while the question was still
playing. That is a guess from sizes; the recordings decide it.

## Analysis (after the recordings exist)

1. Check the recording itself: both streams present, the twin not silenced,
   the detector replay matching the phone's decisions, the transport check.
2. Per clip: levels (speech and noise floor in dBFS, clipping), band energies
   (50 to 300 Hz, 300 to 3400 Hz, 4 to 8 kHz), spectrograms of the failed
   ones next to their twins.
3. Replay every clip (the segment as sent, the twin of the same span, and the
   sentence with context) through `redil-voice transcribe` (the host's
   Parakeet build) and through one stronger local recogniser.
4. Word error rate per condition against Miguel's transcripts, with words
   lower-cased and stripped of punctuation and accents (Parakeet writes `si`
   for `sí`).
5. Degrade clean clips: wind at rising levels, band-limiting, to find where
   transcripts go empty.
6. One at a time: noise suppression, audio source, detector threshold.

## Baseline numbers (to be filled from day 1)

- Empty-segment rate: segments with no words over all segments, and split
  into segments that overlap a scripted sentence and those that do not.
- Word error rate per condition, Parakeet and the stronger recogniser.
- False triggers per minute: segments that overlap no scripted sentence, per
  minute of `mic.pcm`.
- Confirmations landed per confirmation asked.

## Held-out day

Day 2 is recorded like day 1 and marked `holdout` when it is labelled.
`scripts/voice_lab.py` refuses to read a held-out recording's audio or
transcripts unless `--final` is passed. It is scored once, at the end, with
the scripts as they stand then, and its numbers are reported beside day 1's
whatever they say.

## Progress

- 2026-11-17: Miguel lifted "no fixes until every condition is assigned":
  fix, record, compare. Fix 1, preroll 200 to 500 ms (build c5baac5). Before
  (`cap-1794928308`, 0e89ae9, indoors): 14 of 14 segments began after the
  speech did (median 150 ms late), 1 empty, confirmations 2 of 4. After
  (`cap-1794929367`): 1 of 13 began late, 0 empty, speech starts a median
  200 ms into the segment. Confirmations still 2 of 4, now for other reasons:
  Parakeet wrote "Sí, conferma." and "Sì, confermo." for "sí, confirmo"
  (recogniser), and a "Yes, please close it." between the question and the
  yes made the next confirm stale (turn logic). Fix 2 tells the brain when
  the words are the pending yes; fix 3 accepts those spellings.
- 2026-11-17: first recording (`cap-1794914199`, indoors, phone mic, SM-S938B,
  build c34db31, unscripted, 185 s, 21 segments, 9 empty). Transport is bit
  for bit. The detector replay matches the phone on all 21 ends and 19 of 21
  starts (the other two within 6 windows). In all 21 segments speech starts
  60 to 260 ms before the first sample sent: the detector declares speech
  about a quarter of a second in and the engine keeps 200 ms of preroll. The
  host's Parakeet returns nothing for 9 of those clipped segments; with 1 s of
  digital silence in front 2 stay empty, with 300 ms more of the real mic in
  front none do, and 10 of the 12 non-empty ones regain their first word. The
  processed stream is exact digital silence between utterances. One turn hung
  22 s after a barge-in. The twin comparison and the stronger recogniser are
  still to run on it; no other condition is recorded yet.
- 2026-11-17: capture mode built on the phone and the host; predictions
  written before any recording.

## Decision Log

- 2026-11-17: the phone spools and uploads after the session instead of
  streaming the extra audio live, so the recording cannot change the latency
  or the link load it measures.
- 2026-11-17: a recorded session talks to a scratch fleet on its own port.
  The test sentences include closing agents, and the live conductor points at
  session `pi`.
- 2026-11-17: the detector's probabilities are recomputed on devbox from the
  phone's exact samples, because the phone's detector does not expose them;
  the phone's own decisions are recorded to validate the replay.
