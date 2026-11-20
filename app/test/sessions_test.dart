import 'dart:typed_data';

import 'package:agent_terminal/app_controller.dart';
import 'package:agent_terminal/design/tokens.dart';
import 'package:agent_terminal/native/fake_at_native.dart';
import 'package:agent_terminal/pairing/pair_store.dart';
import 'package:agent_terminal/pairing/saved_pairing.dart';
import 'package:agent_terminal/proto/messages.dart';
import 'package:agent_terminal/screens/sessions_sheet.dart';
import 'package:agent_terminal/state/app_state.dart';
import 'package:agent_terminal/state/settings.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'support/fake_gateway.dart';

String _welcome(String session) => '{"type":"welcome","proto":1,"host":"devbox","session":"$session",'
    '"mirror_argv":["/home/u/.local/bin/agent-terminal-host","mirror","{pane}","--session","$session"],"launchers":[]}';

/// One workspace per session, its pane numbered like every other session's first.
String _fleet(String label) => '{"type":"fleet","revision":1,"workspaces":[{"id":"w1","label":"$label",'
    '"repo":null,"linked_worktree":false,"path":"/home/u/$label","panes":['
    '{"id":"w1:p1","tab":1,"kind":{"kind":"agent","harness":{"name":"hermes"},"status":"blocked",'
    '"completion_seq":0,"state_change_seq":4},"title":"","size":null,"seen":false}]}]}';

const _sessions = '{"type":"sessions","sessions":['
    '{"name":"at-voice-lab","workspaces":2,"agents":0,"blocked":0},'
    '{"name":"pi","workspaces":6,"agents":7,"blocked":1}]}';

SavedPairing _pairing(int port) => SavedPairing(
      host: 'devbox',
      addr: '127.0.0.1:7322',
      serverKey: 'k4qDUOVAGX3xoOykwJQ2+Jc+kOuvNuCK+obw4QIrpMA=',
      session: 'pi',
      gatewayPort: port,
      deviceKeyPkcs8: Uint8List.fromList(List<int>.filled(32, 7)),
      devicePublicKey: 'ZmFrZQ==',
      clientId: 'client',
      deviceName: 'Pixel',
      pairedAt: DateTime.now(),
    );

