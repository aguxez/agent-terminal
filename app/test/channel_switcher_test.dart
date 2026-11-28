import 'dart:ui' as ui;

import 'package:agent_terminal/design/layout.dart';
import 'package:agent_terminal/design/tokens.dart';
import 'package:agent_terminal/proto/json.dart';
import 'package:agent_terminal/proto/messages.dart';
import 'package:agent_terminal/screens/channel.dart';
import 'package:agent_terminal/screens/composer.dart';
import 'package:agent_terminal/screens/pane_switcher.dart';
import 'package:agent_terminal/screens/switcher_layer.dart';
import 'package:agent_terminal/state/app_state.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

const _welcome =
    r'{"type":"welcome","proto":1,"host":"devbox","session":"pi","mirror_argv":["redil","mirror","{pane}"]}';

/// nails: hermes 01 leads its channel, codex 01 works #8; datfit is another
/// workspace, with an agent to switch to.
const _fleet = '{"type":"fleet","revision":3,"workspaces":['
    '{"id":"w17","label":"nails","repo":"nails","linked_worktree":false,"path":"/home/aguxez/workspace/nails","panes":['
    '{"id":"w17:p38","tab":1,"kind":{"kind":"agent","harness":{"name":"hermes"},"status":"working",'
    '"completion_seq":2,"state_change_seq":4},"title":"Lead","size":{"cols":120,"rows":40},"seen":true,"member":{"lead":true}},'
    '{"id":"w17:pZ1","tab":2,"kind":{"kind":"agent","harness":{"name":"codex"},"status":"working",'
    '"completion_seq":1,"state_change_seq":3},"title":"Job","size":{"cols":120,"rows":40},"seen":true,"member":{"worker_of":"w17:p38"}}],'
    '"channel":{"id":"nails","on_hold":0,"in_play":1}},'
    '{"id":"w2","label":"datfit","repo":"datfit","linked_worktree":false,"path":"/home/aguxez/src/datfit","panes":['
    '{"id":"w2:p1","tab":1,"kind":{"kind":"agent","harness":{"name":"claude"},"status":"idle",'
    '"completion_seq":0,"state_change_seq":1},"title":"Devices","size":{"cols":120,"rows":40},"seen":true}]}]}';

const _log = '{"type":"channel","channel":"nails","from":0,"entries":['
    '{"kind":"message","id":"2","by":{"kind":"you"},"at":1795340020,"text":"@[w17:p38] add a reminder email."},'
    '{"kind":"task","id":"8","by":{"kind":"agent","pane":"w17:p38","profile":"hermes"},"at":1795340051,'
    '"title":"Send the reminder 24 h before","state":"working","holder":{"kind":"agent","pane":"w17:pZ1","profile":"codex"}},'
    '{"kind":"message","id":"14","by":{"kind":"agent","pane":"w17:pZ1","profile":"codex"},"at":1795340300,'
    '"thread":"8","text":"Job scheduled with the existing queue."}]}';

AppState _state() {
  var state = reduce(const AppState(), ServerEvent(ServerMsg.fromJson(jsonObject(_welcome))));
  state = reduce(state, ServerEvent(ServerMsg.fromJson(jsonObject(_fleet))));
  state = reduce(state, ServerEvent(ServerMsg.fromJson(jsonObject(_log))));
  return reduce(state, ConnectionEvent(Connection.live));
}

Widget _screen({
  void Function(Pane)? onOpenAgent,
  ValueChanged<Workspace>? onWorkspaceMenu,
  ValueChanged<Pane>? onAgentMenu,
  ValueChanged<bool>? onSwitcherActive,
  VoidCallback? onBack,
}) =>
    MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: ThemeData(useMaterial3: false, fontFamily: AtFonts.sans),
      home: Material(
        color: AtColors.bg,
        child: ChannelScreen(
          state: _state(),
          workspaceId: 'w17',
          onBack: onBack ?? () {},
          onOpenAgent: onOpenAgent ?? (_) {},
          onWatch: () {},
          onUnwatch: () {},
          onPost: (_, {thread, mentions = const [], media = const [], resume = false, terms, agrees}) => true,
          onResume: (_) => true,
          onRetryPost: (_) {},
          onDeletePost: (_) {},
          onRetry: () {},
          onWorkspaceMenu: onWorkspaceMenu,
          onAgentMenu: onAgentMenu,
          onSwitcherActive: onSwitcherActive ?? (_) {},
          pickFiles: () async => null,
          pickMedia: (_, _) async => null,
        ),
      ),
    );

