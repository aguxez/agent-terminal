import 'dart:math' as math;

import 'package:agent_terminal/design/style.dart';
import 'package:agent_terminal/design/tokens.dart';
import 'package:agent_terminal/native/fake_at_native.dart';
import 'package:agent_terminal/proto/json.dart';
import 'package:agent_terminal/proto/messages.dart';
import 'package:agent_terminal/screens/composer.dart';
import 'package:agent_terminal/screens/goal_view.dart';
import 'package:agent_terminal/screens/terminal.dart';
import 'package:agent_terminal/screens/workspace_view.dart';
import 'package:agent_terminal/state/app_state.dart';
import 'package:agent_terminal/state/settings.dart';
import 'package:agent_terminal/voice/voice_input.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'support/screen_helpers.dart';

// The keyboard opens only on a tap (goal #3866): the box never takes focus on
// its own, in zen, in a goal and in a workspace alike.

const _welcome =
    r'{"type":"welcome","proto":1,"host":"devbox","session":"pi","mirror_argv":["redil","mirror","{pane}"]}';

const _zenFleet = r'''{"type":"fleet","revision":3,"workspaces":[
 {"id":"w1","label":"datfit","repo":"datfit","linked_worktree":false,"panes":[
   {"id":"w1:p1","tab":1,"kind":{"kind":"agent","harness":{"name":"hermes"},"status":"idle","completion_seq":12,"state_change_seq":40},"title":"Fix the build","size":{"cols":120,"rows":40},"seen":false}]}]}''';

const _boardFleet = '{"type":"fleet","revision":3,"workspaces":[{"id":"w17","label":"nails","repo":"nails",'
    '"linked_worktree":false,"path":"/home/aguxez/workspace/nails-development","panes":['
    '{"id":"w17:p38","tab":1,"kind":{"kind":"agent","harness":{"name":"hermes"},"status":"working",'
    '"completion_seq":12,"state_change_seq":40},"title":"Lead","size":{"cols":120,"rows":40},'
    '"seen":false,"member":{"lead":true}}],'
    '"channel":{"id":"nails","on_hold":0,"in_play":1}}]}';

const _keyboard = 320.0;

AppState _state(String fleet, {String? log}) {
  var state = reduce(const AppState(), ServerEvent(ServerMsg.fromJson(jsonObject(_welcome))));
  state = reduce(state, ServerEvent(ServerMsg.fromJson(jsonObject(fleet))));
  if (log != null) state = reduce(state, ServerEvent(ServerMsg.fromJson(jsonObject(log))));
  return reduce(state, const ConnectionEvent(Connection.live));
}

AppState _zenState({bool working = false}) => _state(
      working ? _zenFleet.replaceFirst('"status":"idle"', '"status":"working"') : _zenFleet,
      log: '{"type":"turns","pane":"w1:p1","from":0,"turns":[{"kind":"you","text":"fix it","at":1762880000,'
          '"answered":true},{"kind":"agent","text":"On it.","complete":${!working}}]}',
    );

AppState _boardState() => _state(
      _boardFleet,
      log: '{"type":"channel","channel":"nails","from":0,"entries":[{"kind":"goal","id":"23","by":{"kind":"you"},'
          '"at":1795340040,"text":"Send the reminder","state":"working","tasks":0,'
          '"lead":{"kind":"agent","pane":"w17:p38","profile":"hermes"}}]}',
    );

/// A board with no lead yet: the workspace lists its agents over the box.
AppState _leadlessState() => _state(
      _boardFleet.replaceFirst(',"member":{"lead":true}', ''),
      log: '{"type":"channel","channel":"nails","from":0,"start":true,"entries":[]}',
    );

final class _Voice implements VoiceInput {
  int _t = 0;

  @override
  Future<VoiceRefusal?> start() async => null;

  @override
  double get level => 0.2 + 0.5 * math.sin(_t++ * 0.7).abs();

  @override
  Future<String> finish() async => 'and the tests';

