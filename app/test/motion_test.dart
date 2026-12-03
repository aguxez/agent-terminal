import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:agent_terminal/design/style.dart';
import 'package:agent_terminal/design/tokens.dart';
import 'package:agent_terminal/native/fake_at_native.dart';
import 'package:agent_terminal/pairing/pairing_service.dart';
import 'package:agent_terminal/pairing/saved_pairing.dart';
import 'package:agent_terminal/proto/json.dart';
import 'package:agent_terminal/proto/messages.dart';
import 'package:agent_terminal/screens/connect.dart';
import 'package:agent_terminal/screens/conversation.dart' show InkWipe, LazyLog, SlowSends, YouBlock;
import 'package:agent_terminal/screens/settings.dart';
import 'package:agent_terminal/screens/terminal.dart';
import 'package:agent_terminal/state/app_state.dart';
import 'package:agent_terminal/state/settings.dart';
import 'package:at_native/at_native.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'support/frame.dart';

const _welcome =
    r'{"type":"welcome","proto":1,"host":"devbox","session":"pi","mirror_argv":["redil","mirror","{pane}"]}';

const _fleet = r'''{"type":"fleet","revision":3,"workspaces":[
 {"id":"w1","label":"datfit","repo":"datfit","linked_worktree":false,"panes":[
   {"id":"w1:p1","tab":1,"kind":{"kind":"agent","harness":{"name":"hermes"},"status":"idle","completion_seq":12,"state_change_seq":40},"title":"Fix the build","size":{"cols":120,"rows":40},"seen":false}]}]}''';

AppState _state() {
  var state = reduce(const AppState(), ServerEvent(ServerMsg.fromJson(jsonObject(_welcome))));
  state = reduce(state, ServerEvent(ServerMsg.fromJson(jsonObject(_fleet))));
  return reduce(state, const ConnectionEvent(Connection.live));
}

SavedPairing _pairing() => SavedPairing(
      host: 'devbox',
      addr: '100.89.161.105:7322',
      serverKey: 'k4qDUOVAGX3xoOykwJQ2+Jc+kOuvNuCK+obw4QIrpMA=',
      session: 'pi',
      gatewayPort: 7461,
      deviceKeyPkcs8: Uint8List.fromList(List<int>.filled(32, 7)),
      devicePublicKey: 'ZmFrZQ==',
      clientId: 'client',
      deviceName: 'Pixel',
      pairedAt: DateTime.now().subtract(const Duration(days: 2)),
    );

void _phone(WidgetTester tester) {
  tester.view.physicalSize = const Size(412, 915);
  tester.view.devicePixelRatio = 1;
  // A phone's slop, not the test default 18: a slow swipe crosses it before a long press fires.
  tester.view.gestureSettings = const ui.GestureSettings(physicalTouchSlop: 8);
  addTearDown(tester.view.reset);
}

Future<RawSession> _session() {
  final link = FakeAtNative().openLink(LinkOptions(
    addr: '127.0.0.1:7322',
    serverKey: 'k',
    deviceKey: DeviceKey(pkcs8: Uint8List(32), publicKey: 'p'),
    clientId: 'c',
    deviceName: 'Pixel',
  ));
  return link.openSession(argv: const ['mirror'], tag: 'pane:w1:p1', cols: 100, rows: 40);
}

Widget _terminal({
  AppState? state,
  TerminalView view = TerminalView.zen,
  Future<RawSession> Function(Pane pane)? openRaw,
}) =>
    TerminalScreen(
      state: state ?? _state(),
      paneId: 'w1:p1',
      native: FakeAtNative(),
      initialView: view,
      openRaw: openRaw ?? (_) async => throw StateError('zen only'),
      onSend: (_) => true,
      onResend: (_) {},
      onDelete: (_) {},
      onAnswer: (_) {},
      onStop: () {},
      onBack: () {},
      onRetry: () {},
      onSwitch: (_) {},
    );

Widget _raw(RawSession session) => _terminal(view: TerminalView.raw, openRaw: (_) async => session);

Widget _settings(void Function() onForget) => SettingsScreen(
      pairing: _pairing(),
      connection: Connection.live,
      settings: const Settings(),
      buildInfo: 'osewa 0.1.2',
      onBack: () {},
      onPairAgain: () {},
      onForget: onForget,
      onLabels: (_) {},
      onTerminalView: (_) {},
      onTheme: (_) {},
        onKeepAwake: (_) {},
      onNotifyKind: (_, _) {},
      onAnswerWhileLocked: (_) {},
    );

/// Drags slowly enough that only the distance can count.
Future<void> _slowSwipe(WidgetTester tester, double dy) =>
    tester.timedDrag(find.byType(TextField), Offset(0, dy), const Duration(seconds: 1));

