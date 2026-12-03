import 'dart:convert';
import 'dart:io';

import 'package:agent_terminal/app.dart';
import 'package:agent_terminal/app_controller.dart';
import 'package:agent_terminal/design/tokens.dart';
import 'package:agent_terminal/native/fake_at_native.dart';
import 'package:agent_terminal/pairing/pair_store.dart';
import 'package:agent_terminal/proto/messages.dart';
import 'package:agent_terminal/screen_awake.dart';
import 'package:agent_terminal/screens/canvas/canvas_desk.dart';
import 'package:agent_terminal/screens/canvas/canvas_foot.dart';
import 'package:agent_terminal/screens/canvas/canvas_surface.dart';
import 'package:agent_terminal/screens/canvas/canvas_note.dart';
import 'package:agent_terminal/screens/workspace_view.dart';
import 'package:agent_terminal/state/app_state.dart';
import 'package:agent_terminal/state/canvas_acts.dart';
import 'package:agent_terminal/state/canvas_aside.dart';
import 'package:agent_terminal/state/media.dart';
import 'package:agent_terminal/state/settings.dart';
import 'package:agent_terminal/voice/voice_input.dart';
import 'package:flutter/services.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'support/fake_gateway.dart';
import 'support/screen_helpers.dart';

const _welcome = '{"type":"welcome","proto":1,"host":"devbox","session":"pi","mirror_argv":["redil","mirror","{pane}"]}';

const _fleet = '{"type":"fleet","revision":3,"workspaces":[{"id":"w17","label":"nails","repo":"nails",'
    '"linked_worktree":false,"path":"/home/aguxez/workspace/nails","panes":[{"id":"w17:p1","tab":1,'
    '"kind":{"kind":"agent","harness":{"name":"hermes"},"status":"working","completion_seq":1,'
    '"state_change_seq":1},"title":"Lead","size":{"cols":120,"rows":40},"seen":false,"member":{"lead":true}}],'
    '"channel":{"id":"nails","on_hold":0,"in_play":0,"goals":[]}}]}';

const _log = '{"type":"channel","channel":"nails","from":0,"start":true,"entries":[]}';

const _empty = '{"type":"canvas","channel":"nails","canvas":{}}';

/// What a host from before the canvas answers, as the deployed one did.
final _tooOld = jsonEncode({
  'type': 'refused',
  'reason': 'unreadable message: unknown variant `add_note`, expected one of `hello`, `list_sessions`, `watch`, '
      '`post`, `resume` at line 1 column 18',
});

/// The host's answers to a note it takes: its id, then the canvas holding it.
List<String> _taken(AddNoteMsg note) => [
      jsonEncode({'type': 'canvas_acted', 'request': note.request, 'id': '90'}),
      jsonEncode({
        'type': 'canvas',
        'channel': 'nails',
        'canvas': {
          'notes': [
            {'id': '90', 'by': {'kind': 'you'}, 'at': 1795340100, 'text': note.text},
          ],
        },
      }),
    ];

final _photo = 'ab' * 32;

/// A canvas holding one note of yours, as the host named it 90, with a photo
/// when [pictured].
String _holding(String words, {bool pictured = false}) => jsonEncode({
      'type': 'canvas',
      'channel': 'nails',
      'canvas': {
        'notes': [
          {
            'id': '90',
            'by': {'kind': 'you'},
            'at': 1795340100,
            'text': words,
            if (pictured)
              'media': [
                {'id': _photo, 'kind': 'photo'},
              ],
          },
        ],
      },
    });

/// The host's answers to new words it puts on the note: its id, then the
/// canvas holding them.
List<String> _reworded(EditNoteMsg edit, {bool pictured = false}) => [
      jsonEncode({'type': 'canvas_acted', 'request': edit.request, 'id': edit.note}),
      _holding(edit.text, pictured: pictured),
    ];

/// Writes [words] over the note that reads [over]: a tap picks a note up and a
/// second writes in it, unless it did not go, when one does.
Future<void> _rewrite(WidgetTester tester, String over, String words, {int taps = 2}) async {
  for (var i = 0; i < taps; i++) {
    await tester.tap(_note(over));
    await _settle(tester);
  }
  await tester.enterText(find.descendant(of: find.byType(NoteTile), matching: find.byType(EditableText)), words);
  await tester.pump();
  FocusManager.instance.primaryFocus!.unfocus();
  await _settle(tester);
}

