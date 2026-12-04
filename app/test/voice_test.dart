import 'dart:async';
import 'dart:math' as math;

import 'package:agent_terminal/design/style.dart';
import 'package:agent_terminal/design/tokens.dart';
import 'package:agent_terminal/native/fake_at_native.dart';
import 'package:agent_terminal/proto/json.dart';
import 'package:agent_terminal/proto/messages.dart';
import 'package:agent_terminal/screens/terminal.dart';
import 'package:agent_terminal/state/app_state.dart';
import 'package:agent_terminal/state/settings.dart';
import 'package:agent_terminal/voice/voice_input.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

const _welcome =
    r'{"type":"welcome","proto":1,"host":"devbox","session":"pi","mirror_argv":["redil","mirror","{pane}"]}';

const _fleet = r'''{"type":"fleet","revision":3,"workspaces":[
 {"id":"w1","label":"datfit","repo":"datfit","linked_worktree":false,"panes":[
   {"id":"w1:p1","tab":1,"kind":{"kind":"agent","harness":{"name":"hermes"},"status":"idle","completion_seq":12,"state_change_seq":40},"title":"Fix the build","size":{"cols":120,"rows":40},"seen":false}]}]}''';

const _turns =
    '{"type":"turns","pane":"w1:p1","from":0,"turns":[{"kind":"you","text":"the sidebar overlaps the board","at":1762880000,"answered":true},'
    '{"kind":"agent","text":"Fixed: the board now starts below the sidebar. The tests pass.","complete":true}]}';

AppState _state({Connection connection = Connection.live}) {
  var state = reduce(const AppState(), ServerEvent(ServerMsg.fromJson(jsonObject(_welcome))));
  state = reduce(state, ServerEvent(ServerMsg.fromJson(jsonObject(_fleet))));
  state = reduce(state, ServerEvent(ServerMsg.fromJson(jsonObject(_turns))));
  return reduce(state, ConnectionEvent(connection));
}

/// Stands in for the mic and the model: says [said] when finished.
final class _FakeVoice implements VoiceInput {
  VoiceRefusal? refuse;
  bool fail = false;
  String said = 'run the tests again and tell me only what failed';
  Completer<String>? words;
  final calls = <String>[];
  int _t = 0;

  @override
  Future<VoiceRefusal?> start() async {
    calls.add('start');
    if (fail) throw StateError('the mic is busy');
    return refuse;
  }

  @override
  double get level => 0.15 + 0.7 * math.sin(_t++ * 0.7).abs();

  @override
  Future<String> finish() {
    calls.add('finish');
    return words?.future ?? Future.value(said);
  }

  @override
  Future<void> cancel() async => calls.add('cancel');
}

Widget _screen(
  AppState state, {
  VoiceInput? voice,
  List<String>? sent,
  VoidCallback? onVoiceSettings,
}) =>
    MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: ThemeData(fontFamily: AtFonts.sans, useMaterial3: false),
      home: Material(
        color: AtColors.bg,
        child: TerminalScreen(
          state: state,
          paneId: 'w1:p1',
          native: FakeAtNative(),
          initialView: TerminalView.zen,
          openRaw: (_) async => throw StateError('the zen view never opens a session'),
          onSend: (text) {
            sent?.add(text);
            return true;
          },
          onSendMedia: (_, _) => true,
          pickMedia: (_, _) async => null,
          onResend: (_) {},
          onDelete: (_) {},
          onAnswer: (_) {},
          onStop: () {},
          onBack: () {},
          onRetry: () {},
          onSwitch: (_) {},
          voice: voice,
          onVoiceSettings: onVoiceSettings,
        ),
      ),
    );

void _phone(WidgetTester tester) {
  tester.view.physicalSize = const Size(412, 915);
  tester.view.devicePixelRatio = 1;
  tester.view.viewPadding = const FakeViewPadding(bottom: 24);
  tester.view.padding = const FakeViewPadding(bottom: 24);
  addTearDown(tester.view.reset);
}

