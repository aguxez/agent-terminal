/// The decision half of voice mode: events in, phase and `about` out, plus the
/// frames to send. No I/O lives here, so barge-in, the playback tail after
/// `say_end`, `about` clearing and the link dropping are testable without a
/// phone, a socket or a clock.
library;

import 'voice_frames.dart';
import 'voice_session.dart';

/// What the engine must do with the world besides holding the new state.
sealed class VoiceEffect {
  const VoiceEffect();
}

/// One frame for the host, in the order it was returned.
final class SendFrame extends VoiceEffect {
  const SendFrame(this.frame);
  final PhoneFrame frame;
}

/// The answer is cut: drop what the platform has queued.
final class DropPlayback extends VoiceEffect {
  const DropPlayback();
}

/// Everything [VoiceCore] decides from.
sealed class VoiceEvent {
  const VoiceEvent();
}

/// A tap on the glyph was accepted: the services are coming up.
final class Opened extends VoiceEvent {
  const Opened();
}

/// The host said hello back: voice is on.
final class Ready extends VoiceEvent {
  const Ready();
}

/// Boot stopped on its own: the mic or the host said no.
final class StartFailed extends VoiceEvent {
  const StartFailed(this.why);
  final VoiceStop why;
}

/// Voice went off. [why] is null when the glyph was tapped.
final class Closed extends VoiceEvent {
  const Closed(this.why);
  final VoiceStop? why;
}

/// The mic heard speech start.
final class SpeechBegan extends VoiceEvent {
  const SpeechBegan();
}

/// The mic went quiet: the segment is over.
final class SpeechEnded extends VoiceEvent {
  const SpeechEnded();
}

/// The host started a turn (`thinking`): an answer is being worked on.
final class Thinking extends VoiceEvent {
  const Thinking();
}

/// The host started a run of speech (`say_start`).
final class RunBegan extends VoiceEvent {
  const RunBegan(this.turn);
  final int turn;
}

/// The host will send no more audio for [turn] (`say_end`).
final class RunEnded extends VoiceEvent {
  const RunEnded(this.turn);
  final int turn;
}

/// The platform has nothing queued: the run's speech has been heard.
final class PlaybackDrained extends VoiceEvent {
  const PlaybackDrained();
}

/// The host's `error` frame: it refused the session.
final class Refused extends VoiceEvent {
  const Refused();
}

/// The host's `about` frame: what is said now is about [pane].
final class AboutPane extends VoiceEvent {
  const AboutPane(this.pane);
  final String pane;
}

/// The connection dropped; voice stays on while the engine retries.
final class LinkLost extends VoiceEvent {
  const LinkLost();
}

/// Voice mode as state: what Home is shown plus the flags the phase derives
/// from. Immutable, so a transition is a new value rather than an edit.
final class VoiceState {
  const VoiceState({
    this.opened = false,
    this.live = false,
    this.speech = false,
    this.thinking = false,
    this.run = 0,
    this.runOpen = false,
    this.tail = false,
    this.about,
    this.stopped,
  });

  /// A glyph tap was accepted and the services are coming up.
  final bool opened;

  /// The host is ready: voice is on.
  final bool live;

  /// The mic is hearing speech now.
  final bool speech;

  /// The host said a turn started and no answer plays yet.
  final bool thinking;

  /// The host's current run of speech; `turn` in `say_start`/`say_end`.
  final int run;

  /// A run started and has not ended: the host may still be making audio.
  final bool runOpen;

  /// The run ended and its playback has not drained yet.
  final bool tail;

  final String? about;
  final VoiceStop? stopped;

  /// Voice is on, booting or live.
  bool get running => opened || live;

  VoicePhase get phase {
    if (live) {
      if (speech) return VoicePhase.listening;
      if (runOpen || tail) return VoicePhase.speaking;
      if (thinking) return VoicePhase.working;
      return VoicePhase.on;
    }
    return opened ? VoicePhase.starting : VoicePhase.off;
  }
}

/// The rules of voice mode. One instance per session; [handle] never blocks.
final class VoiceCore {
  VoiceState _state = const VoiceState();

  VoiceState get state => _state;

  List<VoiceEffect> handle(VoiceEvent event) {
    final state = _state;
    switch (event) {
      case Opened():
        if (state.running) return const [];
        _state = const VoiceState(opened: true);
        return const [];

      case Ready():
        if (!state.opened) return const [];
        _state = VoiceState(live: true, speech: state.speech, thinking: state.thinking, run: state.run);
        return const [];

      case StartFailed(:final why):
        if (!state.running) return const [];
        _state = VoiceState(stopped: why);
        return const [];

      case Closed(:final why):
        if (!state.running) return const [];
        _state = VoiceState(stopped: why);
        return const [];

      case LinkLost():
        if (!state.live) return const [];
        // The link takes the run, the playback and a pending answer with it;
        // voice stays on so Home shows no bar while the engine retries.
        _state = const VoiceState(live: true);
        return const [];

      case SpeechBegan():
        if (!state.live || state.speech) return const [];
        final talking = state.runOpen || state.tail;
        // Thinking survives speech: the host may still answer what was asked,
        // and the band returns to working once the mic goes quiet.
        _state = VoiceState(
          live: true,
          speech: true,
          thinking: state.thinking,
          run: state.run,
          about: talking ? null : state.about,
        );
        if (!talking) return const [SendFrame(SpeechStart())];
        return const [SendFrame(BargeIn()), DropPlayback(), SendFrame(SpeechStart())];

      case SpeechEnded():
        if (!state.speech) return const [];
        _state = VoiceState(
          live: state.live,
          thinking: state.thinking,
          run: state.run,
          runOpen: state.runOpen,
          tail: state.tail,
          about: state.about,
        );
        return const [SendFrame(SpeechEnd())];

      case Thinking():
        if (!state.live || state.thinking) return const [];
        _state = VoiceState(
          live: true,
          speech: state.speech,
          thinking: true,
          run: state.run,
          runOpen: state.runOpen,
          tail: state.tail,
          about: state.about,
        );
        return const [];

      case RunBegan(:final turn):
        if (!state.live) return const [];
        // The answer is playing, so the turn is no longer being worked on.
        _state = VoiceState(
          live: true,
          speech: state.speech,
          run: turn,
          runOpen: true,
          about: state.about,
        );
        return const [];

      case RunEnded(:final turn):
        if (state.live && state.thinking && !state.runOpen) {
          // The host ends a turn that said nothing with `say_end` for the
          // last run: nothing will play, so the band leaves `working…`.
          _state = VoiceState(live: true, speech: state.speech, run: state.run, tail: state.tail, about: state.about);
          return const [];
        }
        if (!state.live || !state.runOpen || turn != state.run) return const [];
        _state = VoiceState(
          live: true,
          speech: state.speech,
          thinking: state.thinking,
          run: turn,
          tail: true,
          about: state.about,
        );
        return const [];

      case PlaybackDrained():
        if (!state.tail) return const [];
        // That run's speech has been heard: what it was about is done.
        _state = VoiceState(live: state.live, speech: state.speech, thinking: state.thinking, run: state.run);
        return const [];

      case Refused():
        if (!state.running) return const [];
        _state = const VoiceState(stopped: VoiceStop.refused);
        return const [];

      case AboutPane(:final pane):
        if (!state.live) return const [];
        _state = VoiceState(
          live: true,
          speech: state.speech,
          thinking: state.thinking,
          run: state.run,
          runOpen: state.runOpen,
          tail: state.tail,
          about: pane,
        );
        return const [];
    }
  }
}