  int cancelled = 0;

  @override
  Future<void> cancel() async => cancelled++;
}

Widget _app(Widget screen) => MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: ThemeData(fontFamily: AtFonts.sans, useMaterial3: false),
      home: Material(color: AtColors.bg, child: screen),
    );

Widget _zen({bool working = false, String? startedIn}) => _app(TerminalScreen(
      state: _zenState(working: working),
      paneId: 'w1:p1',
      native: FakeAtNative(),
      initialView: TerminalView.zen,
      openRaw: (_) async => throw StateError('the zen view never opens a session'),
      onSend: (_) => true,
      onSendMedia: (_, _) => true,
      pickMedia: (_, _) async => null,
      pickFiles: () async => null,
      onResend: (_) {},
      onDelete: (_) {},
      onAnswer: (_) {},
      onStop: () {},
      onBack: () {},
      onRetry: () {},
      onSwitch: (_) {},
      voice: _Voice(),
      startedIn: startedIn,
    ));

Widget _goal() => _app(GoalScreen(
      state: _boardState(),
      workspaceId: 'w17',
      goalId: '23',
      onBack: () {},
      onOpenAgent: (_) {},
      onOpenTerminal: (_) {},
      onWatch: (_) {},
      onUnwatch: (_) {},
      onPost: (_, _, {required thread, mentions = const [], media = const [], resume = false, agrees, hardline}) => true,
      onResume: (_, _) => true,
      onRetryPost: (_) {},
      onDeletePost: (_) {},
      onRetry: () {},
      pickFiles: () async => null,
      pickMedia: (_, _) async => null,
      voice: _Voice(),
    ));

Widget _workspace({AppState? state, VoiceInput? voice}) => _app(WorkspaceScreen(
      state: state ?? _leadlessState(),
      workspaceId: 'w17',
      onBack: () {},
      onDecide: (_) => true,
      onOpenTerminal: (_) {},
      onCorrect: (_, _, _) => true,
      onOpenGoal: (_) {},
      onOpenAgent: (_) {},
      onWatch: (_) {},
      onUnwatch: (_) {},
      onPost: (_, _, {mentions = const [], media = const [], terms, notes = const []}) => true,
      onRetryPost: (_) {},
      onDeletePost: (_) {},
      onRetry: () {},
      pickFiles: () async => null,
      pickMedia: (_, _) async => null,
      voice: voice ?? _Voice(),
    ));

Finder get _box => find.byType(TextField).last;
bool _focused(WidgetTester tester) => tester.widget<TextField>(_box).focusNode?.hasFocus ?? false;

/// What a tap on the box does on a phone: focus, then the keyboard rises.
Future<void> _tapBox(WidgetTester tester) async {
  await tester.tap(_box);
  tester.view.viewInsets = const FakeViewPadding(bottom: _keyboard);
  await tester.pumpAndSettle();
}

Future<void> _keyboardAway(WidgetTester tester) async {
  tester.view.viewInsets = FakeViewPadding.zero;
  await tester.pumpAndSettle();
}

Future<void> _swipeTray(WidgetTester tester) async {
  await tester.dragFrom(tester.getCenter(_box), const Offset(-80, 0));
  await tester.pumpAndSettle();
}

/// The tray's +, then Files; the picker comes back empty, as a cancel does.
Future<void> _cancelledFiles(WidgetTester tester) async {
  await _swipeTray(tester);
  await tester.tap(find.byWidgetPredicate((w) => w is Glyph && w.shape == GlyphShape.plus).last);
  await tester.pumpAndSettle();
  await tester.tap(find.bySemanticsLabel('Files'));
  await tester.pumpAndSettle();
}

Future<void> _dictateAndFinish(WidgetTester tester) async {
  await _swipeTray(tester);
  await tester.tap(find.byWidgetPredicate((w) => w is Glyph && w.shape == GlyphShape.mic));
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 300));
  await tester.tap(find.bySemanticsLabel('Stop and transcribe'));
  await tester.pumpAndSettle();
}