Future<void> _swipe(WidgetTester tester, Offset by) async {
  await tester.dragFrom(tester.getCenter(find.byType(TextField)), by);
  // The first frame starts the tray's animation; the second lands it.
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 400));
}

/// Opens the tray and taps the mic, then lets the entrance play.
Future<void> _dictate(WidgetTester tester) async {
  await _swipe(tester, const Offset(-80, 0));
  await tester.tap(find.byWidgetPredicate((w) => w is Glyph && w.shape == GlyphShape.mic));
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 300));
}

Finder get _cancel => find.bySemanticsLabel('Cancel dictation');
Finder get _done => find.bySemanticsLabel('Stop and transcribe');
String _boxText(WidgetTester tester) => tester.widget<TextField>(find.byType(TextField)).controller?.text ?? '';

void main() {
  testWidgets('the mic sits beside the camera only while voice input is on', (tester) async {
    _phone(tester);
    final semantics = tester.ensureSemantics();
    await tester.pumpWidget(_screen(_state()));
    await _swipe(tester, const Offset(-80, 0));
    expect(find.bySemanticsLabel('Attach media or files'), findsOneWidget);
    expect(find.bySemanticsLabel('Dictate a message'), findsNothing);

    await tester.pumpWidget(_screen(_state(), voice: _FakeVoice()));
    expect(find.bySemanticsLabel('Dictate a message'), findsOneWidget);
    semantics.dispose();
  });

  testWidgets('done: the words join what was typed, land in the box and wait for Enter', (tester) async {
    _phone(tester);
    final semantics = tester.ensureSemantics();
    final voice = _FakeVoice()..words = Completer<String>();
    final sent = <String>[];
    await tester.pumpWidget(_screen(_state(), voice: voice, sent: sent));
    await tester.enterText(find.byType(TextField), 'then');
    final boxWidth = tester.getSize(find.byType(TextField)).width;

    await _dictate(tester);
    expect(voice.calls, ['start']);
    expect(_cancel, findsOneWidget);
    expect(_done, findsOneWidget);
    expect(_boxText(tester), 'then', reason: 'the box keeps what was typed');
    expect(tester.widget<TextField>(find.byType(TextField)).readOnly, isTrue);
    expect(find.text('0:00'), findsOneWidget);
    await tester.pump(const Duration(seconds: 3));
    expect(find.text('0:03'), findsOneWidget);
    expect(tester.getSize(find.byType(TextField)).width, lessThan(boxWidth), reason: '✕ and the time take room');

    await tester.tap(_done);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 250));
    expect(voice.calls, ['start', 'finish']);
    expect(_done, findsNothing, reason: 'the row has folded back to the composer');
    final enter = tester.widget<AtButton>(find.widgetWithText(AtButton, '↵'));
    expect(enter.onPressed, isNull, reason: 'Enter stays grey while the words are on their way');

    voice.words?.complete('run the tests again');
    await tester.pumpAndSettle();
    expect(_boxText(tester), 'then run the tests again');
    expect(tester.widget<TextField>(find.byType(TextField)).style?.color, AtColors.ink, reason: 'the words settle to ink');
    expect(tester.widget<TextField>(find.byType(TextField)).readOnly, isFalse);
    expect(sent, isEmpty, reason: 'the words never send on their own');

    await tester.tap(find.widgetWithText(AtButton, '↵'));
    await tester.pumpAndSettle();
    expect(sent, ['then run the tests again']);
    semantics.dispose();
  });

  testWidgets('✕ puts the draft back as it was and drops the audio', (tester) async {
    _phone(tester);
    final semantics = tester.ensureSemantics();
    final voice = _FakeVoice();
    await tester.pumpWidget(_screen(_state(), voice: voice));
    await tester.enterText(find.byType(TextField), 'keep this');
    await _dictate(tester);
    await tester.tap(_cancel);
    await tester.pumpAndSettle();
    expect(voice.calls, ['start', 'cancel']);
    expect(_cancel, findsNothing);
    expect(_boxText(tester), 'keep this');
    semantics.dispose();
  });

  testWidgets('a left-to-right swipe on the listening row cancels, and so does Escape', (tester) async {
    _phone(tester);
    final semantics = tester.ensureSemantics();
    final voice = _FakeVoice();
    await tester.pumpWidget(_screen(_state(), voice: voice));
    await _dictate(tester);
    await _swipe(tester, const Offset(80, 0));
    await tester.pumpAndSettle();
    expect(voice.calls, ['start', 'cancel']);
    expect(_done, findsNothing);

    await _dictate(tester);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(voice.calls, ['start', 'cancel', 'start', 'cancel']);
    expect(_done, findsNothing);
    semantics.dispose();
  });

  testWidgets('without a model the mic links to Settings instead of listening', (tester) async {
    _phone(tester);
    final voice = _FakeVoice()..refuse = VoiceRefusal.noModel;
    var opened = 0;
    await tester.pumpWidget(_screen(_state(), voice: voice, onVoiceSettings: () => opened++));
    await _dictate(tester);
    expect(_done, findsNothing);
    expect(find.textContaining('no voice model'), findsOneWidget);
    await tester.tap(find.text('download in Settings'));
    expect(opened, 1);
  });

  testWidgets('a blocked mic says where to allow it, and the box stays as it was', (tester) async {
    _phone(tester);
    final voice = _FakeVoice()..refuse = VoiceRefusal.micBlocked;
    await tester.pumpWidget(_screen(_state(), voice: voice));
    await tester.enterText(find.byType(TextField), 'draft');
    await _dictate(tester);
    expect(_done, findsNothing);
    expect(find.textContaining('mic blocked'), findsOneWidget);
    expect(_boxText(tester), 'draft');
  });

  testWidgets('a mic that fails to start says so, and the next tap tries again', (tester) async {
    _phone(tester);
    final semantics = tester.ensureSemantics();
    final voice = _FakeVoice()..fail = true;
    await tester.pumpWidget(_screen(_state(), voice: voice));
    await _dictate(tester);
    expect(find.textContaining('mic blocked'), findsOneWidget);
    voice.fail = false;
    await _dictate(tester);
    expect(_done, findsOneWidget);
    semantics.dispose();
  });

  testWidgets('losing the connection stops listening and keeps the draft', (tester) async {
    _phone(tester);
    final semantics = tester.ensureSemantics();
    final voice = _FakeVoice();
    await tester.pumpWidget(_screen(_state(), voice: voice));
    await tester.enterText(find.byType(TextField), 'half');
    await _dictate(tester);
    await tester.pumpWidget(_screen(_state(connection: Connection.reconnecting), voice: voice));
    await tester.pump();
    expect(voice.calls, ['start', 'cancel']);
    expect(_done, findsNothing);
    expect(_boxText(tester), 'half');
    semantics.dispose();
  });

  testWidgets('reduced motion: no entrance, a still wave, only the time moves', (tester) async {
    _phone(tester);
    tester.platformDispatcher.accessibilityFeaturesTestValue = const FakeAccessibilityFeatures(disableAnimations: true);
    addTearDown(tester.platformDispatcher.clearAccessibilityFeaturesTestValue);
    final semantics = tester.ensureSemantics();
    await tester.pumpWidget(_screen(_state(), voice: _FakeVoice()));
    await _swipe(tester, const Offset(-80, 0));
    await tester.tap(find.byWidgetPredicate((w) => w is Glyph && w.shape == GlyphShape.mic));
    await tester.pump();
    expect(_done, findsOneWidget);
    // The closed tray gives up focus, which rebuilds once more under its layout.
    await tester.pump();
    expect(tester.hasRunningAnimations, isFalse);
    semantics.dispose();
  });

  testWidgets('terminal listening', (tester) async {
    _phone(tester);
    await tester.pumpWidget(_screen(_state(), voice: _FakeVoice()));
    await tester.enterText(find.byType(TextField), 'and then');
    await _dictate(tester);
    FocusManager.instance.primaryFocus?.unfocus();
    await tester.pump(const Duration(seconds: 7));
    await expectLater(find.byType(MaterialApp), matchesGoldenFile('../docs/screens/terminal-voice.png'));
  });
}
