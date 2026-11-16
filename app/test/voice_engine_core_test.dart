import 'package:agent_terminal/voice/voice_engine_core.dart';
import 'package:agent_terminal/voice/voice_frames.dart';
import 'package:agent_terminal/voice/voice_session.dart';
import 'package:flutter_test/flutter_test.dart';

/// The reducer-driven head of every test: voice on and ready.
VoiceCore _live() {
  final core = VoiceCore();
  core.handle(const Opened());
  core.handle(const Ready());
  return core;
}

List<Type> _kinds(List<VoiceEffect> effects) => [
      for (final effect in effects)
        switch (effect) {
          SendFrame(:final frame) => frame.runtimeType,
          DropPlayback() => DropPlayback,
        }
    ];

void main() {
  test('a tap boots through starting to on', () {
    final core = VoiceCore();

    expect(core.state.phase, VoicePhase.off);
    expect(core.handle(const Opened()), isEmpty);
    expect(core.state.phase, VoicePhase.starting);
    core.handle(const Ready());
    expect(core.state.phase, VoicePhase.on);
    expect(core.state.stopped, isNull);
  });

  test('a second tap while booting does nothing', () {
    final core = VoiceCore();
    core.handle(const Opened());
    core.handle(const Opened());
    expect(core.state.phase, VoicePhase.starting);
    core.handle(const Ready());
    expect(core.state.phase, VoicePhase.on);
  });

  test('a ready before a tap is ignored', () {
    final core = VoiceCore();
    core.handle(const Ready());
    expect(core.state.phase, VoicePhase.off);
  });

  test('speech opens and closes one segment', () {
    final core = _live();
    final began = core.handle(const SpeechBegan());
    expect(_kinds(began), [SpeechStart]);
    expect(core.state.phase, VoicePhase.listening);

    expect(core.handle(const SpeechBegan()), isEmpty, reason: 'no second start');
    expect(_kinds(core.handle(const SpeechEnded())), [SpeechEnd]);
    expect(core.state.phase, VoicePhase.on);
    expect(core.handle(const SpeechEnded()), isEmpty, reason: 'one end per segment');
  });

  test('talking over the answer barges in before it starts a segment', () {
    final core = _live();
    core.handle(const AboutPane('w1:p2'));
    core.handle(const RunBegan(1));
    expect(core.state.phase, VoicePhase.speaking);

    final effects = core.handle(const SpeechBegan());
    expect(_kinds(effects), [BargeIn, DropPlayback, SpeechStart]);
    expect((effects.first as SendFrame).frame, isA<BargeIn>());
    expect(core.state.phase, VoicePhase.listening);
    expect(core.state.about, isNull, reason: 'the barge-in cut that run short');
    expect(core.state.runOpen, isFalse);
    expect(core.state.tail, isFalse);
  });

  test('talking over the playback tail also barges in', () {
    final core = _live();
    core.handle(const RunBegan(2));
    core.handle(const RunEnded(2));
    expect(core.state.phase, VoicePhase.speaking, reason: 'audio is still queued');

    expect(_kinds(core.handle(const SpeechBegan())), [BargeIn, DropPlayback, SpeechStart]);
  });

  test('speech without a run says start and nothing else', () {
    final core = _live();
    core.handle(const AboutPane('w1:p2'));
    final effects = core.handle(const SpeechBegan());
    expect(_kinds(effects), [SpeechStart]);
    expect(core.state.about, 'w1:p2', reason: 'nobody was speaking over it');
  });

  test('say_end keeps speaking until playback drains', () {
    final core = _live();
    core.handle(const AboutPane('w1:p2'));
    core.handle(const RunBegan(3));
    expect(core.state.phase, VoicePhase.speaking);

    core.handle(const RunEnded(3));
    expect(core.state.phase, VoicePhase.speaking, reason: 'the buffer is still playing');
    expect(core.state.about, 'w1:p2');

    core.handle(const PlaybackDrained());
    expect(core.state.phase, VoicePhase.on);
    expect(core.state.about, isNull, reason: 'that run is over');
  });

  test('a drain without a tail changes nothing', () {
    final core = _live();
    core.handle(const AboutPane('w1:p2'));
    expect(core.handle(const PlaybackDrained()), isEmpty);
    expect(core.state.about, 'w1:p2');
    expect(core.state.phase, VoicePhase.on);
  });

  test('a run begins while listening stays listening', () {
    final core = _live();
    core.handle(const SpeechBegan());
    core.handle(const RunBegan(4));
    expect(core.state.phase, VoicePhase.listening);
  });

  test('say_end for another turn is ignored', () {
    final core = _live();
    core.handle(const RunBegan(5));
    core.handle(const RunEnded(4));
    expect(core.state.phase, VoicePhase.speaking);
    expect(core.state.tail, isFalse);
  });

  test('about before the host speaks is kept and clears with the run', () {
    final core = _live();
    core.handle(const AboutPane('w1:p1'));
    expect(core.state.about, 'w1:p1');
    core.handle(const RunBegan(6));
    core.handle(const RunEnded(6));
    core.handle(const PlaybackDrained());
    expect(core.state.about, isNull);
  });

  test('about is ignored while voice is off', () {
    final core = VoiceCore();
    core.handle(const AboutPane('w1:p1'));
    expect(core.state.about, isNull);
  });

  test('a refusal goes off with refused', () {
    final core = VoiceCore();
    core.handle(const Opened());
    core.handle(const Refused());
    expect(core.state.phase, VoicePhase.off);
    expect(core.state.stopped, VoiceStop.refused);
    expect(core.handle(const SpeechBegan()), isEmpty);
  });

  test('a failed boot goes off with why', () {
    final core = VoiceCore();
    core.handle(const Opened());
    core.handle(const StartFailed(VoiceStop.micBlocked));
    expect(core.state.phase, VoicePhase.off);
    expect(core.state.stopped, VoiceStop.micBlocked);
  });

  test('the glyph tap leaves stopped null, the notification names itself', () {
    final tapped = _live();
    tapped.handle(const Closed(null));
    expect(tapped.state.stopped, isNull);

    final notified = _live();
    notified.handle(const Closed(VoiceStop.notification));
    expect(notified.state.stopped, VoiceStop.notification);
  });

  test('the link dropping keeps voice on and forgets the run', () {
    final core = _live();
    core.handle(const AboutPane('w1:p2'));
    core.handle(const RunBegan(7));
    core.handle(const LinkLost());
    expect(core.state.phase, VoicePhase.on);
    expect(core.state.about, isNull);
    expect(core.state.runOpen, isFalse);
    expect(core.state.stopped, isNull);
  });

  test('the link dropping while listening ends the segment quietly', () {
    final core = _live();
    core.handle(const SpeechBegan());
    core.handle(const LinkLost());
    expect(core.state.phase, VoicePhase.on);
    expect(core.state.speech, isFalse);
    expect(core.handle(const SpeechEnded()), isEmpty);
  });

  test('a link loss while off is ignored', () {
    final core = VoiceCore();
    expect(core.handle(const LinkLost()), isEmpty);
    expect(core.state.phase, VoicePhase.off);
  });

  test('a closed session ignores later frames', () {
    final core = _live();
    core.handle(const Closed(null));
    expect(core.handle(const RunBegan(9)), isEmpty);
    expect(core.state.phase, VoicePhase.off);
  });

  test('the host thinking reads working until an answer starts', () {
    final core = _live();
    expect(core.handle(const Thinking()), isEmpty);
    expect(core.state.phase, VoicePhase.working);
    expect(core.state.thinking, isTrue);

    expect(core.handle(const Thinking()), isEmpty, reason: 'one turn, one frame that matters');
    expect(core.state.phase, VoicePhase.working);

    core.handle(const RunBegan(1));
    expect(core.state.phase, VoicePhase.speaking);
    expect(core.state.thinking, isFalse, reason: 'the answer is playing');

    core.handle(const RunEnded(1));
    core.handle(const PlaybackDrained());
    expect(core.state.phase, VoicePhase.on, reason: 'the turn is over, not working again');
  });

  test('talking while the host thinks reads listening, then working again', () {
    final core = _live();
    core.handle(const Thinking());
    expect(core.state.phase, VoicePhase.working);

    expect(_kinds(core.handle(const SpeechBegan())), [SpeechStart]);
    expect(core.state.phase, VoicePhase.listening);
    expect(core.state.thinking, isTrue, reason: 'the host may still answer what was asked');

    expect(_kinds(core.handle(const SpeechEnded())), [SpeechEnd]);
    expect(core.state.phase, VoicePhase.working);
  });

  test('thinking the host sends while Miguel talks is waiting when he stops', () {
    final core = _live();
    core.handle(const SpeechBegan());
    expect(core.state.phase, VoicePhase.listening);

    expect(core.handle(const Thinking()), isEmpty);
    expect(core.state.phase, VoicePhase.listening, reason: 'the mic wins while it hears speech');

    core.handle(const SpeechEnded());
    expect(core.state.phase, VoicePhase.working);
  });

  test('thinking that arrives during the answer takes over when it drains', () {
    final core = _live();
    core.handle(const AboutPane('w1:p2'));
    core.handle(const RunBegan(2));
    core.handle(const Thinking());
    expect(core.state.phase, VoicePhase.speaking, reason: 'the answer is already playing');

    core.handle(const RunEnded(2));
    expect(core.state.phase, VoicePhase.speaking);
    core.handle(const PlaybackDrained());
    expect(core.state.phase, VoicePhase.working, reason: 'a second turn is being worked on');
    expect(core.state.about, isNull, reason: 'the pane heard was the one that just ended');
  });

  test('a turn that says nothing leaves working on the host\'s say_end', () {
    final core = _live();
    core.handle(const Thinking());
    expect(core.state.phase, VoicePhase.working);
    expect(core.handle(const RunEnded(0)), isEmpty);
    expect(core.state.phase, VoicePhase.on, reason: 'nothing will play for that turn');
    expect(core.state.thinking, isFalse);
  });

  test('thinking before voice is on is ignored', () {
    final core = VoiceCore();
    expect(core.handle(const Thinking()), isEmpty);
    expect(core.state.phase, VoicePhase.off);

    core.handle(const Opened());
    expect(core.handle(const Thinking()), isEmpty);
    expect(core.state.phase, VoicePhase.starting);

    core.handle(const Ready());
    expect(core.state.phase, VoicePhase.on, reason: 'no answer was promised to the host');
  });

  test('the link dropping forgets the answer that was coming', () {
    final core = _live();
    core.handle(const Thinking());
    core.handle(const LinkLost());
    expect(core.state.phase, VoicePhase.on);
    expect(core.state.thinking, isFalse);
  });

  test('a tap off or a failed start forgets the answer that was coming', () {
    final tapped = _live();
    tapped.handle(const Thinking());
    tapped.handle(const Closed(null));
    expect(tapped.state.phase, VoicePhase.off);
    expect(tapped.state.thinking, isFalse);

    final failed = _live();
    failed.handle(const Thinking());
    failed.handle(const StartFailed(VoiceStop.micBlocked));
    expect(failed.state.phase, VoicePhase.off);
    expect(failed.state.thinking, isFalse);

    final refused = _live();
    refused.handle(const Thinking());
    refused.handle(const Refused());
    expect(refused.state.phase, VoicePhase.off);
    expect(refused.state.stopped, VoiceStop.refused);
  });
}