void main() {
  testWidgets('a sheet is mostly gone a fifth of the way into its exit', (tester) async {
    _phone(tester);
    const sheet = Key('sheet');
    await tester.pumpWidget(frame(Builder(
      builder: (context) => Center(
        child: GestureDetector(
          onTap: () => showModalBottomSheet<void>(
            context: context,
            sheetAnimationStyle: sheetMotion(context),
            builder: (_) => const SizedBox(key: sheet, height: 300),
          ),
          child: const Text('open'),
        ),
      ),
    )));
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    final open = tester.getTopLeft(find.byKey(sheet)).dy;

    Navigator.of(tester.element(find.byKey(sheet))).pop();
    await tester.pump();
    await tester.pump(AtMotion.tExit * 0.2);
    final hidden = (tester.getTopLeft(find.byKey(sheet)).dy - open) / 300;
    expect(hidden, greaterThan(0.5), reason: 'an exit moves at once; it does not wait, then drop');
  });

  testWidgets('a slow, firm swipe up opens the key tray, and the tray makes room over time', (tester) async {
    _phone(tester);
    final session = await _session();
    await tester.pumpWidget(frame(_raw(session)));
    await tester.pumpAndSettle();
    expect(find.text('Esc'), findsNothing);

    await _slowSwipe(tester, -30);
    await tester.pumpAndSettle();
    expect(find.text('Esc'), findsNothing, reason: 'a short slow swipe is not firm');

    await _slowSwipe(tester, -80);
    await tester.pump();
    await tester.pump(AtMotion.tEnter * 0.25);
    final tray = find.ancestor(of: find.text('Esc'), matching: find.byType(SizeTransition));
    final midway = tester.getSize(tray).height;
    await tester.pumpAndSettle();
    final full = tester.getSize(tray).height;
    expect(midway, greaterThan(0));
    expect(midway, lessThan(full), reason: 'the tray grows in; it does not appear in one frame');

    await _slowSwipe(tester, 30);
    await tester.pumpAndSettle();
    expect(find.text('Esc'), findsNothing, reason: 'a slow swipe down closes it');
  });

  testWidgets('reduced motion: the key tray opens at once', (tester) async {
    _phone(tester);
    final session = await _session();
    await tester.pumpWidget(frame(_raw(session), still: true));
    await tester.pumpAndSettle();
    await _slowSwipe(tester, -80);
    await tester.pump();
    final tray = find.ancestor(of: find.text('Esc'), matching: find.byType(SizeTransition));
    final now = tester.getSize(tray).height;
    await tester.pumpAndSettle();
    expect(now, tester.getSize(tray).height);
  });

  testWidgets('Forget slides up; the scrim and a drag down cancel, Forget confirms', (tester) async {
    _phone(tester);
    var forgot = 0;
    await tester.pumpWidget(frame(_settings(() => forgot++)));
    await tester.pumpAndSettle();

    await tester.tap(find.text('Forget this machine'));
    await tester.pump();
    await tester.pump(AtMotion.tEnter * 0.25);
    final rising = tester.getTopLeft(find.text('Forget devbox?')).dy;
    await tester.pumpAndSettle();
    expect(rising, greaterThan(tester.getTopLeft(find.text('Forget devbox?')).dy), reason: 'it slides up');

    await tester.tapAt(const Offset(206, 40));
    await tester.pumpAndSettle();
    expect(find.text('Forget devbox?'), findsNothing);

    await tester.tap(find.text('Forget this machine'));
    await tester.pumpAndSettle();
    await tester.drag(find.text('Forget devbox?'), const Offset(0, 400));
    await tester.pumpAndSettle();
    expect(find.text('Forget devbox?'), findsNothing);
    expect(forgot, 0);

    await tester.tap(find.text('Forget this machine'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Forget'));
    await tester.pumpAndSettle();
    expect(forgot, 1);
  });

  Future<double> pairingDot(WidgetTester tester, {required bool still}) async {
    _phone(tester);
    await tester.pumpWidget(frame(
      ConnectScreen(pair: (_) async => const PairFailed(PairProblemKind.notACode), initial: ConnectState.pairing),
      still: still,
    ));
    await tester.pump(const Duration(milliseconds: 1400));
    final fade = find.ancestor(of: find.byType(StatusDot), matching: find.byType(FadeTransition)).first;
    return tester.widget<FadeTransition>(fade).opacity.value;
  }

  testWidgets('the pairing dot breathes', (tester) async {
    expect(await pairingDot(tester, still: false), lessThan(0.5));
  });

  testWidgets('reduced motion: the pairing dot holds still', (tester) async {
    expect(await pairingDot(tester, still: true), 1);
  });

  const sentAt = 1762880000;
  Widget zen(AppState state, {required bool still}) => frame(_terminal(state: state), still: still);
  AppState withTurns(AppState state, List<Turn> turns) =>
      reduce(state, ServerEvent(TurnsMsg(pane: 'w1:p1', from: 0, turns: turns)));
  ScrollPosition log(WidgetTester tester) =>
      tester.state<ScrollableState>(find.descendant(of: find.byType(LazyLog), matching: find.byType(Scrollable)).first).position;

  /// Share of the rise still to go a fifth of the way into a send.
  Future<double> riseLeftAfterAFifth(WidgetTester tester, {required bool still}) async {
    _phone(tester);
    final long = withTurns(_state(), [
      for (var i = 0; i < 12; i++) AgentTurn(text: 'reply $i\n\nmore\n\nmore', complete: true),
    ]);
    await tester.pumpWidget(zen(long, still: still));
    await tester.pumpAndSettle();
    final from = log(tester).pixels;
    await tester.pumpWidget(zen(promptSent(long, 'w1:p1', 'yes, flip it', sentAt), still: still));
    await tester.pump();
    await tester.pump(AtMotion.tEnter * 0.2);
    final mid = log(tester).pixels;
    await tester.pumpAndSettle();
    final to = log(tester).pixels;
    expect(to, greaterThan(from), reason: 'the new message is in view at the end');
    expect(to, log(tester).maxScrollExtent);
    return (to - mid) / (to - from);
  }

  testWidgets('a sent message: the conversation rises to make room, not in one frame', (tester) async {
    final left = await riseLeftAfterAFifth(tester, still: false);
    expect(left, greaterThan(0));
    expect(left, lessThan(1));
  });

  testWidgets('reduced motion: a sent message lands at once', (tester) async {
    expect(await riseLeftAfterAFifth(tester, still: true), 0);
  });

  /// The inked part of a message just sent, a fifth of the way into the sweep
  /// (decision 75: it reads as sent at tap, not when the host shows it).
  Future<Rect> inkedAfterAFifth(WidgetTester tester, {required bool still}) async {
    _phone(tester);
    final asked = withTurns(_state(), const [AgentTurn(text: 'want me to flip it?', complete: true)]);
    await tester.pumpWidget(zen(asked, still: still));
    await tester.pumpAndSettle();
    final sent = promptSent(asked, 'w1:p1', 'yes, flip it', sentAt);
    await tester.pumpWidget(zen(sent, still: still));
    await tester.pump(AtMotion.tEnter * 0.2);
    final wipe = find.byWidgetPredicate((w) => w is ClipRect && w.clipper is InkWipe);
    if (still) {
      expect(find.text('yes, flip it'), findsOneWidget);
      expect(wipe, findsNothing);
      return const Rect.fromLTRB(0, 0, 1, 1);
    }
    final clip = tester.renderObject<RenderClipRect>(wipe);
    final inked = clip.clipper!.getClip(clip.size);
    final size = clip.size;
    await tester.pumpAndSettle();

    // The host showing it draws the same filled block: nothing sweeps again.
    await tester.pumpWidget(zen(withTurns(sent, const [
      AgentTurn(text: 'want me to flip it?', complete: true),
      YouTurn(text: 'yes, flip it', at: sentAt + 1, answered: false),
    ]), still: still));
    await tester.pump(AtMotion.tEnter * 0.2);
    expect(wipe, findsNothing);
    expect(tester.widget<YouBlock>(find.widgetWithText(YouBlock, 'yes, flip it')).outlined, isFalse);
    return Rect.fromLTRB(inked.left / size.width, 0, inked.right / size.width, 1);
  }

  testWidgets('a sent message sweeps to ink from the right at once, not in one frame', (tester) async {
    final inked = await inkedAfterAFifth(tester, still: false);
    expect(inked.right, 1);
    expect(inked.left, greaterThan(0));
    expect(inked.left, lessThan(1));
  });

  testWidgets('zen: a prompt reads as sent at once and says sending only after 2 s (decision 75)', (tester) async {
    _phone(tester);
    final asked = withTurns(_state(), const [AgentTurn(text: 'want me to flip it?', complete: true)]);
    await tester.pumpWidget(zen(asked, still: true));
    await tester.pumpAndSettle();
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    await tester.pumpWidget(zen(promptSent(asked, 'w1:p1', 'yes, flip it', now), still: true));
    await tester.pump();
    final block = find.widgetWithText(YouBlock, 'yes, flip it');
    expect(tester.widget<YouBlock>(block).outlined, isFalse);
    expect(find.text('you · sending …'), findsNothing);
    await tester.pump(SlowSends.after + const Duration(milliseconds: 10));
    expect(find.text('you · sending …'), findsOneWidget);
    expect(tester.widget<YouBlock>(block).outlined, isFalse);
  });

  testWidgets('zen: a prompt that failed is outlined with its retry, as before', (tester) async {
    _phone(tester);
    final sent = promptSent(_state(), 'w1:p1', 'yes, flip it', sentAt);
    final failed = sent.copyWith(
        mutations: sent.mutations.update(sent.mutations.all.single.id, (m) => (m as PendingPrompt).failed('no link')));
    await tester.pumpWidget(zen(failed, still: true));
    await tester.pumpAndSettle();
    expect(tester.widget<YouBlock>(find.widgetWithText(YouBlock, 'you · not sent · no link · tap to resend')).outlined, isTrue);
  });

  testWidgets('reduced motion: a sent message is ink at once', (tester) async {
    expect(await inkedAfterAFifth(tester, still: true), const Rect.fromLTRB(0, 0, 1, 1));
  });
}