/// A phone at dpr 1 with its 8 dp touch slop, so the pull races the box for real.
void _phone(WidgetTester tester, {Size size = const Size(412, 915)}) {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  tester.view.gestureSettings = const ui.GestureSettings(physicalTouchSlop: 8);
  addTearDown(tester.view.reset);
}

/// One finger from the message box moving [up] over [over], 3 px a step at
/// first like a phone's moves, so the drag claims it at the 8 px slop.
Future<TestGesture> _swipeUp(
  WidgetTester tester, {
  required double up,
  Duration over = const Duration(milliseconds: 250),
  bool lift = true,
}) async {
  const steps = 10;
  final finger = await tester.startGesture(tester.getCenter(find.byType(TextField)), pointer: 41);
  final step = over ~/ steps;
  for (var i = 0; i < steps; i++) {
    await finger.moveBy(Offset(0, -up / steps), timeStamp: step * (i + 1));
    await tester.pump(step);
  }
  if (lift) await finger.up(timeStamp: step * steps);
  return finger;
}

/// A row of the switcher, by the label a screen reader hears.
Finder _row(String label) => find.descendant(
      of: find.byType(PaneSwitcher),
      matching: find.bySemanticsLabel(RegExp('^${RegExp.escape(label)}')),
    );

final _open = find.text('Switch pane');

