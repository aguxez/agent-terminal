import 'dart:convert';

import 'package:redil/notify/permission.dart';
import 'package:redil/proto/messages.dart';
import 'package:redil/screens/settings.dart';
import 'package:redil/state/app_state.dart';
import 'package:redil/state/settings.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'support/frame.dart';

final class _BlockedNotifications implements NotificationPermission {
  int opened = 0;
  int asked = 0;

  @override
  NotificationPermissionStatus get status => NotificationPermissionStatus.blocked;

  @override
  Future<NotificationPermissionStatus> request() async {
    asked++;
    return status;
  }

  @override
  Future<void> openSettings() async => opened++;
}

/// The settings screen on a tall phone, so the whole list lays out. It draws
/// the settings it is handed and only records what the user asks for: putting
/// a change into effect is the app's job, not the screen's.
Widget _screen({
  Settings settings = const Settings(),
  NotificationPermission? notification,
  void Function(NotifyKind, bool)? onNotifyKind,
  ValueChanged<bool>? onAnswerWhileLocked,
}) =>
    frame(SettingsScreen(
      pairing: null,
      connection: Connection.live,
      settings: settings,
      buildInfo: 'osewa 0.1.2',
      onBack: () {},
      onPairAgain: () {},
      onForget: () {},
      onLabels: (_) {},
      onTerminalView: (_) {},
      onTheme: (_) {},
      onKeepAwake: (_) {},
      onNotifyKind: (kind, on) => onNotifyKind?.call(kind, on),
      onAnswerWhileLocked: (on) => onAnswerWhileLocked?.call(on),
      onDictation: (_) {},
      notification: notification ?? const AllowedNotifications(),
    ));

Finder _toggle(String label) => find.byWidgetPredicate(
      (w) => w is Semantics && w.properties.label == label && w.properties.toggled != null,
    );

bool _on(WidgetTester tester, String label) =>
    tester.widget<Semantics>(_toggle(label)).properties.toggled ?? false;

const _names = ['Approvals', 'Questions', 'Channel holds', 'Passwords and codes', 'Failed turns', 'Finished goals', 'Answer while locked'];

void _tallPhone(WidgetTester tester) {
  tester.view.physicalSize = const Size(412, 1400);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
}

void main() {
  testWidgets('every kind is on by default, with the copy Open Design draws', (tester) async {
    _tallPhone(tester);
    final semantics = tester.ensureSemantics();
    await tester.pumpWidget(_screen());

    expect(find.text('// notifications'), findsOneWidget);
    for (final name in _names) {
      expect(find.text(name), findsOneWidget);
      expect(_on(tester, name), isTrue, reason: '$name is on until it is turned off');
    }
    expect(find.text('Allow or deny from the notification.'), findsNothing);
    expect(find.text('Pick an option or reply from the notification.'), findsNothing);
    expect(find.text('You type it in the app.'), findsOneWidget);
    expect(find.text('Tasks an agent holds for you.'), findsOneWidget);
    expect(find.text('An agent or a goal failed.'), findsOneWidget);
    expect(find.text('A goal its lead completed.'), findsOneWidget);
    expect(
      find.text('Passwords always open the app.'),
      findsOneWidget,
    );
    final rows = [for (final name in _names) tester.getTopLeft(find.text(name)).dy];
    expect(rows, orderedEquals([...rows]..sort()), reason: 'Channel holds sits after Questions (goal #1488 redraw)');
    semantics.dispose();
  });

  testWidgets('sections run machine, display, notifications, voice', (tester) async {
    _tallPhone(tester);
    await tester.pumpWidget(_screen());

    final tops = [
      for (final label in ['// machine', '// display', '// notifications', '// voice'])
        tester.getTopLeft(find.text(label)).dy,
    ];
    expect(tops, orderedEquals([...tops]..sort()), reason: '$tops');
  });

  testWidgets('turning a kind off asks for that kind alone', (tester) async {
    _tallPhone(tester);
    final semantics = tester.ensureSemantics();
    final asked = <(NotifyKind, bool)>[];
    final locked = <bool>[];
    await tester.pumpWidget(
      _screen(onNotifyKind: (kind, on) => asked.add((kind, on)), onAnswerWhileLocked: locked.add),
    );

    await tester.tap(_toggle('Questions'));
    await tester.pump();
    expect(asked, [(NotifyKind.questions, false)]);

    await tester.tap(_toggle('Answer while locked'));
    await tester.pump();
    expect(locked, [false]);
    semantics.dispose();
  });

  testWidgets('a kind the settings turned off draws off, and the others stay on', (tester) async {
    _tallPhone(tester);
    final semantics = tester.ensureSemantics();
    await tester.pumpWidget(_screen(
      settings: const Settings(
        notifyKinds: {NotifyKind.approvals, NotifyKind.secrets, NotifyKind.failed},
        answerWhileLocked: false,
      ),
    ));

    expect(_on(tester, 'Questions'), isFalse);
    expect(_on(tester, 'Approvals'), isTrue);
    expect(_on(tester, 'Answer while locked'), isFalse);
    semantics.dispose();
  });

  testWidgets('a blocked permission folds the kinds into one row that opens the OS page', (tester) async {
    final semantics = tester.ensureSemantics();
    final blocked = _BlockedNotifications();
    await tester.pumpWidget(_screen(notification: blocked));

    expect(find.text('// notifications'), findsOneWidget);
    expect(find.text('Off for this app'), findsOneWidget);
    expect(
      find.text("Blocked in the phone's settings."),
      findsOneWidget,
    );
    for (final name in _names) {
      expect(find.text(name), findsNothing, reason: '$name folds away');
    }
    await tester.ensureVisible(find.text('Open settings'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Open settings'));
    await tester.pumpAndSettle();
    expect(blocked.opened, 1);
    expect(blocked.asked, 0, reason: 'the section never asks on its own');
    semantics.dispose();
  });

  test('the kinds and Answer while locked survive a settings file', () {
    const before = Settings(notifyKinds: {NotifyKind.approvals, NotifyKind.secrets}, answerWhileLocked: false);
    final after = Settings.fromJson(jsonDecode(jsonEncode(before.toJson())) as Map<String, Object?>);
    expect(after.notifyKinds, {NotifyKind.approvals, NotifyKind.secrets});
    expect(after.answerWhileLocked, isFalse);
    expect(after.dictation, before.dictation, reason: 'the other settings ride along unchanged');
  });

  test('a settings file from before Finished goals has it on, and keeps what was off', () {
    final after = Settings.fromJson(const {'notify': ['approvals', 'questions', 'holds']});
    expect(after.notifyKinds, {NotifyKind.approvals, NotifyKind.questions, NotifyKind.holds, NotifyKind.done});
  });

  test('Finished goals turned off stays off', () {
    final off = Settings(notifyKinds: Settings.allNotifyKinds.difference({NotifyKind.done}));
    final after = Settings.fromJson(jsonDecode(jsonEncode(off.toJson())) as Map<String, Object?>);
    expect(after.notifyKinds, isNot(contains(NotifyKind.done)));
  });

  test('a settings file written before the section existed turns every kind on', () {
    final after = Settings.fromJson(const {'labels': true});
    expect(after.notifyKinds, Settings.allNotifyKinds);
    expect(after.answerWhileLocked, isTrue);
    expect(after.labelsOn, isTrue);
  });
}
