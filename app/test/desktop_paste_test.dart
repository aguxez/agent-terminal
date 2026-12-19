import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:redil/design/tokens.dart';
import 'package:redil/native/fake_at_native.dart';
import 'package:redil/proto/json.dart';
import 'package:redil/proto/messages.dart';
import 'package:redil/screens/composer.dart';
import 'package:redil/screens/goal_view.dart';
import 'package:redil/screens/terminal.dart';
import 'package:redil/state/app_state.dart';
import 'package:redil/state/clipboard_image.dart';
import 'package:redil/state/media.dart';
import 'package:redil/state/settings.dart';

const _clipboardChannel = MethodChannel('redil/clipboard');

/// A 160x120 PNG.
final _png = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAKAAAAB4CAIAAAD6wG44AAABBklEQVR42u3cwQmAMAxA0Q7iAKWjOISXOrygO+gG4klC8uAPEPpugbRd56HENU8AWIAFWIAFWIAFGLAAC7AAC7B+At7nViHAgAEDBgwYMGDAgAEDBgwYsE2WAAuwAAuwAAMWYAEWYAEWYAEGLMACLMACLMACLMCABViABViABViAAQtwme51iRlgwIABCzBgwIABAwYMGDBgwIAFGDBgwIABAwYMGDBgwEoMPEbXS2GBP84PGDBgwIABAwYMGDBgwIABAxZgwIAVIMCABViABViABViAAQuwAAuwAAuwANcFdn3kt1kBFmABFmABFmDAAizAAizAAizAgAVYgAVYgAVYgAU4fw85W6O83JW1qwAAAABJRU5ErkJggg==',
);

const _welcome =
    r'{"type":"welcome","proto":1,"host":"devbox","session":"pi","mirror_argv":["redil","mirror","{pane}"]}';

const _zenFleet = r'''{"type":"fleet","revision":3,"workspaces":[
 {"id":"w1","label":"datfit","repo":"datfit","linked_worktree":false,"panes":[
   {"id":"w1:p1","tab":1,"kind":{"kind":"agent","harness":{"name":"hermes"},"status":"idle","completion_seq":12,"state_change_seq":40},"title":"Fix the build","size":{"cols":120,"rows":40},"seen":false}]}]}''';

const _goalLead = {'kind': 'agent', 'pane': 'w17:p1', 'profile': 'hermes'};

const _goalFleet = {
  'type': 'fleet',
  'revision': 3,
  'workspaces': [
    {
      'id': 'w17',
      'label': 'nails',
      'repo': 'nails',
      'linked_worktree': false,
      'path': '/home/aguxez/workspace/nails',
      'panes': [
        {
          'id': 'w17:p1',
          'tab': 1,
          'kind': {
            'kind': 'agent',
            'harness': {'name': 'hermes'},
            'status': 'working',
            'completion_seq': 1,
            'state_change_seq': 1,
          },
          'title': 'Send the reminder',
          'size': {'cols': 120, 'rows': 40},
          'seen': false,
          'member': {'lead': true},
        },
      ],
      'channel': {
        'id': 'nails',
        'on_hold': 0,
        'in_play': 1,
        'goals': [
          {
            'id': '23',
            'title': 'Reminder email before each booking',
            'state': 'working',
            'lead': _goalLead,
            'done': 1,
            'tasks': 3,
            'questions': <Object?>[],
          },
        ],
      },
    },
  ],
};

AppState _zenState() {
  var state = reduce(const AppState(), ServerEvent(ServerMsg.fromJson(jsonObject(_welcome))));
  state = reduce(state, ServerEvent(ServerMsg.fromJson(jsonObject(_zenFleet))));
  return reduce(state, const ConnectionEvent(Connection.live));
}

