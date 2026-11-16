import 'package:agent_terminal/voice/voice_native.dart';
import 'package:agent_terminal/voice/voice_platform.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

const _methods = MethodChannel('redil/voice');
const _events = 'redil/voice/events';
final _messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

/// What the service says on its own channel.
Future<void> _report(Object? event) =>
    _messenger.handlePlatformMessage(_events, const StandardMethodCodec().encodeSuccessEnvelope(event), (_) {});

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late List<MethodCall> calls;
  late List<String> eventCalls;

  setUp(() {
    calls = [];
    eventCalls = [];
    _messenger.setMockMethodCallHandler(_methods, (call) async {
      calls.add(call);
      return call.method == 'pending' ? 1234 : null;
    });
    _messenger.setMockMethodCallHandler(MethodChannel(_events), (call) async {
      eventCalls.add(call.method);
      return null;
    });
  });

  tearDown(() {
    _messenger.setMockMethodCallHandler(_methods, null);
    _messenger.setMockMethodCallHandler(MethodChannel(_events), null);
  });

  test('each call lands on redil/voice, and the bytes go as they came', () async {
    final platform = AndroidVoicePlatform();
    final pcm = Uint8List.fromList(List<int>.generate(960, (i) => i % 251));

    await platform.start();
    await platform.play(pcm);
    await platform.flush();
    expect(await platform.pending(), 1234);
    await platform.stop();

    expect(calls.map((call) => call.method), ['start', 'play', 'flush', 'pending', 'stop']);
    expect(calls[1].arguments, pcm, reason: 'PCM16 little-endian, untouched');
    expect(calls.first.arguments, isNull);
  });

  test('a phone that says nothing about pending reads as 0', () async {
    _messenger.setMockMethodCallHandler(_methods, (call) async => null);
    expect(await AndroidVoicePlatform().pending(), 0);
  });

  test('a refused start reaches the caller as the phone put it', () async {
    _messenger.setMockMethodCallHandler(
      _methods,
      (call) async => throw PlatformException(code: 'refused', message: 'not in front'),
    );
    await expectLater(
      AndroidVoicePlatform().start(),
      throwsA(isA<PlatformException>().having((e) => e.code, 'code', 'refused')),
    );
  });

  test('the service events are read as what they mean', () async {
    final heard = <VoicePlatformEvent>[];
    final subscription = AndroidVoicePlatform().events.listen(heard.add);
    await pumpEventQueue();
    expect(eventCalls, ['listen'], reason: 'one subscription on the phone');

    await _report(const {'kind': 'started'});
    await _report(const {'kind': 'refused', 'reason': 'call'});
    await _report(const {'kind': 'noSpeaker'});
    await _report(const {'kind': 'playback'});
    await _report(const {'kind': 'stop'});
    await _report(const {'kind': 'something else'});
    await pumpEventQueue();

    expect(heard, [
      isA<VoiceStarted>(),
      isA<VoiceRefused>().having((event) => event.reason, 'reason', 'call'),
      isA<VoiceNoSpeaker>(),
      isA<VoicePlaybackLost>(),
      isA<VoiceStopped>(),
    ]);

    await subscription.cancel();
    await pumpEventQueue();
    expect(eventCalls, ['listen', 'cancel'], reason: 'nobody is left to tell');
  });

  test('a refusal without a reason reads as the foreground', () async {
    final heard = <VoicePlatformEvent>[];
    final subscription = AndroidVoicePlatform().events.listen(heard.add);
    await pumpEventQueue();

    await _report(const {'kind': 'refused'});
    await pumpEventQueue();

    expect(heard.single, isA<VoiceRefused>().having((event) => event.reason, 'reason', 'foreground'));

    await subscription.cancel();
  });

  test('two listeners share one event stream, so both hear the same event', () async {
    final platform = AndroidVoicePlatform();
    var first = 0;
    var second = 0;
    final a = platform.events.listen((_) => first++);
    final b = platform.events.listen((_) => second++);
    await pumpEventQueue();
    expect(eventCalls, ['listen'], reason: 'the getter keeps one stream');

    await _report(const {'kind': 'stop'});
    await pumpEventQueue();
    expect([first, second], [1, 1]);

    await a.cancel();
    await b.cancel();
  });
}