void main() {
  // The channel's own box and a thread's box pull the same switcher.
  for (final where in ['channel', 'thread']) {
    group('from the $where box', () {
      Future<void> pump(WidgetTester tester, Widget screen) async {
        await tester.pumpWidget(screen);
        await tester.pumpAndSettle();
        if (where == 'thread') {
          await tester.tap(find.text('Send the reminder 24 h before'));
          await tester.pumpAndSettle();
          expect(find.text('nails › #8'), findsOneWidget);
        }
      }

      testWidgets('one finger up opens the switcher 1:1, nothing marked current (decision AR)', (tester) async {
        _phone(tester);
        await pump(tester, _screen());
        final finger = await _swipeUp(tester, up: 120, over: const Duration(seconds: 1), lift: false);
        final sheet = tester.getRect(find.byType(PaneSwitcher));
        final screen = tester.getRect(find.byType(ChannelScreen));
        // 1:1 with the finger from the move that claimed the gesture (the first 12 px step).
        expect(screen.bottom - sheet.top, closeTo(120 - 120 / 10, 1));
        await finger.moveBy(const Offset(0, -380));
        await finger.up();
        await tester.pumpAndSettle();

        expect(_open, findsOneWidget);
        expect(find.descendant(of: find.byType(PaneSwitcher), matching: find.bySemanticsLabel(RegExp(r', current$'))),
            findsNothing,
            reason: 'a channel shows no pane');
        expect(FocusManager.instance.primaryFocus?.context?.widget is EditableText, isFalse,
            reason: 'the keyboard would cover the sheet');

        // The scrim closes it.
        await tester.tapAt(const Offset(200, 40));
        await tester.pumpAndSettle();
        expect(_open, findsNothing);
      });

      testWidgets('a short slow pull springs back; a short flick opens it', (tester) async {
        _phone(tester);
        await pump(tester, _screen());
        await _swipeUp(tester, up: 120, over: const Duration(seconds: 1));
        await tester.pumpAndSettle();
        expect(_open, findsNothing);

        await _swipeUp(tester, up: 80, over: const Duration(milliseconds: 60));
        await tester.pumpAndSettle();
        expect(_open, findsOneWidget);
      });

      testWidgets('down or sideways stays with the box, and the tray still slides out', (tester) async {
        _phone(tester);
        await pump(tester, _screen());
        await _swipeUp(tester, up: -200);
        await tester.pumpAndSettle();
        expect(_open, findsNothing);

        await tester.timedDragFrom(
          tester.getCenter(find.byType(TextField)),
          const Offset(-150, -40),
          const Duration(milliseconds: 250),
        );
        await tester.pumpAndSettle();
        expect(_open, findsNothing);
        expect(tester.widget<AttachTray>(find.byType(AttachTray)).open, isTrue);
      });

      testWidgets('picking an agent opens its terminal through the channel\'s own way', (tester) async {
        _phone(tester);
        final opened = <String>[];
        await pump(tester, _screen(onOpenAgent: (pane) => opened.add(pane.id)));
        await _swipeUp(tester, up: 500);
        await tester.pumpAndSettle();

        await tester.tap(_row('claude 01, datfit'));
        await tester.pumpAndSettle();
        expect(opened, ['w2:p1']);
        expect(_open, findsNothing);
      });

      testWidgets('holding opens the same menus as zen, and the filter is the same setting', (tester) async {
        _phone(tester);
        final opened = <String>[];
        final workspaces = <String>[];
        final agents = <String>[];
        final active = <bool>[];
        await pump(
          tester,
          _screen(
            onOpenAgent: (pane) => opened.add(pane.id),
            onWorkspaceMenu: (w) => workspaces.add(w.id),
            onAgentMenu: (p) => agents.add(p.id),
            onSwitcherActive: active.add,
          ),
        );
        await _swipeUp(tester, up: 500);
        await tester.pumpAndSettle();

        Future<void> hold(Finder target) async {
          final gesture = await tester.startGesture(tester.getCenter(target));
          await tester.pump(const Duration(milliseconds: 500));
          await gesture.up();
          await tester.pumpAndSettle();
        }

        await hold(find.descendant(of: find.byType(PaneSwitcher), matching: find.text('datfit')));
        expect(workspaces, ['w2']);
        await hold(_row('codex 01, nails'));
        expect(agents, ['w17:pZ1']);
        expect(opened, isEmpty, reason: 'holding an agent never opens it');

        await tester.tap(find.descendant(of: find.byType(PaneSwitcher), matching: find.textContaining('active ·')));
        await tester.pumpAndSettle();
        expect(active, [true]);
      });

      testWidgets('Back closes the switcher before it leaves', (tester) async {
        _phone(tester);
        var left = 0;
        await pump(tester, _screen(onBack: () => left++));
        await _swipeUp(tester, up: 500);
        await tester.pumpAndSettle();
        expect(_open, findsOneWidget);

        await tester.binding.handlePopRoute();
        await tester.pumpAndSettle();
        expect(_open, findsNothing);
        expect(find.byType(ChannelScreen), findsOneWidget);
        expect(find.text(where == 'thread' ? 'nails › #8' : 'nails › channel'), findsOneWidget,
            reason: 'the first Back only shut the switcher');

        if (where == 'thread') {
          await tester.binding.handlePopRoute();
          await tester.pumpAndSettle();
          expect(find.text('nails › channel'), findsOneWidget);
        }
      });

      testWidgets('screen readers open it from the rail\'s Switch pane action', (tester) async {
        final semantics = tester.ensureSemantics();
        _phone(tester);
        await pump(tester, _screen());
        tester.semantics.tap(find.semantics.byLabel(RegExp('^Switch pane')));
        await tester.pumpAndSettle();
        expect(_open, findsOneWidget);
        semantics.dispose();
      });

      testWidgets('an expanded window docks it beside the log, open, with the header glyph (decision BD)',
          (tester) async {
        _phone(tester, size: const Size(1203, 752));
        await pump(tester, _screen());

        expect(find.byType(PaneSwitcher), findsOneWidget, reason: 'open with the screen');
        final pane = tester.getRect(find.byType(PaneSwitcher));
        expect(pane.width, atPaneWidth(1203));
        expect(pane.right, 1203);
        expect(pane.height, 752);
        expect(find.byWidgetPredicate((w) => w is ColoredBox && w.color == AtColors.scrim), findsNothing);
        expect(tester.getRect(find.byType(TextField)).right, lessThan(pane.left),
            reason: 'the channel gives the pane its column');

        final glyph = find.byKey(paneSwitcherGlyphKey);
        expect(glyph, findsOneWidget);
        expect(tester.widget<Semantics>(glyph).properties.expanded, isTrue);
        await tester.tap(glyph);
        await tester.pumpAndSettle();
        expect(find.byType(PaneSwitcher), findsNothing);
        await tester.tap(glyph);
        await tester.pumpAndSettle();
        expect(find.byType(PaneSwitcher), findsOneWidget);
      });

      testWidgets('docked, a short pull from the box leaves the pane open and the box beside it', (tester) async {
        _phone(tester, size: const Size(1203, 752));
        await pump(tester, _screen());
        final pane = tester.getRect(find.byType(PaneSwitcher));

        await _swipeUp(tester, up: 120, over: const Duration(seconds: 1));
        await tester.pumpAndSettle();

        expect(tester.getRect(find.byType(PaneSwitcher)), pane);
        expect(tester.getRect(find.byType(TextField)).right, lessThan(pane.left));
        expect(tester.widget<Semantics>(find.byKey(paneSwitcherGlyphKey)).properties.expanded, isTrue);
      });

    });
  }
}