final class _Light implements ScreenLight {
  @override
  Future<void> keepOn({required bool on}) async {}
}

final class _NoShade extends FlutterLocalNotificationsPlatform {}

final class _Voice implements VoiceInput {
  @override
  Future<VoiceRefusal?> start() async => null;

  @override
  double get level => 0.4;

  @override
  Future<String> finish() async => 'ask about the gift cards';

  @override
  Future<void> cancel() async {}
}

/// The canvas's asks, bound to a real controller as the app binds them.
final class _Asks implements CanvasAsks {
  const _Asks(this.controller);

  final AppController controller;

  @override
  String? addNote(String text, {List<Attachment> media = const [], BroughtIn? brought, String? fileInto}) =>
      controller.addNote('nails', text, media: media, brought: brought, fileInto: fileInto);

  @override
  void forgetNote(String note) => controller.forgetNote(note);

  @override
  String? editNote(String note, String text, {List<Media> keep = const [], List<Attachment> media = const []}) =>
      controller.editNote('nails', note, text, keep: keep, media: media);

  @override
  void retryNote(String note, {String? text, List<Attachment> more = const [], Set<int> without = const {}}) =>
      controller.retryNote(note, text: text, more: more, without: without);

  @override
  void noteAct(List<String> notes, NoteAct act, {List<CanvasNote> kept = const []}) {}

  @override
  String? think(ThinkKind kind, List<String> notes) => null;

  @override
  String? retryThought(String thought, ThinkKind kind, List<String> notes) => null;

  @override
  void replyThought(String thought, String text) {}

  @override
  void goalAct(String goal, GoalAct act) {}

  @override
  void dismissRefusal(int request) {}
}

void _stubPlugins(WidgetTester tester) {
  final messenger = tester.binding.defaultBinaryMessenger;
  final folder = Directory.systemTemp.createTempSync('canvas-note-');
  const channels = ['com.llfbandit.app_links/messages', 'plugins.flutter.io/path_provider'];
  for (final channel in channels) {
    messenger.setMockMethodCallHandler(MethodChannel(channel), (_) async => folder.path);
  }
  messenger.setMockMethodCallHandler(const MethodChannel('com.fluttercandies/photo_manager'), (_) async => 0);
  const links = EventChannel('com.llfbandit.app_links/events');
  messenger.setMockStreamHandler(links, MockStreamHandler.inline(onListen: (_, _) {}));
  addTearDown(() {
    messenger.setMockStreamHandler(links, null);
    for (final channel in channels) {
      messenger.setMockMethodCallHandler(MethodChannel(channel), null);
    }
    folder.deleteSync(recursive: true);
  });
}

Future<void> _settle(WidgetTester tester) async {
  for (var i = 0; i < 6; i++) {
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 30)));
    await tester.pump(const Duration(milliseconds: 120));
  }
  await tester.pump(const Duration(seconds: 1));
}

/// Pumps until [done], however long the real socket takes under load.
Future<void> _wait(WidgetTester tester, bool Function() done) async {
  for (var i = 0; i < 200 && !done(); i++) {
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
    await tester.pump(const Duration(milliseconds: 50));
  }
  await _settle(tester);
  expect(done(), isTrue);
}

Future<void> _until(WidgetTester tester, Finder finder) => _wait(tester, () => finder.evaluate().isNotEmpty);

/// Whether the canvas draws [words] as the note the host named [id].
bool _drawnAs(WidgetTester tester, String words, String id) =>
    _note(words).evaluate().length == 1 && _card(tester, words).id == id;

Finder _note(String words) => find.byWidgetPredicate((widget) => widget is NoteTile && widget.card.text == words);

NoteCard _card(WidgetTester tester, String words) => tester.widget<NoteTile>(_note(words)).card;

