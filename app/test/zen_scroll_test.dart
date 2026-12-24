import 'dart:convert';
import 'dart:typed_data';

import 'package:redil/design/native_overlay.dart';
import 'package:redil/design/tokens.dart';
import 'package:redil/native/fake_at_native.dart';
import 'package:redil/proto/json.dart';
import 'package:redil/proto/messages.dart';
import 'package:redil/screens/conversation.dart' show SlowSends;
import 'package:redil/screens/terminal.dart';
import 'package:redil/screens/zen_status_accessory.dart';
import 'package:redil/state/app_state.dart';
import 'package:redil/state/media.dart';
import 'package:redil/state/settings.dart';
import 'package:flutter/semantics.dart' show CustomSemanticsAction;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

final _png = base64Decode('iVBORw0KGgoAAAANSUhEUgAAAKAAAAB4CAIAAAD6wG44AAABBklEQVR42u3cwQmAMAxA0Q7iAKWjOISXOrygO+gG4klC8uAPEPpugbRd56HENU8AWIAFWIAFWIAFGLAAC7AAC7B+At7nViHAgAEDBgwYMGDAgAEDBgwYsE2WAAuwAAuwAAMWYAEWYAEWYAEGLMACLMACLMACLMCABViABViABViAAQtwme51iRlgwIABCzBgwIABAwYMGDBgwIAFGDBgwIABAwYMGDBgwEoMPEbXS2GBP84PGDBgwIABAwYMGDBgwIABAxZgwIAVIMCABViABViABViAAQuwAAuwAAuwANcFdn3kt1kBFmABFmABFmDAAizAAizAAizAgAVYgAVYgAVYgAU4fw85W6O83JW1qwAAAABJRU5ErkJggg==');

const _welcome =
    r'{"type":"welcome","proto":1,"host":"devbox","session":"pi","mirror_argv":["m","{pane}"]}';
const _fleet = r'''{"type":"fleet","revision":1,"workspaces":[{"id":"w1","label":"x","repo":null,"linked_worktree":false,"panes":[
 {"id":"w1:p1","tab":1,"kind":{"kind":"agent","harness":{"name":"hermes"},"status":"working","completion_seq":0,"state_change_seq":1},"title":"t","size":{"cols":80,"rows":24},"seen":false},
 {"id":"w1:p2","tab":1,"kind":{"kind":"agent","harness":{"name":"hermes"},"status":"working","completion_seq":0,"state_change_seq":1},"title":"u","size":{"cols":80,"rows":24},"seen":false}]}]}''';

/// Replies of uneven height, so a lazy list can only estimate its length.
List<Turn> _conversation(int count, {String tag = '', int tall = 0}) => [
  for (var i = 0; i < count; i++) ...[
    YouTurn(text: 'ask $tag$i', at: 1, answered: true),
    AgentTurn(
      text: [
        'reply $tag$i',
        for (var l = 0; l < (i * 7) % 11; l++) 'line $l',
      ].join('\n\n'),
      complete: true,
    ),
  ],
];

AppState _state(Map<String, List<Turn>> turns) {
  var state = reduce(
    const AppState(),
    ServerEvent(ServerMsg.fromJson(jsonObject(_welcome))),
  );
  state = reduce(state, ServerEvent(ServerMsg.fromJson(jsonObject(_fleet))));
  state = reduce(state, const ConnectionEvent(Connection.live));
  return state.copyWith(turns: turns);
}

Widget _screen(
  AppState state, {
  String pane = 'w1:p1',
  TargetPlatform? platform,
  bool Function(String)? onSend,
  void Function(PendingPrompt)? onResend,
  void Function(PendingPrompt)? onDelete,
}) => MaterialApp(
  theme: platform == null ? null : ThemeData(platform: platform),
  home: Material(
    child: TerminalScreen(
      key: ValueKey(pane),
      state: state,
      paneId: pane,
      native: FakeAtNative(),
      initialView: TerminalView.zen,
      openRaw: (_) async => throw StateError('zen only'),
      onSend: onSend ?? (_) => true,
      onResend: onResend ?? (_) {},
      onDelete: onDelete ?? (_) {},
      onAnswer: (_) {},
      onStop: () {},
      onBack: () {},
      onRetry: () {},
      onSwitch: (_) {},
    ),
  ),
);