AppState _goalState() {
  var state = reduce(const AppState(), ServerEvent(ServerMsg.fromJson(jsonObject(_welcome))));
  state = reduce(state, ServerEvent(ServerMsg.fromJson(_goalFleet)));
  state = reduce(
    state,
    ServerEvent(ServerMsg.fromJson({
      'type': 'channel',
      'channel': 'nails',
      'from': 0,
      'start': true,
      'entries': [
        {
          'kind': 'goal',
          'id': '23',
          'by': {'kind': 'you'},
          'at': 100,
          'text': 'Reminder email before each booking',
          'state': 'working',
          'tasks': 3,
          'lead': _goalLead,
        },
      ],
    })),
  );
  return reduce(state, const ConnectionEvent(Connection.live));
}

void _mockClipboardImage(Map<String, Object?>? payload) {
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  messenger.setMockMethodCallHandler(_clipboardChannel, (call) async {
    if (call.method == 'readImage') return payload;
    return null;
  });
  addTearDown(() => messenger.setMockMethodCallHandler(_clipboardChannel, null));
}

void _mockClipboardText(String? text) {
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
    if (call.method == 'Clipboard.getData') {
      return text == null ? null : <String, Object?>{'text': text};
    }
    return null;
  });
  addTearDown(() => messenger.setMockMethodCallHandler(SystemChannels.platform, null));
}

Future<void> _sendCmdV(WidgetTester tester) async {
  await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
  await tester.sendKeyEvent(LogicalKeyboardKey.keyV);
  await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
  await tester.pumpAndSettle();
}

Future<void> _sendCtrlV(WidgetTester tester) async {
  await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
  await tester.sendKeyEvent(LogicalKeyboardKey.keyV);
  await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
  await tester.pumpAndSettle();
}

Widget _zenWidget(AppState state) => MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: ThemeData(fontFamily: AtFonts.sans, useMaterial3: false),
      home: Material(
        color: AtColors.bg,
        child: TerminalScreen(
          state: state,
          paneId: 'w1:p1',
          native: FakeAtNative(),
          initialView: TerminalView.zen,
          openRaw: (_) async => throw StateError('unused'),
          onSend: (_) => true,
          onSendMedia: (_, _) => true,
          onResend: (_) {},
          onDelete: (_) {},
          onAnswer: (_) {},
          onStop: () {},
          onBack: () {},
          onRetry: () {},
          onSwitch: (_) {},
        ),
      ),
    );

Widget _goalWidget(AppState state) => MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: ThemeData(fontFamily: AtFonts.sans, useMaterial3: false),
      home: Material(
        color: AtColors.bg,
        child: GoalScreen(
          state: state,
          workspaceId: 'w17',
          goalId: '23',
          onBack: () {},
          onOpenAgent: (_) {},
          onOpenTerminal: (_) {},
          onWatch: (_) {},
          onUnwatch: (_) {},
          onPost: (
            _,
            _, {
            required String thread,
            bool resume = false,
            String? agrees,
            HardLineAnswer? hardline,
            List<Attachment> media = const [],
            List<String> mentions = const [],
          }) =>
              true,
          onResume: (_, _) => true,
          onRetryPost: (_) {},
          onDeletePost: (_) {},
          onRetry: () {},
        ),
      ),
    );