/// The whole app on a fake host, in the nails workspace.
Future<FakeGateway> _inWorkspace(WidgetTester tester, void Function(FakeGateway gw) prepare) async {
  phone(tester);
  _stubPlugins(tester);
  final gw = (await tester.runAsync(() => FakeGateway.start(welcomeLine: _welcome, fleetLine: _fleet)))!;
  prepare(gw);
  final native = FakeAtNative(forwardTarget: ('127.0.0.1', gw.port));
  addTearDown(() async {
    native.dispose();
    await gw.stop();
  });
  await tester.pumpWidget(AgentTerminalApp(
    native: native,
    pairStore: MemoryPairStore(pairing(gw.port)),
    settingsStore: MemorySettingsStore(),
    screenLight: _Light(),
  ));
  await _until(tester, find.text('nails'));
  expect(tester.takeException(), anyOf(isNull, isA<SocketException>()));
  await tester.tap(find.text('nails').first);
  await _until(tester, find.byType(WorkspaceScreen));
  await _until(tester, find.text('Add a note'));
  return gw;
}

/// A point of the canvas with nothing on it, to rest a finger on.
Offset _bare(WidgetTester tester) {
  final surface = tester.widget<CanvasSurface>(find.byType(CanvasSurface));
  final canvas = tester.getRect(find.byType(CanvasSurface));
  final layout = surface.controller.layout;
  final taken = [...layout.notes.values, ...layout.regions.values, ...layout.agents.values, ...layout.thoughts.values, ?layout.pileRect];
  for (var down = canvas.height / 2; down > 80; down -= 20) {
    for (var across = canvas.width / 2; across > 40; across -= 20) {
      final world = surface.controller.camera.value.toWorld(Offset(across, down));
      if (!taken.any((rect) => rect.inflate(30).contains(world))) return canvas.topLeft + Offset(across, down);
    }
  }
  throw StateError('no bare canvas');
}

Future<void> _type(WidgetTester tester, String words) async {
  // The canvas's key, which only a keyboard or a screen reader presses.
  tester.widget<TextKey>(find.widgetWithText(TextKey, 'Add a note')).onTap!();
  await _settle(tester);
  await tester.enterText(find.descendant(of: find.byType(NoteTile), matching: find.byType(EditableText)), words);
  await tester.pump();
  FocusManager.instance.primaryFocus!.unfocus();
  await _settle(tester);
}