Future<void> _open(WidgetTester tester, Widget screen) async {
  tester.view.physicalSize = const Size(412, 915);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(screen);
  await tester.pumpAndSettle();
}

/// How far from the real end of the conversation the view sits, in pixels.
double _gapToEnd(WidgetTester tester) {
  final position = tester
      .state<ScrollableState>(find.byType(Scrollable).first)
      .position;
  return position.maxScrollExtent - position.pixels;
}

bool _visible(WidgetTester tester, String text) =>
    find.text(text).hitTestable().evaluate().isNotEmpty;

void main() {
  testWidgets('a loaded conversation opens at the latest turn', (tester) async {
    await _open(tester, _screen(_state({'w1:p1': _conversation(60)})));
    expect(_visible(tester, 'reply 59'), isTrue);
    expect(_gapToEnd(tester), 0);
  });

  testWidgets('new below lands on the very last turn', (tester) async {
    final first = _conversation(60);
    await _open(tester, _screen(_state({'w1:p1': first})));
    await tester.fling(find.byType(CustomScrollView), const Offset(0, 3000), 3000);
    await tester.pumpAndSettle();
    expect(_visible(tester, 'reply 59'), isFalse);

    // Much taller than anything laid out so far, so the list underestimates its end.
    final more = [...first, ..._conversation(30, tag: 'new ', tall: 40)];
    await tester.pumpWidget(_screen(_state({'w1:p1': more})));
    await tester.pumpAndSettle();
    expect(find.text('new below ↓'), findsOneWidget);

    // Decision BS: the pill is the channel's too, so it rises on and leaves the same way.
    final rest = tester.getTopLeft(find.text('new below ↓')).dy;
    await tester.tap(find.text('new below ↓'));
    await tester.pump();
    await tester.pump(AtMotion.tExit ~/ 2);
    expect(find.text('new below ↓'), findsOneWidget, reason: 'it leaves the way it came');
    expect(tester.getTopLeft(find.text('new below ↓')).dy, greaterThan(rest));
    await tester.pumpAndSettle();
    expect(_visible(tester, 'reply new 29'), isTrue);
    expect(_gapToEnd(tester), 0);
    expect(find.text('new below ↓'), findsNothing);
  });

  testWidgets('reopening a pane keeps where you were reading', (tester) async {
    final state = _state({
      'w1:p1': _conversation(60),
      'w1:p2': _conversation(5),
    });
    await _open(tester, _screen(state));
    await tester.drag(find.byType(CustomScrollView), const Offset(0, 1500));
    await tester.pumpAndSettle();
    expect(_visible(tester, 'ask 0'), isFalse);
    final shown = [
      for (var i = 0; i < 60; i++)
        if (_visible(tester, 'ask $i')) 'ask $i',
    ];
    expect(shown, isNotEmpty);
    expect(_visible(tester, 'reply 59'), isFalse);

    await tester.pumpWidget(_screen(state, pane: 'w1:p2'));
    await tester.pumpAndSettle();
    await tester.pumpWidget(_screen(state));
    await tester.pumpAndSettle();
    for (final text in shown) {
      expect(
        _visible(tester, text),
        isTrue,
        reason: '$text was on screen before leaving',
      );
    }
  });

  testWidgets('new turns follow when you are at the bottom', (tester) async {
    final first = _conversation(40);
    await _open(tester, _screen(_state({'w1:p1': first})));
    final more = [...first, ..._conversation(3, tag: 'live ')];
    await tester.pumpWidget(_screen(_state({'w1:p1': more})));
    await tester.pumpAndSettle();
    expect(_visible(tester, 'reply live 2'), isTrue);
    expect(find.text('new below ↓'), findsNothing);
  });

  testWidgets('queued messages, notices and compactions show in the chat', (
    tester,
  ) async {
    await _open(
      tester,
      _screen(
        _state({
          'w1:p1': [
            const YouTurn(text: 'old ask', at: 1, answered: true),
            const CompactedTurn(at: 1762880000),
            const NoteTurn(text: 'Background Process Finished: cargo test'),
            const AgentTurn(text: 'working on it', complete: false),
            const YouTurn(
              text: 'then deploy',
              at: null,
              answered: false,
              queued: true,
            ),
          ],
        }),
      ),
    );
    expect(find.text('you · queued'), findsOneWidget);
    expect(find.text('then deploy'), findsOneWidget);
    expect(find.textContaining('// context compacted'), findsOneWidget);
    expect(
      find.text('Background Process Finished: cargo test'),
      findsOneWidget,
    );
  });

  testWidgets('a reply growing in place while you read above shows new below', (
    tester,
  ) async {
    final first = [
      ..._conversation(40),
      const AgentTurn(text: 'still writing', complete: false),
    ];
    await _open(tester, _screen(_state({'w1:p1': first})));
    await tester.fling(find.byType(CustomScrollView), const Offset(0, 3000), 3000);
    await tester.pumpAndSettle();

    final grown = [
      ...first.take(first.length - 1),
      const AgentTurn(text: 'still writing, and now done', complete: true),
    ];
    await tester.pumpWidget(_screen(_state({'w1:p1': grown})));
    await tester.pumpAndSettle();
    expect(find.text('new below ↓'), findsOneWidget);
  });

  testWidgets('the keyboard opening does not stop following', (tester) async {
    final first = _conversation(40);
    await _open(tester, _screen(_state({'w1:p1': first})));
    // Scroll memory lives for the app run, so start from the end on purpose.
    await tester.fling(find.byType(CustomScrollView), const Offset(0, -30000), 5000);
    await tester.pumpAndSettle();
    expect(_gapToEnd(tester), 0);

    // The viewport shrinks as the keyboard opens; the offset stays put.
    tester.view.physicalSize = const Size(412, 560);
    await tester.pumpAndSettle();

    final more = [...first, ..._conversation(2, tag: 'live ')];
    await tester.pumpWidget(_screen(_state({'w1:p1': more})));
    await tester.pumpAndSettle();
    expect(_visible(tester, 'reply live 1'), isTrue);
    expect(_gapToEnd(tester), 0);
    expect(find.text('new below ↓'), findsNothing);
  });

  testWidgets('a prompt in flight shows, and an unconfirmed one resends on tap', (
    tester,
  ) async {
    var state = _state({'w1:p1': _conversation(3)});
    state = promptSent(state, 'w1:p1', 'deploy it', 1762880000);
    await _open(tester, _screen(state));
    expect(find.text('you · still sending · tap for options'), findsOneWidget, reason: 'sent long ago, it offers its options');
    expect(_visible(tester, 'deploy it'), isTrue);

    state = reduce(
      state,
      ServerEvent(ServerMsg.fromJson(jsonObject(_welcome))),
    );
    state = reduce(
      state,
      ServerEvent(TurnsMsg(pane: 'w1:p1', from: 0, turns: _conversation(3))),
    );
    final resent = <String>[];
    await tester.pumpWidget(
      _screen(state, onResend: (prompt) => resent.add(prompt.text)),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('you · not confirmed · tap to resend'));
    expect(resent, ['deploy it']);
  });

  testWidgets('a prompt that could not be sent stays in the composer', (
    tester,
  ) async {
    await _open(
      tester,
      _screen(_state({'w1:p1': _conversation(3)}), onSend: (_) => false),
    );
    await tester.enterText(find.byType(TextField), 'ship it');
    await tester.pump();
    await tester.tap(find.text('↵'));
    await tester.pumpAndSettle();
    expect(find.text('// not sent · text kept'), findsOneWidget);
    expect(find.text('ship it'), findsOneWidget);
  });

  group('a message that will not finish sending (decision CF)', () {
    Future<void> sendingFor(WidgetTester tester, {void Function(PendingPrompt)? onResend, void Function(PendingPrompt)? onDelete}) async {
      final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      final state = promptSent(_state({'w1:p1': _conversation(3)}), 'w1:p1', 'deploy it', now);
      await _open(tester, _screen(state, onResend: onResend, onDelete: onDelete));
    }

    testWidgets('says sending at 2 s, still sending with its options at 5 s, and both rows act', (tester) async {
      final resent = <String>[];
      final deleted = <String>[];
      await sendingFor(tester, onResend: (p) => resent.add(p.text), onDelete: (p) => deleted.add(p.text));
      expect(find.text('you · still sending · tap for options'), findsNothing);

      await tester.pump(SlowSends.after + const Duration(milliseconds: 10));
      expect(find.text('you · sending …'), findsOneWidget);
      await tester.tap(find.text('deploy it'));
      await tester.pump();
      expect(find.text('Send again'), findsNothing, reason: 'a tap before 5 s opens nothing');

      await tester.pump(SlowSends.stuckAfter - SlowSends.after);
      expect(find.text('you · still sending · tap for options'), findsOneWidget);
      expect(find.text('you · sending …'), findsNothing);

      await tester.tap(find.text('deploy it'));
      await tester.pumpAndSettle();
      expect(find.text('Send again'), findsOneWidget);
      expect(find.text('Delete'), findsOneWidget);

      await tester.tap(find.text('Send again'));
      await tester.pumpAndSettle();
      expect(resent, ['deploy it']);
      expect(find.text('Send again'), findsNothing, reason: 'the sheet closes on the row');

      await tester.tap(find.text('deploy it'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Delete'));
      await tester.pumpAndSettle();
      expect(deleted, ['deploy it']);
      expect(find.text('Delete'), findsNothing);
    });

    testWidgets('the upload percent wins while media goes up', (tester) async {
      final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      final photo = Attachment(
        id: 'a1',
        ext: 'jpg',
        kind: MediaKind.photo,
        size: 10,
        read: () async => Uint8List(10),
        preview: MediaPreview(bytes: _png, width: 160, height: 120),
      );
      var state = promptSent(_state({'w1:p1': _conversation(3)}), 'w1:p1', 'deploy it', now, media: [photo]);
      state = updatePending(state, state.pending['w1:p1']!.single.id, (p) => p.withUploaded(0.4));
      await _open(tester, _screen(state));
      await tester.pump(SlowSends.stuckAfter + const Duration(milliseconds: 10));

      expect(find.text('you · sending 40%'), findsOneWidget);
      expect(find.text('you · still sending · tap for options'), findsNothing);
      await tester.tap(find.text('deploy it'));
      await tester.pumpAndSettle();
      expect(find.text('Send again'), findsNothing);
    });

    testWidgets('a failed one keeps its tap to resend, and holding it opens the sheet', (tester) async {
      final resent = <String>[];
      final deleted = <String>[];
      var state = promptSent(_state({'w1:p1': _conversation(3)}), 'w1:p1', 'deploy it', 1762880000);
      state = sendFailed(state, state.pending['w1:p1']!.single.id, 'no link');
      await _open(tester, _screen(state, onResend: (p) => resent.add(p.text), onDelete: (p) => deleted.add(p.text)));

      await tester.tap(find.text('you · not sent · no link · tap to resend'));
      await tester.pumpAndSettle();
      expect(resent, ['deploy it']);
      expect(find.text('Send again'), findsNothing);

      await tester.longPress(find.text('you · not sent · no link · tap to resend'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Delete'));
      await tester.pumpAndSettle();
      expect(deleted, ['deploy it']);
      expect(resent, ['deploy it'], reason: 'the long press did not also resend');
    });

    testWidgets('a screen reader gets the same two actions', (tester) async {
      final semantics = tester.ensureSemantics();
      final resent = <String>[];
      final deleted = <String>[];
      var state = promptSent(_state({'w1:p1': _conversation(3)}), 'w1:p1', 'deploy it', 1762880000);
      state = state.copyWith(
        mutations: state.mutations.map((m) => m is PendingPrompt ? m.withDelivery(Delivery.unconfirmed) : m),
      );
      await _open(tester, _screen(state, onResend: (p) => resent.add(p.text), onDelete: (p) => deleted.add(p.text)));

      final node = tester.getSemantics(find.text('you · not confirmed · tap to resend'));
      final actions = node.getSemanticsData().customSemanticsActionIds ?? const [];
      expect(
        [for (final id in actions) CustomSemanticsAction.getAction(id)?.label],
        containsAll(['Send again', 'Delete']),
      );
      semantics.dispose();
    });
  });

  group('zen status pill clearance', () {
    const idleFleet = r'''{"type":"fleet","revision":2,"workspaces":[{"id":"w1","label":"x","repo":null,"linked_worktree":false,"panes":[
 {"id":"w1:p1","tab":1,"kind":{"kind":"agent","harness":{"name":"hermes"},"status":"idle","completion_seq":0,"state_change_seq":2},"title":"t","size":{"cols":80,"rows":24},"seen":false},
 {"id":"w1:p2","tab":1,"kind":{"kind":"agent","harness":{"name":"hermes"},"status":"idle","completion_seq":0,"state_change_seq":2},"title":"u","size":{"cols":80,"rows":24},"seen":false}]}]}''';

    AppState workingState(
      List<Turn> turns, {
      required bool isWorking,
      String verb = 'Running command',
    }) {
      var s = _state({'w1:p1': turns});
      if (!isWorking) {
        s = reduce(s, ServerEvent(ServerMsg.fromJson(jsonObject(idleFleet))));
      } else {
        s = s.copyWith(
          working: {
            'w1:p1': Working(
              busy: Busy(verb: verb, elapsed: 4),
              readAt: DateTime.now(),
            ),
          },
        );
      }
      return s;
    }

    for (final platform in [TargetPlatform.iOS, TargetPlatform.android]) {
      testWidgets('last tool call sits strictly above the floating pill ($platform)', (tester) async {
        const toolTitle = 'git status --short';
        final turns = [
          ..._conversation(30),
          const ToolTurn(verb: 'Run', title: toolTitle),
        ];
        final state = workingState(turns, isWorking: true);
        await _open(tester, _screen(state, platform: platform));

        final toolRect = tester.getRect(find.text(toolTitle));
        final pillRect = tester.getRect(find.byType(NativeOverlaySurface));
        expect(
          pillRect.top - toolRect.bottom,
          greaterThanOrEqualTo(ZenStatusAccessory.clearanceGap),
          reason: 'last tool call must sit cleanly above the status pill',
        );
      });
    }

    testWidgets('transitioning pill visible while following keeps last tool call above pill', (tester) async {
      const toolTitle = 'flutter test test/zen_scroll_test.dart';
      final turns = [
        ..._conversation(30),
        const ToolTurn(verb: 'Run', title: toolTitle),
      ];
      await _open(
        tester,
        _screen(workingState(turns, isWorking: false), platform: TargetPlatform.android),
      );
      expect(find.byType(NativeOverlaySurface), findsNothing);
      expect(_gapToEnd(tester), 0);

      await tester.pumpWidget(
        _screen(workingState(turns, isWorking: true), platform: TargetPlatform.android),
      );
      await tester.pumpAndSettle();

      final toolRect = tester.getRect(find.text(toolTitle));
      final pillRect = tester.getRect(find.byType(NativeOverlaySurface));
      expect(
        pillRect.top - toolRect.bottom,
        greaterThanOrEqualTo(ZenStatusAccessory.clearanceGap),
      );
      expect(_gapToEnd(tester), 0);
    });

    testWidgets('new below chip sits cleanly above the floating pill', (tester) async {
      final first = _conversation(60);
      await _open(
        tester,
        _screen(workingState(first, isWorking: true), platform: TargetPlatform.android),
      );
      await tester.fling(find.byType(CustomScrollView), const Offset(0, 3000), 3000);
      await tester.pumpAndSettle();

      final more = [...first, ..._conversation(10, tag: 'new ')];
      await tester.pumpWidget(
        _screen(workingState(more, isWorking: true), platform: TargetPlatform.android),
      );
      await tester.pumpAndSettle();

      final chipRect = tester.getRect(find.text('new below ↓'));
      final pillRect = tester.getRect(find.byType(NativeOverlaySurface));
      expect(
        pillRect.top - chipRect.bottom,
        greaterThanOrEqualTo(ZenStatusAccessory.newBelowGap),
      );
    });
  });
}