Future<void> _until(bool Function() done, {int ms = 3000}) async {
  final end = DateTime.now().add(Duration(milliseconds: ms));
  while (!done()) {
    if (DateTime.now().isAfter(end)) throw StateError('condition not met in ${ms}ms');
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
}

/// A host serving pi and at-voice-lab; a session it doesn't run gets pi, as the real one does.
Future<FakeGateway> _host() async {
  final gw = await FakeGateway.start();
  gw.helloFor = (hello) => switch (hello.session) {
        'at-voice-lab' => (_welcome('at-voice-lab'), _fleet('notes')),
        _ => (_welcome('pi'), _fleet('nails')),
      };
  gw.sessionsLine = _sessions;
  return gw;
}

Future<(AppController, FakeAtNative)> _boot(FakeGateway gw, SettingsStore settings) async {
  final native = FakeAtNative(forwardTarget: ('127.0.0.1', gw.port));
  final controller = AppController(
    native: native,
    pairStore: MemoryPairStore(_pairing(gw.port)),
    settingsStore: settings,
  );
  await controller.boot();
  await _until(() => controller.state.connection == Connection.live);
  await Future<void>.delayed(const Duration(milliseconds: 200));
  await _until(() => controller.state.connection == Connection.live && controller.state.hasFleet);
  return (controller, native);
}

void main() {
  test('the host lists its sessions on request', () async {
    final gw = await _host();
    final (controller, native) = await _boot(gw, MemorySettingsStore());
    expect(controller.listSessions(), isTrue);
    await _until(() => controller.state.sessions != null);
    expect(controller.state.sessions!.map((s) => s.name), ['at-voice-lab', 'pi']);
    controller.dispose();
    native.dispose();
    await gw.stop();
  });

  test('switching redials for the other session, leaves the old one behind and is remembered', () async {
    final gw = await _host();
    final settings = MemorySettingsStore();
    final (controller, native) = await _boot(gw, settings);
    controller.watch('w1:p1');
    expect(controller.state.workspaces.single.label, 'nails');

    expect(controller.switchSession('at-voice-lab'), isTrue);
    expect(controller.state.sessionSwitch, isA<SwitchSent>());
    await _until(() => controller.state.session == 'at-voice-lab' && controller.state.fleetKnown);

    expect(gw.hellos.last.session, 'at-voice-lab');
    expect(controller.state.sessionSwitch, isNull);
    expect(controller.state.workspaces.single.label, 'notes');
    // w1:p1 was pi's pane; the same id in at-voice-lab is another agent, never resumed
    expect(gw.received.whereType<Watch>(), hasLength(1));
    expect(controller.state.mirrorArgv, contains('at-voice-lab'));
    expect((await settings.read()).lastSession, {_pairing(gw.port).id: 'at-voice-lab'});
    controller.dispose();
    native.dispose();

    // the next start asks for the session left open
    final (again, native2) = await _boot(gw, settings);
    expect(gw.hellos.last.session, 'at-voice-lab');
    expect(again.state.session, 'at-voice-lab');
    again.dispose();
    native2.dispose();
    await gw.stop();
  });

  test('host switches discard watches and remember sessions independently', () async {
    final gw = await _host();
    final other = await _host();
    final first = _pairing(gw.port);
    final second = _pairing(other.port);
    final store = MemoryPairStore();
    await store.write(second);
    await store.write(first);
    final settings = MemorySettingsStore(const Settings(lastSession: {'devbox': 'at-voice-lab'}));
    final native = FakeAtNative(connectDelay: Duration.zero);
    final controller = AppController(native: native, pairStore: store, settingsStore: settings);
    addTearDown(() async {
      controller.dispose();
      native.dispose();
      await gw.stop();
      await other.stop();
    });

    await controller.boot();
    await _until(() => controller.state.fleetKnown);
    expect(controller.state.session, 'at-voice-lab');
    controller.watch('w1:p1');
    await _until(() => gw.received.whereType<Watch>().isNotEmpty);

    await controller.switchHost(second);
    expect(controller.state.workspaces, isEmpty);
    expect(controller.watches('w1:p1'), isFalse);
    await _until(() => controller.state.fleetKnown);
    expect(controller.state.session, 'pi');
    expect(other.received.whereType<Watch>(), isEmpty);
    expect(await store.readHosts(), [second, first]);

    await controller.switchHost(first);
    await _until(() => controller.state.fleetKnown);
    expect(gw.hellos.last.session, 'at-voice-lab');

    await controller.forget();
    await _until(() => controller.state.fleetKnown);
    expect(controller.state.session, 'pi');
    expect(await store.readHosts(), [second]);
  });

  test('a session that stopped meanwhile lands on the host\'s own and says so', () async {
    final gw = await _host();
    final settings = MemorySettingsStore();
    final (controller, native) = await _boot(gw, settings);
    expect(controller.switchSession('at-gone'), isTrue);
    await _until(() => controller.state.sessionSwitch is SwitchMissed);
    expect(controller.state.session, 'pi');
    expect((controller.state.sessionSwitch! as SwitchMissed).target, 'at-gone');
    expect((await settings.read()).lastSession, {_pairing(gw.port).id: 'pi'});
    controller.clearSessionSwitch();
    expect(controller.state.sessionSwitch, isNull);
    controller.dispose();
    native.dispose();
    await gw.stop();
  });

  test('a welcome from another session drops every pane, chat and question of the last one', () {
    const pane = Pane(
      id: 'w1:p1',
      tab: 1,
      kind: AgentKind(harness: HermesHarness(), status: AgentStatus.blocked, completionSeq: 0, stateChangeSeq: 4),
      title: '',
      size: null,
      seen: false,
    );
    final before = const AppState(session: 'pi', host: 'devbox', connection: Connection.live).copyWith(
      fleetKnown: true,
      workspaces: [
        const Workspace(id: 'w1', label: 'nails', repo: null, linkedWorktree: false, path: null, panes: [pane]),
      ],
      turns: {'w1:p1': const [AgentTurn(text: 'hi', complete: true)]},
      sessionSwitch: const SwitchSent('at-voice-lab'),
    );
    final after = reduce(
      before,
      const ServerEvent(Welcome(proto: 1, host: 'devbox', session: 'at-voice-lab', mirrorArgv: [], launchers: [])),
    );
    expect(after.session, 'at-voice-lab');
    expect(after.workspaces, isEmpty);
    expect(after.turns, isEmpty);
    expect(after.sessionSwitch, isNull);
    final same = reduce(
      before.copyWith(clearSessionSwitch: true),
      const ServerEvent(Welcome(proto: 1, host: 'devbox', session: 'pi', mirrorArgv: [], launchers: [])),
    );
    expect(same.turns, hasLength(1), reason: 'a redial into the same session keeps its chats');
  });

  group('sheet', () {
    AppState listed({SessionSwitch? sending, Connection connection = Connection.live}) =>
        AppState(host: 'devbox', session: 'pi', connection: connection).copyWith(
          fleetKnown: true,
          sessions: const [
            SessionSummary(name: 'at-voice-lab', workspaces: 2, agents: 0, blocked: 0),
            SessionSummary(name: 'pi', workspaces: 6, agents: 7, blocked: 1),
          ],
          sessionSwitch: sending,
        );

    Future<List<String>> pump(WidgetTester tester, AppState state, {bool Function(String)? onSwitch}) async {
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(body: SessionsSheet(state: state, onSwitch: onSwitch ?? (_) => true)),
      ));
      return tester.widgetList<Text>(find.byType(Text)).map((t) => t.data ?? '').toList();
    }

    testWidgets('the current session leads with its counts; the rest follow by name', (tester) async {
      final texts = await pump(tester, listed());
      expect(texts, [
        '// devbox',
        'pi', '6 workspaces · 7 agents · 1 needs you', 'current',
        'at-voice-lab', '2 workspaces · shells only', '›',
      ]);
    });

    testWidgets('a tap asks for that session and marks it switching', (tester) async {
      final asked = <String>[];
      await pump(tester, listed(), onSwitch: (name) {
        asked.add(name);
        return true;
      });
      await tester.tap(find.text('at-voice-lab'));
      expect(asked, ['at-voice-lab']);
      final texts = await pump(tester, listed(sending: const SwitchSent('at-voice-lab')));
      expect(texts, contains('switching …'));
    });

    testWidgets('offline, nothing can be switched to and the sheet says why', (tester) async {
      final asked = <String>[];
      final texts = await pump(tester, listed(connection: Connection.offline), onSwitch: (name) {
        asked.add(name);
        return true;
      });
      await tester.tap(find.text('at-voice-lab'));
      expect(asked, isEmpty);
      expect(texts, contains("// devbox is offline, so you can't switch now"));
    });

    testWidgets('a session that stopped is named', (tester) async {
      final texts = await pump(tester, listed(sending: const SwitchMissed('at-voice-lab')));
      expect(texts, contains("// at-voice-lab isn't running any more"));
    });

    testWidgets('screenshot', (tester) async {
      tester.view.physicalSize = const Size(412, 915);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: ThemeData(fontFamily: AtFonts.sans, useMaterial3: false),
        home: Material(
          color: AtColors.bg,
          child: Align(
            alignment: Alignment.bottomCenter,
            child: SizedBox(width: 412, child: SessionsSheet(state: listed(), onSwitch: (_) => true)),
          ),
        ),
      ));
      await tester.pumpAndSettle();
      await expectLater(find.byType(MaterialApp), matchesGoldenFile('../docs/screens/home-sessions.png'));
    });
  });
}