void main() {
  group('readClipboardImage', () {
    test('returns ClipboardImage for a valid payload', () async {
      TestWidgetsFlutterBinding.ensureInitialized();
      _mockClipboardImage({'mimeType': 'image/png', 'bytes': _png});
      final img = await readClipboardImage();
      expect(img, isNotNull);
      expect(img!.mimeType, 'image/png');
      expect(img.bytes, _png);
    });

    test('returns null on null, invalid map, or empty bytes', () async {
      TestWidgetsFlutterBinding.ensureInitialized();
      _mockClipboardImage(null);
      expect(await readClipboardImage(), isNull);

      _mockClipboardImage({'mimeType': 'image/png', 'bytes': Uint8List(0)});
      expect(await readClipboardImage(), isNull);

      _mockClipboardImage({'mimeType': '', 'bytes': _png});
      expect(await readClipboardImage(), isNull);
    });

    test('returns null on MissingPluginException', () async {
      TestWidgetsFlutterBinding.ensureInitialized();
      expect(await readClipboardImage(), isNull);
    });
  });

  testWidgets('zen attaches clipboard image on Cmd+V on macOS', (tester) async {
    _mockClipboardImage({'mimeType': 'image/png', 'bytes': _png});
    await tester.pumpWidget(_zenWidget(_zenState()));
    await tester.tap(find.byType(TextField));
    await tester.pump();
    await _sendCmdV(tester);
    expect(find.byType(AttachedStrip), findsOneWidget);
  }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

  testWidgets('goal attaches clipboard image on Cmd+V on macOS', (tester) async {
    _mockClipboardImage({'mimeType': 'image/png', 'bytes': _png});
    await tester.pumpWidget(_goalWidget(_goalState()));
    await tester.tap(find.byType(TextField));
    await tester.pump();
    await _sendCmdV(tester);
    expect(find.byType(AttachedStrip), findsOneWidget);
  }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

  testWidgets('zen attaches clipboard image on Ctrl+V on Linux', (tester) async {
    _mockClipboardImage({'mimeType': 'image/png', 'bytes': _png});
    await tester.pumpWidget(_zenWidget(_zenState()));
    await tester.tap(find.byType(TextField));
    await tester.pump();
    await _sendCtrlV(tester);
    expect(find.byType(AttachedStrip), findsOneWidget);
  }, variant: TargetPlatformVariant.only(TargetPlatform.linux));

  testWidgets('Cmd+V falls back to pasting text when clipboard has no image', (tester) async {
    _mockClipboardImage(null);
    _mockClipboardText('pasted text');
    await tester.pumpWidget(_zenWidget(_zenState()));
    await tester.tap(find.byType(TextField));
    await tester.pump();
    await _sendCmdV(tester);
    final field = tester.widget<TextField>(find.byType(TextField));
    expect(field.controller?.text, 'pasted text');
    expect(find.byType(AttachedStrip), findsNothing);
  }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

  testWidgets('oversized clipboard image shows too-big note in goal', (tester) async {
    _mockClipboardImage({'mimeType': 'image/png', 'bytes': Uint8List(fileMax + 1)});
    await tester.pumpWidget(_goalWidget(_goalState()));
    await tester.tap(find.byType(TextField));
    await tester.pump();
    await _sendCmdV(tester);
    expect(find.byType(AttachedStrip), findsNothing);
    expect(find.byType(FileNote), findsOneWidget);
  }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

  testWidgets('does not attach when readOnly or onInsert is null', (tester) async {
    var inserted = false;
    final focusReadOnly = FocusNode();
    addTearDown(focusReadOnly.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: Material(
          child: ComposerRow(
            controller: TextEditingController(),
            focus: focusReadOnly,
            enter: const EnterSlot(onSend: null),
            readOnly: true,
            onInsert: (_) => inserted = true,
            readClipboard: () async => ClipboardImage(mimeType: 'image/png', bytes: _png),
          ),
        ),
      ),
    );
    focusReadOnly.requestFocus();
    await tester.pump();
    await _sendCmdV(tester);
    expect(inserted, isFalse);

    final focusNoInsert = FocusNode();
    addTearDown(focusNoInsert.dispose);
    var calledReader = false;
    await tester.pumpWidget(
      MaterialApp(
        home: Material(
          child: ComposerRow(
            controller: TextEditingController(),
            focus: focusNoInsert,
            enter: const EnterSlot(onSend: null),
            onInsert: null,
            readClipboard: () async {
              calledReader = true;
              return ClipboardImage(mimeType: 'image/png', bytes: _png);
            },
          ),
        ),
      ),
    );
    focusNoInsert.requestFocus();
    await tester.pump();
    await _sendCmdV(tester);
    expect(calledReader, isFalse);
  }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));
}