void main() {
  test('the keyboard goes away only when it took room and now takes none', () {
    expect(keyboardWentAway(before: _keyboard, now: 0), isTrue);
    expect(keyboardWentAway(before: 0, now: 0), isFalse, reason: 'a hardware keyboard never takes room');
    expect(keyboardWentAway(before: _keyboard, now: _keyboard / 2), isFalse, reason: 'still on its way down');
    expect(keyboardWentAway(before: 0, now: _keyboard), isFalse);
  });

  final screens = <String, Widget Function()>{'zen': _zen, 'goal': _goal, 'workspace': _workspace};
  for (final MapEntry(key: name, value: screen) in screens.entries) {
    group(name, () {
      testWidgets('opening it leaves the keyboard down, and a tap on the box brings it up', (tester) async {
        phone(tester);
        await tester.pumpWidget(screen());
        await tester.pumpAndSettle();
        expect(_focused(tester), isFalse);
        await _tapBox(tester);
        expect(_focused(tester), isTrue);
      });

      testWidgets('putting the keyboard away lets go of the box and keeps the text', (tester) async {
        phone(tester);
        await tester.pumpWidget(screen());
        await _tapBox(tester);
        await tester.enterText(_box, 'half a thought');
        await _keyboardAway(tester);
        expect(_focused(tester), isFalse);
        expect(tester.widget<TextField>(_box).controller?.text, 'half a thought');
      });

      testWidgets('a sheet closing after the keyboard was put away does not bring it back', (tester) async {
        phone(tester);
        await tester.pumpWidget(screen());
        await _tapBox(tester);
        await _keyboardAway(tester);
        await _cancelledFiles(tester);
        expect(_focused(tester), isFalse);
      });

      testWidgets('an attach with the keyboard down leaves it down; with it up, it comes back', (tester) async {
        phone(tester);
        await tester.pumpWidget(screen());
        await tester.pumpAndSettle();
        await _cancelledFiles(tester);
        expect(_focused(tester), isFalse);

        await _tapBox(tester);
        await _cancelledFiles(tester);
        expect(_focused(tester), isTrue);
      });

      testWidgets('dictation with the keyboard down leaves it down; with it up, it comes back', (tester) async {
        phone(tester);
        await tester.pumpWidget(screen());
        await tester.pumpAndSettle();
        await _dictateAndFinish(tester);
        expect(_focused(tester), isFalse);
        expect(tester.widget<TextField>(_box).controller?.text, 'and the tests');

        await _tapBox(tester);
        await _dictateAndFinish(tester);
        expect(_focused(tester), isTrue);
      });
    });
  }

  testWidgets("workspace: a canvas arriving over the list's box stops its mic", (tester) async {
    phone(tester);
    final voice = _Voice();
    await tester.pumpWidget(_workspace(voice: voice));
    await tester.pumpAndSettle();
    await _swipeTray(tester);
    await tester.tap(find.byWidgetPredicate((w) => w is Glyph && w.shape == GlyphShape.mic));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(voice.cancelled, 0);

    await tester.pumpWidget(_workspace(state: _boardState(), voice: voice));
    await tester.pumpAndSettle();

    expect(find.byType(TextField), findsNothing);
    expect(voice.cancelled, 1);
  });

  testWidgets('zen: Stop leaves the keyboard where it was', (tester) async {
    phone(tester);
    await tester.pumpWidget(_zen(working: true));
    await tester.pumpAndSettle();
    await tester.tap(find.bySemanticsLabel(RegExp('^Stop ')));
    await tester.pumpAndSettle();
    expect(_focused(tester), isFalse);
  });

  testWidgets('zen: a just-started agent opens with the box ready for its first prompt (decision T)', (tester) async {
    phone(tester);
    await tester.pumpWidget(_zen(startedIn: '~/src/datfit'));
    await tester.pumpAndSettle();
    expect(_focused(tester), isTrue);
  });
}