void main() {
  setUp(() => FlutterLocalNotificationsPlatform.instance = _NoShade());

  testWidgets('a typed note is asked of the host and stays drawn once the host has it', (tester) async {
    final gw = await _inWorkspace(tester, (gw) {
      gw.channelFor = (_) => [_log, _empty];
      gw.noteFor = _taken;
    });

    await _type(tester, 'Waitlist');
    await _wait(tester, () => _drawnAs(tester, 'Waitlist', '90'));

    final asked = gw.received.whereType<AddNoteMsg>().single;
    expect((asked.channel, asked.text), ('nails', 'Waitlist'));
    expect(_card(tester, 'Waitlist').unsent, isFalse);
  });

  testWidgets('a note a host too old for it refuses stays on the canvas unsent, and a tap sends it again', (tester) async {
    final gw = await _inWorkspace(tester, (gw) {
      gw.channelFor = (_) => [_log];
      gw.noteFor = (_) => [_tooOld];
    });

    await _type(tester, 'Waitlist');
    await _until(tester, find.text('// not sent · text kept'));

    expect(gw.received.whereType<AddNoteMsg>(), hasLength(1));
    expect(_card(tester, 'Waitlist').unsent, isTrue);

    gw.noteFor = _taken;
    await tester.tap(_note('Waitlist'));
    await _settle(tester);
    FocusManager.instance.primaryFocus!.unfocus();
    await _wait(tester, () => _drawnAs(tester, 'Waitlist', '90'));

    expect([for (final asked in gw.received.whereType<AddNoteMsg>()) asked.text], ['Waitlist', 'Waitlist']);
    expect(_card(tester, 'Waitlist').unsent, isFalse);
  });

  for (final pictured in [false, true]) {
    testWidgets('editing a note ${pictured ? 'with a photo' : 'of words'} changes that card where it stands and makes no other',
        (tester) async {
      // What it draws asks for a preview, which no later test should send.
      addTearDown(mediaPreviews.clear);
      final gw = await _inWorkspace(tester, (gw) {
        gw.channelFor = (_) => [_log, _holding('Waitlist', pictured: pictured)];
        gw.editFor = (edit) => _reworded(edit, pictured: pictured);
      });
      await _until(tester, _note('Waitlist'));
      final surface = tester.widget<CanvasSurface>(find.byType(CanvasSurface));
      final stood = surface.controller.layout.notes['90']!.topLeft;

      await _rewrite(tester, 'Waitlist', 'Waitlist by text');
      await _wait(tester, () => _drawnAs(tester, 'Waitlist by text', '90'));

      final asked = gw.received.whereType<EditNoteMsg>().single;
      expect((asked.channel, asked.note, asked.text), ('nails', '90', 'Waitlist by text'));
      expect(asked.keep, [if (pictured) _photo]);
      expect(asked.media, isEmpty);
      expect(gw.received.whereType<AddNoteMsg>(), isEmpty);
      expect(gw.received.whereType<NoteActMsg>(), isEmpty);
      expect(find.byType(NoteTile), findsOneWidget);
      expect(surface.controller.layout.notes.keys, ['90']);
      expect(surface.controller.layout.notes['90']!.topLeft, stood);
      expect(_card(tester, 'Waitlist by text').unsent, isFalse);
    });
  }

  testWidgets('new words a host too old for them refuses stay on the one card, and go again from it', (tester) async {
    final gw = await _inWorkspace(tester, (gw) {
      gw.channelFor = (_) => [_log, _holding('Waitlist')];
      gw.editFor = (_) => [_tooOld.replaceFirst('`add_note`', '`edit_note`')];
    });
    await _until(tester, _note('Waitlist'));

    await _rewrite(tester, 'Waitlist', 'Waitlist by text');
    await _until(tester, find.text('// not sent · text kept'));
    expect(find.byType(NoteTile), findsOneWidget);
    expect(_card(tester, 'Waitlist by text').id, '90');

    gw.editFor = _reworded;
    await _rewrite(tester, 'Waitlist by text', 'Waitlist by post', taps: 1);
    await _wait(tester, () => _drawnAs(tester, 'Waitlist by post', '90'));

    expect([for (final asked in gw.received.whereType<EditNoteMsg>()) (asked.note, asked.text)],
        [('90', 'Waitlist by text'), ('90', 'Waitlist by post')]);
    expect(gw.received.whereType<AddNoteMsg>(), isEmpty);
    expect(gw.received.whereType<NoteActMsg>(), isEmpty);
    expect(find.byType(NoteTile), findsOneWidget);
    expect(_card(tester, 'Waitlist by post').unsent, isFalse);
  });

  test('words typed over a note that has not left the phone go with it, as one note', () async {
    final gw = await FakeGateway.start(welcomeLine: _welcome, fleetLine: _fleet);
    gw.channelFor = (_) => [_log, _empty];
    gw.noteFor = _taken;
    final native = FakeAtNative(forwardTarget: ('127.0.0.1', gw.port));
    final controller = AppController(native: native, pairStore: MemoryPairStore(pairing(gw.port)), settingsStore: MemorySettingsStore());
    addTearDown(() async {
      controller.dispose();
      native.dispose();
      await gw.stop();
    });
    await controller.boot();
    controller.watchChannel('nails');

    final note = controller.addNote('nails', 'Waitlist')!;
    expect(controller.editNote('nails', note, 'Waitlist by text'), note);
    expect(controller.state.canvases['nails']?.notes.single.text, 'Waitlist by text');

    await until(() => gw.received.whereType<AddNoteMsg>().isNotEmpty, ms: 20000);
    // A send the link dropped under goes again, with the same words.
    expect({for (final asked in gw.received.whereType<AddNoteMsg>()) asked.text}, {'Waitlist by text'});
    expect(gw.received.whereType<EditNoteMsg>(), isEmpty);
  });

  testWidgets('a spoken note opens to be checked, is asked of the host and drawn', (tester) async {
    phone(tester);
    _stubPlugins(tester);
    final gw = (await tester.runAsync(() => FakeGateway.start(welcomeLine: _welcome, fleetLine: _fleet)))!;
    gw.channelFor = (_) => [_log, _empty];
    gw.noteFor = _taken;
    final native = FakeAtNative(forwardTarget: ('127.0.0.1', gw.port));
    final controller = AppController(native: native, pairStore: MemoryPairStore(pairing(gw.port)), settingsStore: MemorySettingsStore());
    addTearDown(() async {
      controller.dispose();
      native.dispose();
      await gw.stop();
    });
    await tester.runAsync(() async {
      await controller.boot();
      await until(() => controller.state.hasFleet && controller.state.connection == Connection.live, ms: 8000);
    });
    await tester.pumpWidget(MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: ThemeData(useMaterial3: false, fontFamily: AtFonts.sans),
      home: Material(
        color: AtColors.bg,
        child: ListenableBuilder(
          listenable: controller,
          builder: (_, _) => WorkspaceScreen(
            state: controller.state,
            workspaceId: 'w17',
            voice: _Voice(),
            asks: (_) => _Asks(controller),
            onDecide: (_) => true,
            onOpenTerminal: (_) {},
            onBack: () {},
            onOpenGoal: (_) {},
            onCorrect: (_, _, _) => true,
            onOpenAgent: (_) {},
            onWatch: controller.watchChannel,
            onUnwatch: controller.unwatchChannel,
            onPost: (_, _, {mentions = const [], media = const [], terms, notes = const []}) => true,
            onRetryPost: (_) {},
            onDeletePost: (_) {},
            onRetry: () {},
          ),
        ),
      ),
    ));
    await _until(tester, find.byType(CanvasSurface));
    await _settle(tester);

    final hold = await tester.startGesture(_bare(tester));
    await _settle(tester);
    await hold.up();
    await _until(tester, find.descendant(of: find.byType(NoteTile), matching: find.text('ask about the gift cards')));
    expect(find.byType(EditableText), findsWidgets);
    expect(gw.received.whereType<AddNoteMsg>(), isEmpty, reason: 'the words wait to be checked');

    FocusManager.instance.primaryFocus!.unfocus();
    await _wait(tester, () => _drawnAs(tester, 'ask about the gift cards', '90'));

    expect(gw.received.whereType<AddNoteMsg>().single.text, 'ask about the gift cards');
  });

  // The report: a note of words, edited to add a photo, left the note as it was
  // and made a second card, `// not sent · text kept`, with the words and photo.
  for (final (way, upload, edit) in <(String, String Function(UploadMsg), String Function(EditNoteMsg))>[
    (
      'a host too old for edits refuses',
      (chunk) => jsonEncode({'type': 'received', 'name': chunk.name, 'bytes': 3}),
      (_) => jsonEncode({'type': 'refused', 'reason': 'unreadable message: unknown variant `edit_note`, expected one of `hello`'}),
    ),
    (
      'the host fails',
      (chunk) => jsonEncode({'type': 'received', 'name': chunk.name, 'bytes': 3}),
      (asked) => jsonEncode({'type': 'canvas_act_failed', 'request': asked.request, 'reason': 'the board did not answer'}),
    ),
    (
      'whose photo does not upload',
      (chunk) => jsonEncode({'type': 'upload_failed', 'name': chunk.name, 'reason': 'disk full'}),
      (_) => jsonEncode({'type': 'refused', 'reason': 'never asked'}),
    ),
  ]) {
    test('a photo added to a note of words, that $way, stays on the one card and goes again from it', () async {
      const words = 'Pago de aspiradora 4blanc';
      final photo = Attachment(id: '22' * 32, ext: 'jpg', kind: MediaKind.photo, size: 3, read: () async => Uint8List(3));
      final gw = await FakeGateway.start(welcomeLine: _welcome, fleetLine: _fleet);
      gw.channelFor = (_) => [_log, _holding(words)];
      gw.uploadFor = (chunk) => [upload(chunk)];
      gw.editFor = (asked) => [edit(asked)];
      final native = FakeAtNative(forwardTarget: ('127.0.0.1', gw.port));
      final controller = AppController(native: native, pairStore: MemoryPairStore(pairing(gw.port)), settingsStore: MemorySettingsStore());
      addTearDown(() async {
        controller.dispose();
        native.dispose();
        await gw.stop();
      });
      await controller.boot();
      await until(() => controller.state.connection == Connection.live, ms: 8000);
      controller.watchChannel('nails');
      await until(() => controller.state.canvases['nails'] != null, ms: 8000);
      List<(String, String, String)> drawn() => [
            for (final note in viewOf(controller.state).canvases['nails']!.notes)
              (note.id, note.text, [for (final item in note.media) item.id].join(' ')),
          ];
      final one = [('90', words, photo.id)];

      expect(controller.editNote('nails', '90', words, media: [photo]), '90');
      expect(drawn(), one);
      await until(() => controller.state.canvasUnsent('nails').isNotEmpty, ms: 8000);
      expect(drawn(), one);
      expect(controller.state.canvasUnsent('nails'), {'90'});
      expect(controller.state.canvasUnsentEdits('nails'), {'90'});

      gw.uploadFor = (chunk) => [jsonEncode({'type': 'received', 'name': chunk.name, 'bytes': 3})];
      gw.editFor = (asked) => [
            jsonEncode({'type': 'canvas_acted', 'request': asked.request, 'id': asked.note}),
            jsonEncode({
              'type': 'canvas',
              'channel': 'nails',
              'canvas': {
                'notes': [
                  {
                    'id': '90',
                    'by': {'kind': 'you'},
                    'at': 1795340100,
                    'text': asked.text,
                    'media': [
                      {'id': photo.id, 'kind': 'photo'},
                    ],
                  },
                ],
              },
            }),
          ];
      controller.retryNote('90');
      await until(() => controller.state.mutations.of<CanvasMutation>().isEmpty, ms: 8000);

      expect(drawn(), one);
      final asked = gw.received.whereType<EditNoteMsg>().last;
      expect((asked.note, asked.text), ('90', words));
      expect(asked.keep, isEmpty);
      expect(asked.media, [photo.name]);
      expect(gw.received.whereType<AddNoteMsg>(), isEmpty);
      expect(gw.received.whereType<NoteActMsg>(), isEmpty);
    });
  }

  test('a second edit made before the first reached the host carries what the first picked', () async {
    final photo = Attachment(id: '22' * 32, ext: 'jpg', kind: MediaKind.photo, size: 3, read: () async => Uint8List(3));
    final gw = await FakeGateway.start(welcomeLine: _welcome, fleetLine: _fleet);
    gw.channelFor = (_) => [_log, _holding('Waitlist')];
    gw.uploadFor = (chunk) => [jsonEncode({'type': 'received', 'name': chunk.name, 'bytes': 3})];
    gw.editFor = (asked) => [jsonEncode({'type': 'canvas_act_failed', 'request': asked.request, 'reason': 'no'})];
    final native = FakeAtNative(forwardTarget: ('127.0.0.1', gw.port));
    final controller = AppController(native: native, pairStore: MemoryPairStore(pairing(gw.port)), settingsStore: MemorySettingsStore());
    addTearDown(() async {
      controller.dispose();
      native.dispose();
      await gw.stop();
    });
    await controller.boot();
    await until(() => controller.state.connection == Connection.live, ms: 8000);
    controller.watchChannel('nails');
    await until(() => controller.state.canvases['nails'] != null, ms: 8000);

    controller.editNote('nails', '90', 'Waitlist', media: [photo]);
    await until(() => controller.state.canvasUnsent('nails').isNotEmpty, ms: 8000);
    controller.editNote('nails', '90', 'Waitlist by text', keep: [photo.media]);
    await until(() => gw.received.whereType<EditNoteMsg>().length == 2, ms: 8000);

    final asked = gw.received.whereType<EditNoteMsg>().last;
    expect(asked.text, 'Waitlist by text');
    expect(asked.keep, isEmpty);
    expect(asked.media, [photo.name]);
    expect(controller.state.mutations.of<NoteEdit>(), hasLength(1));
    expect([for (final note in viewOf(controller.state).canvases['nails']!.notes) note.id], ['90']);
  });

  test('a note typed offline goes when devbox is back, and a host too old for it leaves it unsent', () async {
    final gw = await FakeGateway.start(welcomeLine: _welcome, fleetLine: _fleet);
    gw.channelFor = (_) => [_log];
    gw.noteFor = (_) => [_tooOld];
    final native = FakeAtNative(forwardTarget: ('127.0.0.1', gw.port));
    final controller = AppController(native: native, pairStore: MemoryPairStore(pairing(gw.port)), settingsStore: MemorySettingsStore());
    addTearDown(() async {
      controller.dispose();
      native.dispose();
      await gw.stop();
    });
    await controller.boot();
    controller.watchChannel('nails');

    final note = controller.addNote('nails', 'Waitlist')!;
    expect(controller.state.connection, isNot(Connection.live));
    expect(controller.state.canvases['nails']?.notes.single.text, 'Waitlist');

    // Long enough for one lost first attempt and its 5 s backoff.
    await until(() => controller.state.canvasUnsent('nails').contains(note), ms: 20000);
    expect(controller.state.canvases['nails']?.notes.single.text, 'Waitlist');
  });
}
