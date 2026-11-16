import 'package:agent_terminal/voice/voice_native.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

const _methods = MethodChannel('redil/voice');
const _events = 'redil/voice/events';
final _messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

/// What the service does when its notification's Stop is tapped.
Future<void> _tapped(String event) =>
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

  test('stopTaps hears each Stop, and only Stop', () async {
    final taps = <void>[];
    final subscription = AndroidVoicePlatform().stopTaps.listen((_) => taps.add(null));
    await pumpEventQueue();
    expect(eventCalls, ['listen'], reason: 'one subscription on the phone');

    await _tapped('stop');
    await pumpEventQueue();
    expect(taps, hasLength(1));

    await _tapped('something else');
    await pumpEventQueue();
    expect(taps, hasLength(1), reason: 'only the Stop action is a tap');

    await _tapped('stop');
    await pumpEventQueue();
    expect(taps, hasLength(2));

    await subscription.cancel();
    await pumpEventQueue();
    expect(eventCalls, ['listen', 'cancel'], reason: 'nobody is left to tell');
  });

  test('two listeners share one event stream, so both hear the same tap', () async {
    final platform = AndroidVoicePlatform();
    var first = 0;
    var second = 0;
    final a = platform.stopTaps.listen((_) => first++);
    final b = platform.stopTaps.listen((_) => second++);
    await pumpEventQueue();
    expect(eventCalls, ['listen'], reason: 'the getter keeps one stream');

    await _tapped('stop');
    await pumpEventQueue();
    expect([first, second], [1, 1]);

    await a.cancel();
    await b.cancel();
  });
}
