import 'dart:async';
import 'dart:convert';
import 'dart:ui' as ui;

import 'package:redil/design/motion.dart';
import 'package:redil/design/style.dart';
import 'package:redil/design/tokens.dart';
import 'package:redil/proto/json.dart';
import 'package:redil/proto/messages.dart';
import 'package:redil/screens/canvas/attention_dock.dart';
import 'package:redil/screens/canvas/canvas_brought.dart';
import 'package:redil/screens/canvas/canvas_desk.dart';
import 'package:redil/screens/canvas/canvas_foot.dart';
import 'package:redil/screens/canvas/canvas_gesture.dart';
import 'package:redil/screens/canvas/canvas_hold_ring.dart';
import 'package:redil/screens/canvas/canvas_over.dart';
import 'package:redil/screens/canvas/dock_panel.dart';
import 'package:redil/screens/canvas/canvas_head.dart';
import 'package:redil/screens/canvas/canvas_note.dart';
import 'package:redil/screens/canvas/canvas_sheets.dart';
import 'package:redil/screens/canvas/canvas_surface.dart';
import 'package:redil/screens/canvas/draw_pad.dart';
import 'package:redil/screens/canvas/goal_region.dart';
import 'package:redil/screens/composer.dart';
import 'package:redil/screens/connection_line.dart';
import 'package:redil/screens/level_route.dart';
import 'package:redil/screens/media_tiles.dart';
import 'package:redil/screens/menu_parts.dart';
import 'package:redil/screens/pending_post.dart';
import 'package:redil/screens/term_dials.dart';
import 'package:redil/screens/workspace_view.dart';
import 'package:redil/state/app_state.dart';
import 'package:redil/state/attach_files.dart';
import 'package:redil/state/canvas_aside.dart' show canvasAside, mediaName;
import 'package:redil/state/workspace_goals.dart';
import 'package:redil/state/canvas_acts.dart';
import 'package:redil/state/canvas_camera.dart';
import 'package:redil/state/goal_terms.dart';
import 'package:redil/state/media.dart';
import 'package:redil/state/term_dials.dart';
import 'package:redil/voice/voice_input.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

const _welcome =
    r'{"type":"welcome","proto":1,"host":"devbox","session":"pi","mirror_argv":["redil","mirror","{pane}"]}';

const _hermes = {'kind': 'agent', 'pane': 'w17:p1', 'profile': 'hermes'};

const _fleet = '{"type":"fleet","revision":3,"workspaces":[{"id":"w17","label":"nails","repo":"nails",'
    '"linked_worktree":false,"path":"/home/aguxez/workspace/nails","panes":[{"id":"w17:p1","tab":1,'
    '"kind":{"kind":"agent","harness":{"name":"hermes"},"status":"working","completion_seq":1,'
    '"state_change_seq":1},"title":"Lead","size":{"cols":120,"rows":40},"seen":false,"member":{"lead":true}}],'
    '"channel":{"id":"nails","on_hold":0,"in_play":2,"goals":[]}}]}';

Map<String, Object?> _logGoal(String id, String title, {String state = 'working', bool stalled = false}) => {
      'kind': 'goal',
      'id': id,
      'by': {'kind': 'you'},
      'at': 1795340000 + int.parse(id),
      'text': title,
      'state': state,
      'tasks': 0,
      'lead': _hermes,
      if (stalled) 'stalled': true,
    };

String _logOf(List<Map<String, Object?>> entries) =>
    jsonEncode({'type': 'channel', 'channel': 'nails', 'from': 0, 'start': true, 'entries': entries});

final _logged = [_logGoal('23', 'Reminder email before each booking'), _logGoal('24', 'Fix the footer', stalled: true)];

final _log = _logOf(_logged);

Map<String, Object?> _note(
  String id,
  String text, {
  Map<String, Object?>? brought,
  String? goal,
  List<Map<String, Object?>>? media,
}) =>
    {
      'id': id,
      'by': {'kind': 'you'},
      'at': 1795340100 + int.parse(id),
      'text': text,
      'brought': ?brought,
      'goal': ?goal,
      'media': ?media,
    };

final _pdfMedia = {
  'id': 'e0' * 32,
  'kind': 'file',
  'file': {'name': 'price-list.pdf', 'bytes': 3},
};

final _photoMedia = {'id': 'ab' * 32, 'kind': 'photo'};

final _photo = Attachment(id: '11' * 32, ext: 'jpg', kind: MediaKind.photo, size: 1, read: () async => Uint8List(1));

PickedFile _picked(String name, int size) => PickedFile(name: name, size: size, read: () async => Uint8List(3));

Map<String, Object?> _standing(
  String id,
  String title, {
  String state = 'working',
  int? finished,
  bool fresh = false,
  String? waits,
  bool stalled = false,
  int? parked,
}) =>
    {
      'id': id,
      'title': title,
      'state': state,
      'at': 1795340000,
      'moved_at': finished ?? 1795340000,
      'parked': ?parked,
      'finished_at': ?finished,
      if (fresh) 'fresh': true,
      'waits': ?waits,
      if (stalled) 'stalled': true,
    };

final _goals = [_standing('23', 'Reminder email before each booking'), _standing('24', 'Fix the footer', stalled: true)];

String _canvas({
  List<Map<String, Object?>> notes = const [],
  List<Map<String, Object?>>? goals,
  List<Map<String, Object?>> thoughts = const [],
}) =>
    jsonEncode({
      'type': 'canvas',
      'channel': 'nails',
      'canvas': {'goals': goals ?? _goals, 'notes': notes, 'thoughts': thoughts},
    });

ServerEvent _event(String line) => ServerEvent(ServerMsg.fromJson(jsonObject(line)));

AppState _state(String canvas, {String? log, String? fleet}) {
  var state = reduce(const AppState(), _event(_welcome));
  for (final line in [fleet ?? _fleet, log ?? _log, canvas]) {
    state = reduce(state, _event(line));
  }
  return reduce(state, const ConnectionEvent(Connection.live));
}

final _three = [_note('61', 'Staff photos on the team page'), _note('62', 'Gift cards'), _note('63', 'A no-show fee')];

typedef _Acted = ({List<String> notes, NoteAct act});

final class _Asks implements CanvasAsks {
  final added = <({String text, String? fileInto})>[];

  /// What each of [added] carried, and what a retry added.
  final carried = <List<Attachment>>[];
  final acted = <_Acted>[];
  final thought = <({ThinkKind kind, List<String> notes})>[];
  final retried = <String>[];
  final goals = <({String goal, GoalAct act})>[];
  final replies = <({String thought, String text})>[];
  int _next = 0;

  @override
  String? addNote(String text, {List<Attachment> media = const [], BroughtIn? brought, String? fileInto}) {
    added.add((text: text, fileInto: fileInto));
    carried.add(media);
    return 'p${++_next}';
  }

  final edited = <({String note, String text, List<String> keep})>[];

  @override
  String? editNote(String note, String text, {List<Media> keep = const [], List<Attachment> media = const []}) {
    edited.add((note: note, text: text, keep: [for (final item in keep) item.id]));
    carried.add(media);
    return media.isEmpty ? note : 'p${++_next}';
  }

  @override
  void noteAct(List<String> notes, NoteAct act, {List<CanvasNote> kept = const []}) =>
      acted.add((notes: notes, act: act));

  final forgotten = <String>[];

  @override
  void forgetNote(String note) => forgotten.add(note);

  /// What each retry took off.
  final taken = <Set<int>>[];

  @override
  void retryNote(String note, {String? text, List<Attachment> more = const [], Set<int> without = const {}}) {
    retriedNotes.add((note: note, text: text));
    taken.add(without);
    carried.add(more);
  }

  final retriedNotes = <({String note, String? text})>[];

  @override
  String? think(ThinkKind kind, List<String> notes) {
    thought.add((kind: kind, notes: notes));
    return 'p${++_next}';
  }

  @override
  String? retryThought(String thought, ThinkKind kind, List<String> notes) {
    retried.add(thought);
    return 'p${++_next}';
  }

  @override
  void replyThought(String thought, String text) => replies.add((thought: thought, text: text));

  @override
  void goalAct(String goal, GoalAct act) => goals.add((goal: goal, act: act));

  final linked = <({String a, String b, bool unlink})>[];

  @override
  void linkGoals(String a, String b, {bool unlink = false}) => linked.add((a: a, b: b, unlink: unlink));

  final dismissed = <int>[];

  @override
  void dismissRefusal(int request) => dismissed.add(request);
}

typedef _Sent = ({String text, List<String> notes, List<String> mentions, GoalTerms? terms});

const _keyboard = 320.0;

final class _Voice implements VoiceInput {
  final words = Completer<String>();
  int started = 0;
  int cancelled = 0;

  @override
  Future<VoiceRefusal?> start() async {
    started++;
    return null;
  }

  @override
  double get level => 0.5;

  @override
  Future<String> finish() => words.future;

  @override
  Future<void> cancel() async => cancelled++;
}

final class _Screen {
  final asks = _Asks();
  final memory = CanvasMemory();
  final sent = <_Sent>[];
  final remembered = <TermsChoice>[];
  bool accepts = true;
  TermsChoice? last;

  /// Whether the phone has the canvas's gestures still to learn.
  bool teach = false;
  int taught = 0;

  /// What the media sheet and Android's file picker give back.
  List<Attachment>? photos;
  Future<List<PickedFile>?> Function() files = () async => null;
  final opened = <String>[];
  final navigator = GlobalKey<NavigatorState>();
  int left = 0;
  bool pushed = false;
  VoiceInput? voice;

  Widget app(AppState state) => _shell(home: _workspace(state));

  Widget _shell({required Widget home}) => MaterialApp(
        navigatorKey: navigator,
        debugShowCheckedModeBanner: false,
        theme: ThemeData(useMaterial3: false, fontFamily: AtFonts.sans),
        home: home,
      );

  Widget _workspace(AppState state) => Material(
        color: AtColors.bg,
        child: WorkspaceScreen(
          state: state,
          workspaceId: 'w17',
          memory: memory,
          asks: (_) => asks,
          onDecide: (_) => true,
          onOpenTerminal: (_) {},
          onBack: () => navigator.currentState?.maybePop(),
          onOpenGoal: (goal) {
            opened.add(goal);
            _cover();
          },
          onCorrect: (_, _, _) => true,
          onOpenAgent: (_) => _cover(),
          onCanvasAgent: (_) {},
          onTerminate: (_, _) {},
          onWatch: (_) {},
          onUnwatch: (_) {},
          onPost: (_, text, {mentions = const [], terms, notes = const []}) {
            sent.add((text: text, notes: notes, mentions: mentions, terms: terms));
            return accepts;
          },
          terms: (_) => last,
          onTerms: (_, choice) => remembered.add(choice),
          pickMedia: (_, _) async => photos,
          pickFiles: () => files(),
          onRetryPost: (_) {},
          onDeletePost: (_) {},
          onRetry: () {},
          voice: voice,
          teach: teach,
          onTaught: () => taught++,
        ),
      );

  /// Something opens over the canvas, as in the app.
  void _cover() {
    if (!pushed) return;
    unawaited(navigator.currentState?.push(MaterialPageRoute<void>(builder: (_) => const Material())));
  }

  /// The canvas pushed over Home, so a Back that gets through leaves it; as a
  /// [level] it can be swiped away.
  Future<void> push(WidgetTester tester, AppState state, {bool level = false}) async {
    pushed = true;
    await tester.pumpWidget(_shell(home: const Material()));
    final route = level
        ? LevelRoute(page: (_) => _workspace(state), still: false)
        : MaterialPageRoute<void>(builder: (_) => _workspace(state));
    unawaited(navigator.currentState!.push(route).then((_) => left++));
    await tester.pumpAndSettle();
  }
}

Future<_Screen> _mount(
  WidgetTester tester,
  AppState state, {
  Size size = const Size(412, 915),
  bool teach = false,
  VoiceInput? voice,
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  final screen = _Screen()
    ..teach = teach
    ..voice = voice;
  await tester.pumpWidget(screen.app(state));
  await tester.pumpAndSettle();
  return screen;
}

Finder get _goalField => find.descendant(of: find.byType(TermDials), matching: find.byType(EditableText));

String _words(WidgetTester tester) => tester.widget<EditableText>(_goalField).controller.text;

bool _startable(WidgetTester tester) =>
    tester.widget<AtButton>(find.widgetWithText(AtButton, 'Start the goal')).onPressed != null;

CanvasDesk desk(WidgetTester tester, {bool offstage = false}) =>
    tester.widget<CanvasSurface>(find.byType(CanvasSurface, skipOffstage: !offstage)).desk;

Camera _camera(WidgetTester tester) => tester.widget<CanvasSurface>(find.byType(CanvasSurface)).controller.camera.value;

Finder _tile(String id) => find.byWidgetPredicate((widget) => widget is NoteTile && widget.card.id == id);

/// From a far view the pile flies to the loose notes, where they can be held.
Future<void> _toNotes(WidgetTester tester) async {
  if (find.text('// loose').evaluate().isNotEmpty) {
    await tester.tap(find.text('// loose'));
    await tester.pumpAndSettle();
  }
}

/// The key a keyboard or a screen reader adds a note with.
Future<void> _addNote(WidgetTester tester) async {
  tester.widget<TextKey>(find.widgetWithText(TextKey, 'Add a note')).onTap!();
  await tester.pumpAndSettle();
}

/// Long enough for a resting finger to take hold.
final _held = AtMotion.tHold + const Duration(milliseconds: 20);

Future<void> _hold(WidgetTester tester, String id) async {
  await tester.longPress(_tile(id));
  await tester.pumpAndSettle();
}

Future<_Screen> _pushed(WidgetTester tester, AppState state, {VoiceInput? voice, bool level = false}) async {
  tester.view.physicalSize = const Size(412, 915);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  final screen = _Screen()..voice = voice;
  await screen.push(tester, state, level: level);
  await _toNotes(tester);
  return screen;
}

Finder _fieldIn(String id) => find.descendant(of: _tile(id), matching: find.byType(EditableText));

bool _keyboardAsked(WidgetTester tester) => tester.testTextInput.isVisible;

/// A tap picks your note up and the next writes in it.
Future<void> _tapTwice(WidgetTester tester, String id) async {
  await tester.tap(_tile(id));
  await tester.pumpAndSettle();
  await tester.tap(_tile(id));
  await tester.pumpAndSettle();
}

/// What writing in a note does on a phone: the field, then the keyboard rises.
Future<void> _type(WidgetTester tester, String id, {String? words}) async {
  await _tapTwice(tester, id);
  tester.view.viewInsets = const FakeViewPadding(bottom: _keyboard);
  await tester.pumpAndSettle();
  if (words != null) await tester.enterText(_fieldIn(id), words);
  await tester.pumpAndSettle();
}

Future<void> _keyboardAway(WidgetTester tester) async {
  tester.view.viewInsets = FakeViewPadding.zero;
  await tester.pumpAndSettle();
}

/// A point of the canvas with nothing on it, higher up than [over] where given.
Offset _bareSpot(WidgetTester tester, {double? over}) {
  final canvas = tester.getRect(find.byType(CanvasSurface));
  final surface = tester.widget<CanvasSurface>(find.byType(CanvasSurface));
  final layout = surface.controller.layout;
  final camera = surface.controller.camera.value;
  final taken = [...layout.notes.values, ...layout.regions.values, ...layout.agents.values, ...layout.thoughts.values, ?layout.pileRect];
  final floating = [
    for (final type in [CanvasCard, BroughtButton, ShelfButton])
      for (final element in find.byType(type).evaluate()) tester.getRect(find.byElementPredicate((it) => it == element)),
  ];
  for (var down = canvas.height - 60; down > 80; down -= 20) {
    for (var across = canvas.width - 40; across > 40; across -= 20) {
      if (over != null && canvas.top + down > over - 20) continue;
      if (floating.any((rect) => rect.inflate(30).contains(canvas.topLeft + Offset(across, down)))) continue;
      final world = camera.toWorld(Offset(across, down));
      if (!taken.any((rect) => rect.inflate(30).contains(world))) return canvas.topLeft + Offset(across, down);
    }
  }
  throw StateError('no bare canvas');
}

/// Two taps on one spot, as quick as a double tap.
Future<void> _doubleTap(WidgetTester tester, Offset at) async {
  await tester.tapAt(at);
  await tester.pump(const Duration(milliseconds: 80));
  await tester.tapAt(at);
  await tester.pumpAndSettle();
}

Future<void> _back(WidgetTester tester) async {
  await tester.binding.handlePopRoute();
  await tester.pumpAndSettle();
}

final _asking = {
  'id': '80',
  'at': 1795340300,
  'kind': 'think',
  'notes': ['61'],
  'state': {'is': 'answered'},
  'by': {'kind': 'agent', 'pane': 'w17:p1', 'profile': 'hermes'},
  'said': [
    {'at': 1795340300, 'by': _hermes, 'kind': 'asks', 'text': 'Which page first?', 'choices': ['Booking']},
  ],
};

void main() {
  testWidgets('from far the loose notes are one pile; a tap flies to them and offers a sort', (tester) async {
    final notes = [for (var i = 40; i < 55; i++) _note('$i', 'Idea number $i about the booking page')];
    final screen = await _mount(tester, _state(_canvas(notes: notes)));

    expect(find.text('// loose'), findsOneWidget);
    expect(find.text('15 notes'), findsOneWidget);
    expect(find.text('sort these 15'), findsNothing);
    final far = _camera(tester).scale;
    expect(far, lessThan(0.85));

    await tester.tap(find.text('// loose'));
    await tester.pumpAndSettle();

    expect(_camera(tester).scale, 1);
    expect(find.text('sort these 15'), findsOneWidget);
    expect(screen.asks.added, isEmpty);
  });

  testWidgets('a trackpad pans the canvas with two fingers and zooms on a pinch', (tester) async {
    await _mount(tester, _state(_canvas(notes: [_note('1', 'One idea')])), size: const Size(1280, 820));
    final at = tester.getCenter(find.byType(CanvasSurface));
    final pad = TestPointer(9, PointerDeviceKind.trackpad);
    final before = _camera(tester);
    await tester.sendEventToBinding(pad.panZoomStart(at));
    await tester.sendEventToBinding(pad.panZoomUpdate(at, pan: const Offset(0, -40)));
    await tester.pump();
    final panned = _camera(tester);
    expect(panned.scale, before.scale);
    expect(panned.offset, isNot(before.offset));
    await tester.sendEventToBinding(pad.panZoomUpdate(at, pan: const Offset(0, -40), scale: 0.5));
    await tester.pump();
    expect(_camera(tester).scale, lessThan(before.scale));
    await tester.sendEventToBinding(pad.panZoomEnd());
    await tester.pumpAndSettle();
  });

  testWidgets('of 400 notes only those near the screen build, and a pan builds none of them again', (tester) async {
    final notes = [for (var i = 100; i < 500; i++) _note('$i', 'Idea number $i about the booking page')];
    await _mount(tester, _state(_canvas(notes: notes)));
    await _toNotes(tester);

    expect(find.byType(NoteTile).evaluate().length, lessThan(60));
    final before = tester.widget<NoteTile>(_tile('100'));

    final surface = tester.widget<CanvasSurface>(find.byType(CanvasSurface));
    // Far enough that others come into reach and the visible set changes.
    surface.controller.jump(surface.controller.camera.value.translated(const Offset(0, -220)));
    await tester.pump();

    expect(identical(tester.widget<NoteTile>(_tile('100')), before), isTrue);
    expect(find.byType(NoteTile).evaluate().length, lessThan(60));
  });

  testWidgets('a tap on bare canvas starts a note, kept when you tap away', (tester) async {
    final screen = await _mount(tester, _state(_canvas(notes: _three)));
    await _toNotes(tester);

    await _addNote(tester);
    await tester.enterText(find.descendant(of: _tile(draftNote), matching: find.byType(EditableText)), 'Waitlist');
    await tester.pump();
    FocusManager.instance.primaryFocus!.unfocus();
    await tester.pumpAndSettle();

    expect(screen.asks.added.single.text, 'Waitlist');
    expect(find.byType(ComposerRow), findsNothing, reason: 'notes are the only way to type on a canvas');
  });

  testWidgets('a note started over a goal is typed in sight, clear of the shelf button', (tester) async {
    final more = [for (var i = 30; i < 40; i++) '$i'];
    final goals = [
      ..._goals,
      for (final id in more) _standing(id, 'Goal $id'),
      _standing('19', 'Fix the double booking', state: 'done', finished: 1795340210),
    ];
    final log = _logOf([..._logged, for (final id in more) _logGoal(id, 'Goal $id')]);
    for (final far in [true, false]) {
      await _mount(tester, _state(_canvas(goals: goals), log: log));
      final surface = tester.widget<CanvasSurface>(find.byType(CanvasSurface));
      surface.controller.jump(far ? const Camera(scale: 0.5) : const Camera(offset: Offset(150, 0)));
      await tester.pump();

      await _addNote(tester);

      final canvas = tester.getRect(find.byType(CanvasSurface));
      final note = tester.getRect(_tile(draftNote));
      expect(canvas.expandToInclude(note), canvas, reason: 'far $far: $note in $canvas');
      expect(note.overlaps(tester.getRect(find.byType(ShelfButton))), isFalse, reason: 'far $far: $note');
      await tester.pumpWidget(const SizedBox());
    }
  });

  testWidgets('a second tap on your note edits it where it is', (tester) async {
    final screen = await _mount(tester, _state(_canvas(notes: _three)));
    await _toNotes(tester);

    await _tapTwice(tester, '62');
    await tester.enterText(find.descendant(of: _tile('62'), matching: find.byType(EditableText)), 'Gift cards by email');
    FocusManager.instance.primaryFocus!.unfocus();
    await tester.pumpAndSettle();

    final asked = screen.asks.edited.single;
    expect((asked.note, asked.text), ('62', 'Gift cards by email'));
    expect(asked.keep, isEmpty);
    expect(screen.asks.added, isEmpty);
  });

  group('the canvas line (goal #9379)', () {
    for (final width in [360.0, 412.0]) {
      testWidgets('at ${width.toInt()} wide it floats over the corners with sort and undo, and goes after 6 s', (tester) async {
        final goals = [..._goals, _standing('19', 'Fix the double booking', state: 'done', finished: 1795340210)];
        final notes = [
          for (var i = 40; i < 55; i++) _note('$i', 'Idea number $i about the booking page'),
          _note('90', 'Footer screenshot', brought: {'kind': 'text', 'waiting': true}),
        ];
        final screen = await _mount(
          tester,
          _state(_canvas(notes: notes, goals: goals)),
          size: Size(width, 780),
          teach: true,
          voice: _Voice(),
        );

        expect(find.text(canvasHint), findsOneWidget);
        expect(screen.taught, 1);
        expect(find.byType(CanvasFoot), findsNothing);
        final canvas = tester.getRect(find.byType(CanvasSurface));
        expect(canvas.bottom, 780, reason: 'nothing stands under the canvas');
        final shelf = tester.getRect(find.byType(ShelfButton));
        final brought = tester.getRect(find.byType(BroughtButton));
        expect(shelf.left, AtSpace.space3);
        expect(brought.right, width - AtSpace.space3);
        expect(brought.bottom, shelf.bottom);
        expect(brought.bottom, lessThanOrEqualTo(780 - 28));
        expect(tester.getRect(find.text(canvasHint)).bottom, lessThan(shelf.top));
        expect(tester.takeException(), isNull);
        await expectLater(find.byType(MaterialApp), matchesGoldenFile('canvas-line-${width.toInt()}.png'));

        await tester.pump(const Duration(seconds: 6));
        await tester.pumpAndSettle();
        expect(find.text(canvasHint), findsNothing);

        await _toNotes(tester);
        await _hold(tester, '40');
        await tester.tap(find.text('discard'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 600));
        desk(tester).offerSort(true);
        await tester.pump();
        for (final word in ['discarded 1', 'undo']) {
          final at = tester.getRect(find.text(word));
          expect(at.left, greaterThanOrEqualTo(0), reason: word);
          expect(at.right, lessThanOrEqualTo(width), reason: word);
          expect(at.bottom, lessThan(tester.getRect(find.byType(BroughtButton)).top), reason: word);
        }
        expect(tester.getRect(find.textContaining('sort these')).right, lessThanOrEqualTo(width));
        expect(tester.takeException(), isNull);
        await tester.pump(const Duration(seconds: 6));
        await tester.pumpAndSettle();
        expect(find.text('discarded 1'), findsNothing);
        expect(find.text('undo'), findsNothing);
        expect(screen.taught, 1);
      });
    }

    testWidgets('offline floats at the top of the canvas, clear of the lens', (tester) async {
      await _mount(tester, viewOf(_state(_canvas(notes: _three)).copyWith(connection: Connection.offline)));

      final canvas = tester.getRect(find.byType(CanvasSurface));
      final line = tester.getRect(find.byType(ConnectionLine));
      expect(line.top, closeTo(canvas.top + AtSpace.space3 + 1, 1));
      expect(canvas.bottom, 915);
      expect(tester.getRect(find.text('needs you')).top, greaterThan(line.bottom));
      expect(tester.takeException(), isNull);
      await expectLater(find.byType(MaterialApp), matchesGoldenFile('canvas-offline.png'));
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('a phone that was taught hears nothing', (tester) async {
      final screen = await _mount(tester, _state(_canvas(notes: _three)));

      expect(find.text(canvasHint), findsNothing);
      expect(screen.taught, 0);
    });

    testWidgets('a refused request floats there until a tap puts it away', (tester) async {
      var state = _state(_canvas(notes: _three));
      state = state.copyWith(
        mutations: state.mutations.add(GoalActing(id: 5, channel: 'nails', goal: '21', act: GoalAct.unpark, at: 1795347300, sent: true)),
      );
      state = reduce(state, const ServerEvent(CanvasActFailedMsg(request: 5, reason: 'goal #21 is not parked')));
      final screen = await _mount(tester, viewOf(state));

      final reason = find.text('goal #21 is not parked');
      expect(tester.getRect(reason).bottom, lessThan(915));
      expect(tester.getRect(find.byType(CanvasSurface)).bottom, 915);
      await tester.pump(const Duration(seconds: 20));
      expect(reason, findsOneWidget);
      await tester.tap(reason);
      await tester.pump();
      expect(screen.asks.dismissed, [5]);
    });
  });

  testWidgets('holding notes gathers them; the bar fits a 360px phone', (tester) async {
    await _mount(tester, _state(_canvas(notes: _three)), size: const Size(360, 740));
    await _toNotes(tester);

    await _hold(tester, '61');
    await _hold(tester, '62');

    expect(find.text('2 gathered'), findsOneWidget);
    final count = tester.getRect(find.text('2 gathered'));
    for (final word in ['add to goal…', 'discard', 'clear']) {
      final at = tester.getRect(find.text(word));
      expect(at.right, lessThanOrEqualTo(360), reason: word);
      expect(at.center.dy, closeTo(count.center.dy, 4), reason: word);
    }
    expect(tester.renderObject<RenderBox>(find.text('2 gathered')).size.width, greaterThan(60));
    expect(find.text('Think it through'), findsOneWidget);
    expect(find.text('Make a goal'), findsOneWidget);
    expect(tester.takeException(), isNull);

    await tester.tap(find.text('clear'));
    await tester.pumpAndSettle();
    expect(find.text('2 gathered'), findsNothing);
  });

  group('Make a goal (goal #8619)', () {
    Future<_Screen> gathered(WidgetTester tester, {AppState? state}) async {
      final screen = await _mount(tester, state ?? _state(_canvas(notes: _three)));
      await _toNotes(tester);
      await _hold(tester, '61');
      await _hold(tester, '62');
      await tester.tap(find.text('Make a goal'));
      await tester.pumpAndSettle();
      return screen;
    }

    testWidgets('opens New goal on the gathered words, and nothing is sent yet', (tester) async {
      final screen = await gathered(tester);

      expect(find.textContaining('new goal for nails · a lead plans it and starts the agents', findRichText: true),
          findsOneWidget);
      expect(_words(tester), 'Staff photos on the team page\nGift cards');
      for (final value in ['PR for review', 'on the branch', 'no rush']) {
        expect(find.text(value), findsOneWidget);
      }
      expect(_startable(tester), isTrue);
      expect(screen.sent, isEmpty);
      expect(find.textContaining('// goes with it'), findsNothing);
      expect(tester.takeException(), isNull);
      await expectLater(find.byType(MaterialApp), matchesGoldenFile('canvas-new-goal.png'));
    });

    testWidgets('joins the notes oldest first, however they stand on the canvas', (tester) async {
      final notes = [
        {..._note('61', 'Then the gift cards', media: [_pdfMedia]), 'at': 1795340900},
        {..._note('62', 'First the team page', media: [_photoMedia]), 'at': 1795340200},
      ];
      final screen = await gathered(tester, state: _state(_canvas(notes: notes)));
      final spots = tester.widget<CanvasSurface>(find.byType(CanvasSurface)).controller.layout.notes;
      final newer = spots['61']!.topLeft;
      final older = spots['62']!.topLeft;
      expect(newer.dy < older.dy || newer.dy == older.dy && newer.dx < older.dx, isTrue,
          reason: 'the newer note stands first');

      expect(_words(tester), 'First the team page\nThen the gift cards');
      expect(find.text('// goes with it · photo · price-list.pdf'), findsOneWidget);
      await tester.tap(find.text('Start the goal'));
      await tester.pumpAndSettle();

      expect(screen.sent.single.notes, ['62', '61']);
    });

    testWidgets("an agent's line takes its place by when it was said", (tester) async {
      final thought = {
        'id': '80',
        'at': 1795340300,
        'kind': 'think',
        'notes': ['60'],
        'state': {'is': 'answered'},
        'said': [
          {'at': 1795340400, 'by': _hermes, 'kind': 'option', 'text': 'Shoot them on Friday'},
        ],
      };
      final notes = [
        {..._note('61', 'Staff photos on the team page'), 'at': 1795340200},
        {..._note('62', 'Gift cards'), 'at': 1795340600},
      ];
      await _mount(tester, _state(_canvas(notes: notes, thoughts: [thought])));
      await _toNotes(tester);

      desk(tester).gather(['62', 't80.0', '61']);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Make a goal'));
      await tester.pumpAndSettle();

      expect(_words(tester), 'Staff photos on the team page\nShoot them on Friday\nGift cards');
    });

    testWidgets('Start the goal posts the edited words, the terms and the notes, and lets them go', (tester) async {
      final screen = await gathered(tester);

      await tester.enterText(_goalField, 'Refresh the team page, @hermes 01');
      await tester.tap(find.byKey(const ValueKey('dial done')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Start the goal'));
      await tester.pumpAndSettle();

      final sent = screen.sent.single;
      expect(sent.text, startsWith('Refresh the team page'));
      expect(sent.mentions, ['w17:p1']);
      expect(sent.notes, unorderedEquals(['61', '62']));
      final turned = turnDial(dialDefaults, TermGroup.done);
      expect(sent.terms?.done, turned.done);
      expect(screen.remembered, [turned]);
      expect(find.text('Start the goal'), findsNothing);
      expect(find.text('2 gathered'), findsNothing);
    });

    testWidgets('closing the sheet starts nothing and keeps the notes gathered', (tester) async {
      final screen = await gathered(tester);
      await tester.enterText(_goalField, 'Half a thought');
      await tester.tap(find.byKey(const ValueKey('dial done')));
      await tester.pumpAndSettle();

      await tester.tapAt(const Offset(200, 20));
      await tester.pumpAndSettle();

      expect(find.text('Start the goal'), findsNothing);
      expect(screen.sent, isEmpty);
      expect(screen.remembered, isEmpty);
      expect(find.text('2 gathered'), findsOneWidget);

      await tester.tap(find.text('Make a goal'));
      await tester.pumpAndSettle();
      expect(_words(tester), 'Staff photos on the team page\nGift cards', reason: 'the notes are read again');
      expect(find.text(dialOption(turnDial(dialDefaults, TermGroup.done), TermGroup.done).short), findsOneWidget,
          reason: 'the dials stay as turned');
    });

    testWidgets('with no words, or devbox gone while it is open, it cannot start', (tester) async {
      final screen = await gathered(tester);

      await tester.enterText(_goalField, '  ');
      await tester.pump();
      expect(_startable(tester), isFalse);
      await tester.enterText(_goalField, 'Gift cards');
      await tester.pump();
      expect(_startable(tester), isTrue);

      final away = reduce(_state(_canvas(notes: _three)), const ConnectionEvent(Connection.reconnecting));
      await tester.pumpWidget(screen.app(away));
      await tester.pumpAndSettle();
      expect(_startable(tester), isFalse);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pumpAndSettle();
      expect(screen.sent, isEmpty);
    });

    testWidgets("it starts on the workspace's last terms", (tester) async {
      final screen = await _mount(tester, _state(_canvas(notes: _three)));
      screen.last = const TermsChoice(done: DoneMeans.report, access: Access.full, backMinutes: null);
      await _toNotes(tester);
      await _hold(tester, '61');
      await tester.tap(find.text('Make a goal'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Start the goal'));
      await tester.pumpAndSettle();

      expect(screen.sent.single.terms?.done, DoneMeans.report);
      expect(screen.sent.single.terms?.access, Access.full);
    });

    testWidgets('what the gathered notes carry goes with the goal', (tester) async {
      final notes = [
        _note('61', 'New photos for the team page', media: [_photoMedia]),
        _note('62', '', media: [_pdfMedia]),
      ];
      final screen = await gathered(tester, state: _state(_canvas(notes: notes)));

      expect(_words(tester), 'New photos for the team page', reason: 'a note of only a file adds no words');
      expect(find.text('// goes with it · photo · price-list.pdf'), findsOneWidget);
      await tester.tap(find.text('Start the goal'));
      await tester.pumpAndSettle();

      expect(screen.sent.single.notes, unorderedEquals(['61', '62']));
    });

    testWidgets('an unavailable board holds the goal back', (tester) async {
      final failed = reduce(
        _state(_canvas(notes: _three)),
        _event('{"type":"channel_failed","channel":"nails","reason":"connection refused"}'),
      );
      await gathered(tester, state: failed);

      expect(_startable(tester), isFalse);
    });

    testWidgets('one that never left keeps the sheet, the words and the notes', (tester) async {
      final screen = await gathered(tester);
      screen.accepts = false;

      await tester.tap(find.text('Start the goal'));
      await tester.pumpAndSettle();

      expect(find.text('// not sent · text kept'), findsOneWidget);
      expect(_words(tester), contains('Gift cards'));
      expect(screen.remembered, isEmpty);
      await tester.tapAt(const Offset(200, 20));
      await tester.pumpAndSettle();
      expect(find.text('2 gathered'), findsOneWidget);
    });

    testWidgets('fits a 360px phone with large text and the keyboard up', (tester) async {
      await _mount(tester, _state(_canvas(notes: _three)), size: const Size(360, 640));
      tester.platformDispatcher.textScaleFactorTestValue = 1.6;
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      await _toNotes(tester);
      await _hold(tester, '61');
      await tester.tap(find.text('Make a goal'));
      await tester.pumpAndSettle();
      tester.view.viewInsets = const FakeViewPadding(bottom: 280);
      await tester.pumpAndSettle();

      await tester.ensureVisible(find.text('Start the goal'));
      await tester.pumpAndSettle();
      expect(tester.getRect(find.text('Start the goal')).bottom, lessThanOrEqualTo(640 - 280));
      expect(tester.takeException(), isNull);
    });
  });

  group('notes leave once they are used (goal #8941)', () {
    Map<String, Object?> thought({String kind = 'think', String state = 'thinking', List<Map<String, Object?>>? said}) => {
          'id': 'p1',
          'at': 1795340400,
          'kind': kind,
          'notes': ['61', '62'],
          'state': {'is': state, if (state == 'failed') 'reason': 'codex did not start'},
          'said': ?said,
        };

    AppState thinking(Map<String, Object?> standing) => _state(_canvas(notes: _three, thoughts: [standing]));

    PendingPost post({List<String> notes = const ['61', '62']}) =>
        PendingPost(request: 9, channel: 'nails', text: 'Refresh the team page', notes: notes);

    AppState posted([PendingPost? sent]) => postSent(_state(_canvas(notes: _three)), sent ?? post());

    Future<_Screen> onTheNotes(WidgetTester tester) async {
      final screen = await _mount(tester, _state(_canvas(notes: _three)));
      await _toNotes(tester);
      return screen;
    }

    void still(WidgetTester tester) {
      tester.platformDispatcher.accessibilityFeaturesTestValue = const FakeAccessibilityFeatures(disableAnimations: true);
      addTearDown(tester.platformDispatcher.clearAccessibilityFeaturesTestValue);
    }

    /// How opaque a tile is drawn, through every fade over it.
    double shown(WidgetTester tester, String id) => tester
        .widgetList<FadeTransition>(find.ancestor(of: _tile(id), matching: find.byType(FadeTransition)))
        .fold(1, (all, fade) => all * fade.opacity.value);

    final region = find.byType(StartingRegion);

    testWidgets('while they are thought through they are off the canvas, the reading card where the first was',
        (tester) async {
      final screen = await onTheNotes(tester);
      final first = tester.getTopLeft(_tile('61'));

      await tester.pumpWidget(screen.app(thinking(thought())));
      await tester.pumpAndSettle();

      expect(_tile('61'), findsNothing);
      expect(_tile('62'), findsNothing);
      expect(_tile('63'), findsOneWidget);
      expect(find.text('// reading 2 notes…'), findsOneWidget);
      expect(tester.getTopLeft(_tile('tp1.wait')), first);
    });

    testWidgets('they stay off under the answer, and a line of it still files them', (tester) async {
      final screen = await onTheNotes(tester);
      final answered = thought(state: 'answered', said: [
        {'at': 1795340401, 'by': _hermes, 'kind': 'option', 'text': 'Fold it into the reminder', 'goal': '23'},
      ]);

      await tester.pumpWidget(screen.app(thinking(answered)));
      await tester.pumpAndSettle();
      expect(_tile('61'), findsNothing);
      await tester.tap(find.text('Add to #23'));
      await tester.pumpAndSettle();

      expect(screen.asks.acted.single.notes, ['61', '62']);
      expect(screen.asks.acted.single.act, isA<FileNotes>());
    });

    testWidgets('a thought that failed or was discarded gives them back where they were', (tester) async {
      final screen = await onTheNotes(tester);
      final places = [for (final id in ['61', '62', '63']) tester.getTopLeft(_tile(id))];
      List<Offset> now() => [for (final id in ['61', '62', '63']) tester.getTopLeft(_tile(id))];

      await tester.pumpWidget(screen.app(thinking(thought())));
      await tester.pumpAndSettle();
      await tester.pumpWidget(screen.app(thinking(thought(state: 'failed'))));
      await tester.pumpAndSettle();
      expect(now(), places);
      expect(find.text("// it didn't think it through"), findsOneWidget);
      for (final id in ['61', '62', '63']) {
        expect(tester.getRect(_tile('tp1.failed')).overlaps(tester.getRect(_tile(id))), isFalse);
      }

      await tester.pumpWidget(screen.app(thinking(thought())));
      await tester.pumpAndSettle();
      await tester.pumpWidget(screen.app(_state(_canvas(notes: _three))));
      await tester.pumpAndSettle();
      expect(now(), places);
    });

    testWidgets('a sort leaves them where they are', (tester) async {
      final screen = await onTheNotes(tester);

      await tester.pumpWidget(screen.app(thinking(thought(kind: 'sort'))));
      await tester.pumpAndSettle();

      expect(_tile('61'), findsOneWidget);
      expect(_tile('62'), findsOneWidget);
    });

    testWidgets('they fade one after another in the order gathered, and come back the same way', (tester) async {
      final screen = await onTheNotes(tester);

      await tester.pumpWidget(screen.app(posted(post(notes: ['62', '61']))));
      await tester.pump();
      await tester.pump(AtMotion.tStagger);
      expect(shown(tester, '62'), lessThan(1));
      expect(shown(tester, '61'), 1);
      expect(shown(tester, '63'), 1);
      await tester.pump(AtMotion.tExit + AtMotion.tStagger);
      await tester.pump();
      expect(_tile('61'), findsNothing);
      expect(_tile('62'), findsNothing);

      await tester.pumpWidget(screen.app(posted(post(notes: ['62', '61']).failed('no link'))));
      await tester.pump();
      expect(shown(tester, '62'), 0);
      await tester.pump(AtMotion.tStagger);
      expect(shown(tester, '62'), greaterThan(0));
      expect(shown(tester, '61'), 0);
      await tester.pumpAndSettle();
      expect(shown(tester, '61'), 1);
    });

    testWidgets('with reduced motion they are gone, and back, at once', (tester) async {
      still(tester);
      final screen = await onTheNotes(tester);

      await tester.pumpWidget(screen.app(posted()));
      await tester.pump();
      expect(_tile('61'), findsNothing);
      expect(_tile('62'), findsNothing);

      await tester.pumpWidget(screen.app(posted(post().failed('no link'))));
      await tester.pump();
      expect(shown(tester, '61'), 1);
      expect(shown(tester, '62'), 1);
    });

    testWidgets('Start the goal takes them off and stands its region where they were, nothing over the foot',
        (tester) async {
      final screen = await onTheNotes(tester);
      await _hold(tester, '61');
      await _hold(tester, '62');
      await tester.tap(find.text('Make a goal'));
      await tester.pumpAndSettle();
      expect(_tile('61'), findsOneWidget, reason: 'the sheet only opened');
      await tester.tap(find.text('Start the goal'));
      await tester.pumpAndSettle();
      final controller = tester.widget<CanvasSurface>(find.byType(CanvasSurface)).controller;
      final first = controller.layout.notes['61']!;

      await tester.pumpWidget(screen.app(posted()));
      await tester.pumpAndSettle();

      expect(_tile('61'), findsNothing);
      expect(_tile('62'), findsNothing);
      expect(_tile('63'), findsOneWidget);
      expect(find.descendant(of: region, matching: find.text('// starting…')), findsOneWidget);
      expect(find.descendant(of: region, matching: find.text('Refresh the team page')), findsOneWidget);
      expect(find.byType(PendingPostBlock), findsNothing);
      final stands = controller.layout.regions['g9']!;
      expect(stands.overlaps(first), isTrue);
      expect(controller.layout.regions.values.where(stands.overlaps), hasLength(1));
    });

    testWidgets('the link dropping under it says it sends when back; one that did not go lets its notes go',
        (tester) async {
      final screen = await onTheNotes(tester);

      await tester.pumpWidget(screen.app(reduce(posted(), const ConnectionEvent(Connection.reconnecting))));
      await tester.pumpAndSettle();
      expect(find.text('// starting · sends when back'), findsOneWidget);
      expect(_tile('61'), findsNothing);

      await tester.pumpWidget(screen.app(posted(post().failed('no link'))));
      await tester.pumpAndSettle();
      expect(find.text('// not sent · text kept'), findsOneWidget);
      expect(find.text('Try again'), findsOneWidget);
      expect(find.text('Delete'), findsOneWidget);
      expect(_tile('61'), findsOneWidget);
      expect(_tile('62'), findsOneWidget);
      expect(tester.getRect(region).overlaps(tester.getRect(_tile('61'))), isFalse);
    });

    testWidgets("the host's goal takes the region's place without a second entrance", (tester) async {
      final screen = await onTheNotes(tester);
      await tester.pumpWidget(screen.app(posted()));
      await tester.pumpAndSettle();
      final stood = tester.getTopLeft(region);

      final named = reduce(posted(), const ServerEvent(PostedMsg(request: 9, id: '90')));
      var landed = reduce(named, _event(_logOf([..._logged, _logGoal('90', 'Refresh the team page')])));
      landed = reduce(landed, _event(_canvas(notes: [_three.last], goals: [..._goals, _standing('90', 'Refresh the team page')])));
      expect(landed.posts, isEmpty);
      await tester.pumpWidget(screen.app(landed));
      await tester.pump();

      final goal = find.byWidgetPredicate((widget) => widget is GoalRegion && widget.goal.id == '90');
      expect(region, findsNothing);
      expect(tester.getTopLeft(goal), stood);
      final fades = tester.widgetList<FadeTransition>(find.ancestor(of: goal, matching: find.byType(FadeTransition)));
      expect(fades.every((fade) => fade.opacity.value == 1), isTrue);
      await tester.pump(aeLight);
      await tester.pumpAndSettle();
    });

    testWidgets("a workspace whose first goal starts from every note it has keeps its canvas", (tester) async {
      final bare = _state(_canvas(notes: _three, goals: []), log: _logOf([]));
      final screen = await _mount(tester, bare);

      await tester.pumpWidget(screen.app(postSent(bare, post(notes: ['61', '62', '63']))));
      await tester.pumpAndSettle();

      expect(find.byType(CanvasSurface), findsOneWidget);
      expect(region, findsOneWidget);
    });
  });

  group('a thought becomes a goal with its notes (goal #11330)', () {
    Map<String, Object?> thought({String state = 'answered', List<Map<String, Object?>>? said}) => {
          'id': '80',
          'at': 1795340300,
          'kind': 'think',
          'notes': ['61', '62'],
          'state': {'is': state, if (state == 'failed') 'reason': 'codex did not start'},
          'said': ?said,
        };

    final lines = [
      {'at': 1795340400, 'by': _hermes, 'kind': 'option', 'text': 'Shoot them on Friday'},
      {'at': 1795340401, 'by': _hermes, 'kind': 'risk', 'text': 'Light is poor'},
    ];

    List<Map<String, Object?>> withMedia() => [
          _note('61', 'Staff photos on the team page', media: [_photoMedia]),
          _note('62', 'Gift cards', media: [_pdfMedia]),
          _note('63', 'Opening hours'),
        ];

    Future<_Screen> thoughtful(WidgetTester tester, {List<Map<String, Object?>>? notes}) async {
      final screen = await _mount(tester, _state(_canvas(notes: notes ?? _three, thoughts: [thought(said: lines)])));
      await _toNotes(tester);
      return screen;
    }

    Future<void> gatherAndStart(WidgetTester tester, List<String> ids) async {
      desk(tester).gather(ids);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Make a goal'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Start the goal'));
      await tester.pumpAndSettle();
    }

    for (final (name, ids, handed) in [
      ('every card of it', ['t80.0', 't80.1'], ['80', '61', '62']),
      ('one card of it', ['t80.1'], ['80', '61', '62']),
      ('cards of it with a loose note', ['t80.0', '63', 't80.1'], ['63', '80', '61', '62']),
    ]) {
      testWidgets('$name hands the goal the thought and the notes it was asked about, once each', (tester) async {
        final screen = await thoughtful(tester);

        await gatherAndStart(tester, ids);

        expect(screen.sent.single.notes, handed);
      });
    }

    testWidgets('the New goal sheet names what the notes it was asked about carry', (tester) async {
      await thoughtful(tester, notes: withMedia());
      desk(tester).gather(['t80.0']);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Make a goal'));
      await tester.pumpAndSettle();

      expect(find.text('// goes with it · photo · price-list.pdf'), findsOneWidget);
    });

    testWidgets('a goal on its way takes the thought and its notes off together, none flashing back', (tester) async {
      final screen = await thoughtful(tester);
      final sent = postSent(
        _state(_canvas(notes: _three, thoughts: [thought(said: lines)])),
        PendingPost(request: 9, channel: 'nails', text: 'Shoot on Friday', notes: ['80', '61', '62']),
      );

      await tester.pumpWidget(screen.app(sent));
      await tester.pump();
      for (final id in ['61', '62']) {
        expect(_tile(id), findsNothing);
      }
      expect(_tile('t80.0'), findsOneWidget, reason: 'it is leaving, not gone');
      await tester.pump(AtMotion.tExit + AtMotion.tStagger * 2);
      await tester.pumpAndSettle();

      for (final id in ['t80.0', 't80.1', '61', '62']) {
        expect(_tile(id), findsNothing);
      }
      expect(_tile('63'), findsOneWidget);
      expect(find.descendant(of: find.byType(StartingRegion), matching: find.text('// starting…')), findsOneWidget);
    });

    testWidgets('its cards leave in the order they were gathered, as notes do', (tester) async {
      final screen = await thoughtful(tester);
      final sent = postSent(
        _state(_canvas(notes: _three, thoughts: [thought(said: lines)])),
        PendingPost(request: 9, channel: 'nails', text: 'Shoot on Friday', notes: ['80', '61', '62']),
      );

      await tester.pumpWidget(screen.app(sent));
      await tester.pump();
      await tester.pump(AtMotion.tStagger);

      final aside = canvasAside(sent, 'w17', workspaceModel(sent, 'w17'));
      expect(aside.used.keys, containsAll(['t80.0', 't80.1']));
      expect(aside.thoughts, isEmpty);
      expect(aside.loose.map((card) => card.id), ['63']);
    });

    testWidgets('one that did not go gives the thought back, its notes still under it', (tester) async {
      final screen = await thoughtful(tester);
      final failed = postSent(
        _state(_canvas(notes: _three, thoughts: [thought(said: lines)])),
        PendingPost(request: 9, channel: 'nails', text: 'Shoot on Friday', notes: ['80', '61', '62']).failed('no link'),
      );

      await tester.pumpWidget(screen.app(failed));
      await tester.pumpAndSettle();

      expect(_tile('t80.0'), findsOneWidget);
      expect(_tile('t80.1'), findsOneWidget);
      expect(_tile('61'), findsNothing);
      expect(_tile('62'), findsNothing);
    });

    testWidgets('a follow-up that failed leaves the notes of a thought that answered under its output', (tester) async {
      final screen = await thoughtful(tester);

      await tester.pumpWidget(screen.app(_state(_canvas(notes: _three, thoughts: [thought(state: 'failed', said: lines)]))));
      await tester.pumpAndSettle();

      expect(_tile('t80.0'), findsOneWidget);
      expect(_tile('61'), findsNothing);
      expect(_tile('62'), findsNothing);

      await tester.pumpWidget(screen.app(_state(_canvas(notes: _three, thoughts: [thought(state: 'failed')]))));
      await tester.pumpAndSettle();
      expect(_tile('61'), findsOneWidget);
      expect(_tile('62'), findsOneWidget);
    });

    testWidgets('tapping the thinker tile gathers all notes of the thought and tapping again clears them', (tester) async {
      final seated = {...thought(said: lines), 'by': _hermes};
      await _mount(tester, _state(_canvas(notes: _three, thoughts: [seated])), size: const Size(800, 1200));

      final tile = find.byKey(const ValueKey('thought 80'));
      expect(tile, findsOneWidget);
      await tester.tap(tile);
      await tester.pumpAndSettle();

      expect(desk(tester).gathered, {'t80.0', 't80.1'});
      expect(find.text('2 gathered'), findsOneWidget);
      expect(find.text('all 2'), findsNothing);

      await tester.tap(tile);
      await tester.pumpAndSettle();
      expect(desk(tester).gathered, isEmpty);
    });

    testWidgets('gathering one card of a thought offers all N in the gathered bar and converts all to a goal', (tester) async {
      final screen = await thoughtful(tester);

      desk(tester).gather(['t80.0']);
      await tester.pumpAndSettle();

      expect(find.text('1 gathered'), findsOneWidget);
      expect(find.text('all 2'), findsOneWidget);

      await tester.tap(find.text('all 2'));
      await tester.pumpAndSettle();

      expect(desk(tester).gathered, {'t80.0', 't80.1'});
      expect(find.text('2 gathered'), findsOneWidget);
      expect(find.text('all 2'), findsNothing);

      await tester.tap(find.text('Make a goal'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Start the goal'));
      await tester.pumpAndSettle();

      expect(screen.sent.single.notes, ['80', '61', '62']);
    });

    testWidgets('gathering only loose notes never shows all N', (tester) async {
      await thoughtful(tester);

      desk(tester).gather(['63']);
      await tester.pumpAndSettle();

      expect(find.text('1 gathered'), findsOneWidget);
      expect(find.textContaining('all '), findsNothing);
    });

    testWidgets('a thought whose original note is already filed in another goal hands only itself and loose notes', (tester) async {
      final notes = [
        _note('61', 'New photos for the team page', goal: '23', media: [_photoMedia]),
        _note('62', 'Price list too', media: [_pdfMedia]),
        _note('63', 'Different topic'),
      ];
      final screen = await thoughtful(tester, notes: notes);

      desk(tester).gather(['t80.0']);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Make a goal'));
      await tester.pumpAndSettle();

      expect(find.text('// goes with it · price-list.pdf'), findsOneWidget);
      await tester.tap(find.text('Start the goal'));
      await tester.pumpAndSettle();

      expect(screen.sent.single.notes, ['80', '62']);
    });

    testWidgets('a failed goal started from a thought does not overlap the thought that came back', (tester) async {
      final screen = await thoughtful(tester);
      final failed = postSent(
        _state(_canvas(notes: _three, thoughts: [thought(said: lines)])),
        PendingPost(request: 9, channel: 'nails', text: 'Shoot on Friday', notes: ['80', '61', '62']).failed('no link'),
      );

      await tester.pumpWidget(screen.app(failed));
      await tester.pumpAndSettle();

      final region = tester.getRect(find.byType(StartingRegion));
      for (final id in ['t80.0', 't80.1']) {
        expect(region.overlaps(tester.getRect(_tile(id))), isFalse, reason: '$id overlaps failed goal');
      }
    });

    testWidgets('a goal started from a thought stays pending while the canvas still lists the thought', (tester) async {
      final posted = PendingPost(request: 9, channel: 'nails', text: 'Shoot on Friday', notes: ['80']).posted('23');
      final stillThere = _state(_canvas(notes: const [], thoughts: [thought(said: lines)]));
      final gone = _state(_canvas(notes: const [], thoughts: const []));

      expect(posted.settledBy(stillThere), isFalse);
      expect(posted.settledBy(gone), isTrue);
    });
  });

  group('an edit on its way (goal #10072)', () {
    final old = _note('61', 'Old words', media: [_photoMedia, _pdfMedia]);
    final kept = Media(id: _photoMedia['id']!, kind: MediaKind.photo);
    NoteEdit edit({bool sent = true}) =>
        NoteEdit(
          id: 7,
          channel: 'nails',
          note: '61',
          text: 'New words',
          at: 1795340400,
          kept: [kept],
          was: {noteReading('Old words', [kept, Media.fromJson(_pdfMedia)])},
          media: [_photo],
          sent: sent,
        );

    AppState asked([NoteEdit? change]) {
      final state = _state(_canvas(notes: [old, _note('62', 'Gift cards')]));
      return state.copyWith(mutations: state.mutations.add(change ?? edit()));
    }

    List<(String, String, List<String>)> drawn(AppState state) => [
          for (final note in viewOf(state).canvases['nails']!.notes) (note.id, note.text, [for (final item in note.media) item.id]),
        ];

    AppState hears(AppState state, Map<String, Object?> line) => reduce(state, _event(jsonEncode(line)));

    test('says what it keeps and what it adds', () {
      expect(edit().message().toJson(), {
        'type': 'edit_note',
        'request': 7,
        'channel': 'nails',
        'note': '61',
        'text': 'New words',
        'keep': [kept.id],
        'media': [_photo.name],
      });
      final bare = NoteEdit(id: 8, channel: 'nails', note: '61', text: 'Just words', at: 1);
      expect(bare.message().toJson(), {'type': 'edit_note', 'request': 8, 'channel': 'nails', 'note': '61', 'text': 'Just words'});
      final file = Attachment(id: '22' * 32, ext: 'pdf', kind: MediaKind.file, size: 3, read: () async => Uint8List(3), file: const FileInfo(name: 'menu.pdf', bytes: 3));
      final line = NoteEdit(id: 9, channel: 'nails', note: '61', text: '', at: 1, media: [file]).message().toJson();
      expect(line['files'], [{'upload': file.name, 'name': 'menu.pdf'}]);
      expect(ClientMsg.fromJson(line).toJson(), line);
    });

    test('is drawn on its own note with what it keeps and adds', () {
      final state = asked();
      expect((drawn(state).first.$1, drawn(state).first.$2), ('61', 'New words'));
      expect(drawn(state).first.$3, [kept.id, _photo.id]);
      expect(drawn(state).map((note) => note.$1), ['61', '62']);
    });

    final taken = [
      {'id': kept.id, 'kind': 'photo'},
      {'id': _photo.id, 'kind': 'photo'},
    ];

    test('settles on the same note once the host shows it, and names nothing new', () {
      var state = hears(asked(), {'type': 'canvas_acted', 'request': 7, 'id': '61'});
      expect(state.canvasNames, isEmpty);
      state = reduce(state, _event(_canvas(notes: [old, _note('62', 'Gift cards')])));
      expect(state.mutations.of<NoteEdit>(), hasLength(1));
      state = reduce(state, _event(_canvas(notes: [_note('61', 'New words', media: taken), _note('62', 'Gift cards')])));
      expect(state.mutations.of<NoteEdit>(), isEmpty);
      expect(drawn(state).map((note) => note.$1), ['61', '62']);
    });

    test('one whose answer was lost is known by its words and media on its note', () {
      final lost = asked().copyWith(mutations: asked().mutations.dropAll());
      final other = reduce(lost, _event(_canvas(notes: [old])));
      expect(other.mutations.of<NoteEdit>(), hasLength(1));
      final its = reduce(lost, _event(_canvas(notes: [_note('61', 'New words', media: taken)])));
      expect(its.mutations.of<NoteEdit>(), isEmpty);
    });

    for (final (way, refusal) in [
      ('the host refuses', {'type': 'canvas_act_failed', 'request': 7, 'reason': 'no such note'}),
      ('a host too old for it refuses', {
        'type': 'refused',
        'reason': 'unreadable message: unknown variant `edit_note`, expected one of `hello`, `add_note` at line 1 column 19',
      }),
    ]) {
      test('$way leaves one card, the note\'s own, with the edit on it unsent', () {
        var state = asked();
        state = state.copyWith(mutations: state.mutations.add(NoteAdd(id: 8, channel: 'nails', text: 'Waitlist', at: 1795340401)));
        state = hears(state, refusal);

        final notes = drawn(state);
        expect([for (final note in notes) note.$1], ['61', '62', 'p8']);
        expect(notes.first.$2, 'New words');
        expect(notes.first.$3, [kept.id, _photo.id]);
        expect(state.canvasUnsent('nails'), {'61'});
        final aside = canvasAside(viewOf(state), 'w17', workspaceModel(viewOf(state), 'w17'));
        final unsent = aside.card('61')!;
        expect((unsent.label, unsent.text, unsent.unsentEdit), ('// not sent · text kept', 'New words', true));
        expect(unsent.media.map((item) => item.id), [kept.id, _photo.id]);
      });
    }

    test('an old host that cannot read a new note takes no edit either', () {
      final state = hears(asked(), {'type': 'refused', 'reason': 'unreadable message: unknown variant `add_note`, expected one of `hello`'});
      expect(state.canvasUnsent('nails'), {'61'});
    });

    test('asked again it drops what was taken off, kept or picked', () {
      final again = edit().again('Newer', const [], {0});
      expect(again.carried.map((item) => item.id), [_photo.id]);
      expect(again.again('Newer', const [], {0}).carried, isEmpty);
    });
  });

  group('a note takes media (goal #8619)', () {
    Finder draft(Finder finder) => find.descendant(of: _tile(draftNote), matching: finder);
    Finder attachKey() => find.bySemanticsLabel('Attach a photo or file');

    Future<_Screen> begun(WidgetTester tester, {String words = ''}) async {
      final screen = await _mount(tester, _state(_canvas(notes: _three)));
      await _toNotes(tester);
      await _addNote(tester);
      if (words.isNotEmpty) await tester.enterText(draft(find.byType(EditableText)), words);
      await tester.pumpAndSettle();
      return screen;
    }

    Future<void> attach(WidgetTester tester, String row) async {
      await tester.tap(attachKey());
      await tester.pumpAndSettle();
      await tester.tap(find.bySemanticsLabel(row));
      await tester.pumpAndSettle();
    }

    Future<void> tapAway(WidgetTester tester) async {
      FocusManager.instance.primaryFocus!.unfocus();
      await tester.pumpAndSettle();
    }

    testWidgets('attach under a typed note adds a line, keeps the note typing and goes with it', (tester) async {
      final screen = await begun(tester, words: 'New photos for the team page');
      screen.files = () async => [_picked('price-list.pdf', 3)];

      expect(tester.getSize(attachKey()).height, greaterThanOrEqualTo(AtSizes.hit));
      await attach(tester, 'Files');

      expect(draft(find.text('file · price-list.pdf')), findsOneWidget);
      expect(desk(tester).typing, isNotNull);
      expect(_keyboardAsked(tester), isTrue);
      expect(screen.asks.added, isEmpty);
      final box = tester.getRect(_tile(draftNote));
      expect(box.expandToInclude(tester.getRect(attachKey())), box);
      expect(tester.takeException(), isNull);

      await tapAway(tester);
      expect(screen.asks.added.single.text, 'New photos for the team page');
      expect(screen.asks.carried.single.map((item) => item.file?.name), ['price-list.pdf']);
    });

    testWidgets('a note may be media alone; one emptied with none still goes', (tester) async {
      final screen = await begun(tester);
      screen.photos = [_photo];
      await attach(tester, 'Media');
      expect(draft(find.text('photo')), findsOneWidget);
      await tapAway(tester);

      expect(screen.asks.added.single.text, '');
      expect(screen.asks.carried.single, [_photo]);

      await _addNote(tester);
      await tapAway(tester);
      expect(screen.asks.added, hasLength(1));
    });

    testWidgets('attaching to your note on the board edits it, carrying what was picked', (tester) async {
      final screen = await _mount(tester, _state(_canvas(notes: _three)));
      await _toNotes(tester);
      screen.photos = [_photo];
      await _tapTwice(tester, '62');
      await attach(tester, 'Media');
      await tapAway(tester);

      final asked = screen.asks.edited.single;
      expect((asked.note, asked.text), ('62', 'Gift cards'));
      expect(screen.asks.added, isEmpty);
      expect(screen.asks.carried.single, [_photo]);
      expect(screen.asks.acted, isEmpty);
    });

    testWidgets("the app leaving for Android's file picker keeps the note open", (tester) async {
      final screen = await begun(tester, words: 'Prices');
      final picking = Completer<List<PickedFile>?>();
      screen.files = () => picking.future;
      await attach(tester, 'Files');

      for (final to in [AppLifecycleState.inactive, AppLifecycleState.hidden, AppLifecycleState.paused]) {
        tester.binding.handleAppLifecycleStateChanged(to);
      }
      await tester.pump();
      for (final to in [AppLifecycleState.hidden, AppLifecycleState.inactive, AppLifecycleState.resumed]) {
        tester.binding.handleAppLifecycleStateChanged(to);
      }
      await tester.pump();
      expect(screen.asks.added, isEmpty);

      picking.complete([_picked('price-list.pdf', 3)]);
      await tester.pumpAndSettle();
      expect(draft(find.text('file · price-list.pdf')), findsOneWidget);
      expect(_keyboardAsked(tester), isTrue);
    });

    testWidgets('a picker closed with nothing leaves the note as it was', (tester) async {
      final screen = await begun(tester, words: 'Prices');
      await attach(tester, 'Files');

      expect(desk(tester).typing, isNotNull);
      expect(_keyboardAsked(tester), isTrue);
      expect(screen.asks.added, isEmpty);
    });

    testWidgets('a file too big is left out and said while you type', (tester) async {
      final screen = await begun(tester, words: 'Prices');
      screen.files = () async => [_picked('film.mp4', 61 * 1000000)];
      await attach(tester, 'Files');

      expect(find.textContaining('film.mp4 is'), findsOneWidget);
      await tapAway(tester);
      expect(find.textContaining('film.mp4 is'), findsNothing);
      expect(screen.asks.carried.single, isEmpty);
    });

    testWidgets('a note on the canvas names what it carries, on screen and to a screen reader', (tester) async {
      final notes = [_note('61', 'New photos for the team page', media: [_pdfMedia])];
      await _mount(tester, _state(_canvas(notes: notes)));
      await _toNotes(tester);

      expect(find.descendant(of: _tile('61'), matching: find.text('file · price-list.pdf')), findsOneWidget);
      expect(find.bySemanticsLabel(RegExp(r'^you · .*: New photos for the team page, with price-list\.pdf$')), findsOneWidget);
    });

    testWidgets('a note that never left keeps what it carries when its words are emptied', (tester) async {
      final unsent = NoteAdd(id: 1, channel: 'nails', text: 'Prices', at: 1795340400, media: [_photo]).withDelivery(Delivery.failed);
      final state = _state(_canvas(notes: _three));
      final screen = await _mount(tester, viewOf(state.copyWith(mutations: state.mutations.add(unsent))));
      await _toNotes(tester);
      final controller = tester.widget<CanvasSurface>(find.byType(CanvasSurface)).controller;
      controller.jump(Camera.placing(controller.layout.notes['p1']!.center, const Offset(206, 300), 1));
      await tester.pumpAndSettle();
      await tester.tap(_tile('p1'));
      await tester.pumpAndSettle();
      await tester.enterText(find.descendant(of: _tile('p1'), matching: find.byType(EditableText)), '');
      await tapAway(tester);

      expect(screen.asks.retriedNotes.single, (note: 'p1', text: ''));
    });
  });

  group('a note shows its pictures (goal #9276)', () {
    setUp(mediaPreviews.clear);
    tearDown(mediaPreviews.clear);

    String id(int n) => '${n.toRadixString(16).padLeft(2, '0')}${'c' * 62}';
    Map<String, Object?> item(int n, [String kind = 'photo']) => {'id': id(n), 'kind': kind};

    /// Pictures in flat colours with a darker foot, so a screenshot tells them apart.
    Future<void> pictured(WidgetTester tester, Iterable<int> ids, {Set<int> videos = const {}}) async {
      const colours = [0xff7d98a6, 0xffc2a27c, 0xff8aa47a, 0xffa68497, 0xffb9b28a, 0xff7f8fbd];
      await tester.runAsync(() async {
        for (final n in ids) {
          final recorder = ui.PictureRecorder();
          final canvas = ui.Canvas(recorder)..drawColor(ui.Color(colours[n % colours.length]), ui.BlendMode.src);
          canvas.drawRect(const ui.Rect.fromLTWH(0, 80, 160, 40), ui.Paint()..color = const ui.Color(0x55000000));
          final image = await recorder.endRecording().toImage(160, 120);
          final bytes = (await image.toByteData(format: ui.ImageByteFormat.png))!.buffer.asUint8List();
          image.dispose();
          mediaPreviews[id(n)] = MediaPreview(bytes: bytes, width: 160, height: 120, seconds: videos.contains(n) ? 12 : null);
        }
      });
    }

    Future<void> decoded(WidgetTester tester) async {
      final images = tester.widgetList<Image>(find.byType(Image)).toList();
      final context = tester.element(find.byType(CanvasSurface));
      await tester.runAsync(() async {
        for (final image in images) {
          await precacheImage(image.image, context);
        }
      });
      await tester.pumpAndSettle();
    }

    Future<_Screen> noted(WidgetTester tester, List<Map<String, Object?>> notes, {Size size = const Size(412, 915)}) async {
      final screen = await _mount(tester, _state(_canvas(notes: notes)), size: size);
      await _toNotes(tester);
      return screen;
    }

    Finder within(String note, Finder finder) => find.descendant(of: _tile(note), matching: finder);

    /// The room the canvas measured for the note, and what the note drew in it.
    (double, double) heights(WidgetTester tester, String note) {
      final box = tester.renderObject<RenderConstrainedOverflowBox>(within(note, find.byType(OverflowBox)).first);
      return (box.size.height, box.child!.size.height);
    }

    testWidgets('a photo and a video are tiles under the words, a file keeps its line', (tester) async {
      await pictured(tester, [1, 2], videos: {2});
      await noted(tester, [
        _note('61', 'New photos for the team page', media: [item(1), item(2, 'video'), _pdfMedia]),
      ]);

      expect(within('61', find.byType(MediaTile)), findsNWidgets(2));
      expect(within('61', find.text('0:12')), findsOneWidget);
      expect(within('61', find.text('file · price-list.pdf')), findsOneWidget);
      expect(within('61', find.textContaining('photo ·')), findsNothing);
      final words = tester.getRect(within('61', find.text('New photos for the team page')));
      final tiles = tester.getRect(within('61', find.byType(NoteMedia)));
      final file = tester.getRect(within('61', find.text('file · price-list.pdf')));
      expect(tiles.top, greaterThan(words.bottom));
      expect(file.top, greaterThan(tiles.bottom));
      final tile = tester.getRect(within('61', find.byType(MediaTile)).last);
      final badge = tester.getRect(within('61', find.byType(DurationBadge)));
      expect(tile.expandToInclude(badge), tile);
      expect(tester.takeException(), isNull);
    });

    testWidgets("a video's length stays inside the narrowest tile", (tester) async {
      await pictured(tester, [1, 2, 3], videos: {3});
      await noted(tester, [_note('61', '', media: [item(1), item(2), item(3, 'video')])]);

      final tile = tester.getRect(within('61', find.byType(MediaTile)).last);
      final badge = tester.getRect(within('61', find.byType(DurationBadge)));
      expect(tile.expandToInclude(badge), tile);
    });

    for (final (name, media) in [
      ('one photo', [item(1)]),
      ('two', [item(1), item(2, 'video')]),
      ('three', [item(1), item(2), item(3)]),
      ('five photos', [for (var n = 1; n <= 5; n++) item(n)]),
      ('five photos and a video', [for (var n = 1; n <= 5; n++) item(n), item(6, 'video')]),
      ('four videos and a file', [for (var n = 1; n <= 4; n++) item(n, 'video'), _pdfMedia]),
    ]) {
      testWidgets('the room measured for $name is what the note draws, before and after its pictures', (tester) async {
        await noted(tester, [_note('61', 'Photos', media: media)]);
        final (room, drawn) = heights(tester, '61');
        expect(room - drawn, inInclusiveRange(0, 1));

        await pictured(tester, [for (var n = 1; n <= 6; n++) n]);
        await tester.pumpAndSettle();
        expect(heights(tester, '61'), (room, drawn));
        expect(tester.takeException(), isNull);
      });
    }

    testWidgets('one item is the width of the note at 4:3, three are squares in a row', (tester) async {
      await noted(tester, [
        _note('61', 'One', media: [item(1)]),
        _note('62', 'Three', media: [item(2), item(3), item(4)]),
      ]);

      final one = tester.getSize(within('61', find.byType(MediaTile)));
      expect(one.width, tester.getSize(_tile('61')).width - 24);
      expect(one.width / one.height, closeTo(4 / 3, .01));
      final three = [for (var i = 0; i < 3; i++) tester.getRect(within('62', find.byType(MediaTile)).at(i))];
      expect(three.map((rect) => rect.top).toSet(), hasLength(1));
      expect(three.first.width, closeTo(three.first.height, .01));
      expect(three[1].left - three[0].right, closeTo(2, .01));
    });

    testWidgets('a tile asks for its preview and draws it when it lands', (tester) async {
      final asked = <String>[];
      mediaPreviews.fetcher = (id) {
        asked.add(id);
        return true;
      };
      addTearDown(() => mediaPreviews.fetcher = null);
      await noted(tester, [_note('61', 'Photo', media: [item(1), _pdfMedia])]);

      expect(asked, [id(1)]);
      expect(within('61', find.text('photo')), findsOneWidget);
      await pictured(tester, [1]);
      await tester.pump();
      expect(tester.widget<MediaTile>(within('61', find.byType(MediaTile))).bytes, isNotNull);
    });

    testWidgets('a tap on a photo opens the viewer there and leaves the note and the canvas be', (tester) async {
      final semantics = tester.ensureSemantics();
      await pictured(tester, [1, 2, 3]);
      await noted(tester, [_note('61', 'Team page', media: [item(1), item(2), item(3)])]);
      final stood = tester.getRect(_tile('61'));
      final camera = _camera(tester);

      await tester.tap(find.bySemanticsLabel('Open photo 2 of 3'));
      await tester.pumpAndSettle();

      expect(find.text('2 / 3'), findsOneWidget);
      expect(desk(tester, offstage: true).gathered, isEmpty);
      await _back(tester);
      expect(tester.getRect(_tile('61')), stood);
      expect(_camera(tester), camera);
      expect(desk(tester).gathered, isEmpty);

      await tester.tap(within('61', find.text('Team page')));
      await tester.pumpAndSettle();
      expect(desk(tester).gathered, {'61'});

      await tester.tap(find.bySemanticsLabel('Open photo 1 of 3'));
      await tester.pumpAndSettle();
      expect(find.text('1 / 3'), findsOneWidget);
      await _back(tester);
      expect(desk(tester).gathered, {'61'}, reason: 'a look puts nothing down');
      semantics.dispose();
    });

    testWidgets('a tap on a video, which does not open, is a tap on the note', (tester) async {
      await pictured(tester, [1], videos: {1});
      await noted(tester, [_note('61', 'Walkthrough', media: [item(1, 'video')])]);

      await tester.tap(within('61', find.byType(MediaTile)));
      await tester.pumpAndSettle();

      expect(find.text('attachments'), findsNothing);
      expect(desk(tester).gathered, {'61'});
    });

    testWidgets('a finger that moves off a photo pans, and one that rests on it takes the note', (tester) async {
      await pictured(tester, [1]);
      await noted(tester, [_note('61', 'Photo', media: [item(1)])]);
      final camera = _camera(tester);

      await tester.drag(within('61', find.byType(MediaTile)), const Offset(-60, 0));
      await tester.pumpAndSettle();
      expect(find.text('attachments'), findsNothing);
      expect(_camera(tester), isNot(camera));
      expect(desk(tester).gathered, isEmpty);

      await tester.longPress(within('61', find.byType(MediaTile)));
      await tester.pumpAndSettle();
      expect(find.text('attachments'), findsNothing);
      expect(desk(tester).gathered, {'61'});
    });

    testWidgets('five photos are a stack that opens the viewer at the first', (tester) async {
      final semantics = tester.ensureSemantics();
      await pictured(tester, [1, 2, 3, 4, 5]);
      await noted(tester, [_note('61', 'Photos', media: [for (var n = 1; n <= 5; n++) item(n)])]);

      expect(within('61', find.byType(MediaTile)), findsNWidgets(3));
      final count = tester.renderObject<RenderParagraph>(within('61', find.text('5 photos')));
      expect(count.didExceedMaxLines, isFalse);
      await tester.tap(find.bySemanticsLabel('5 photos'));
      await tester.pumpAndSettle();

      expect(find.text('1 / 5'), findsOneWidget);
      await _back(tester);
      expect(desk(tester).gathered, isEmpty);
      expect(within('61', find.byType(MediaTile)), findsNWidgets(3), reason: 'it never fans out');
      semantics.dispose();
    });

    testWidgets('a screen reader hears the note and its photos as buttons of their own', (tester) async {
      final semantics = tester.ensureSemantics();
      await pictured(tester, [1, 2]);
      await noted(tester, [_note('61', 'Team page', media: [item(1), item(2), _pdfMedia])]);

      expect(
        find.bySemanticsLabel(RegExp(r'^you · .*: Team page, with photo, photo, price-list\.pdf$')),
        findsOneWidget,
      );
      expect(find.bySemanticsLabel('Team page'), findsNothing);
      expect(
        tester.getSemantics(find.bySemanticsLabel('Open photo 1 of 2')),
        isSemantics(isButton: true, hasTapAction: true),
      );
      semantics.dispose();
    });

    testWidgets('what is picked for a typed note shows as tiles, which do not open', (tester) async {
      final semantics = tester.ensureSemantics();
      await pictured(tester, [1]);
      final bytes = mediaPreviews[id(1)]!;
      mediaPreviews.clear();
      final screen = await noted(tester, _three);
      screen.photos = [
        Attachment(id: id(1), ext: 'jpg', kind: MediaKind.photo, size: 1, read: () async => Uint8List(1), preview: bytes),
      ];
      await _addNote(tester);
      tester.view.viewInsets = const FakeViewPadding(bottom: _keyboard);
      await tester.pumpAndSettle();
      await tester.tap(find.bySemanticsLabel('Attach a photo or file'));
      await tester.pumpAndSettle();
      await tester.tap(find.bySemanticsLabel('Media'));
      await tester.pumpAndSettle();
      final (room, drawn) = heights(tester, draftNote);
      expect(room - drawn, inInclusiveRange(0, 1));

      expect(find.bySemanticsLabel('Open photo'), findsNothing);
      await tester.tap(find.bySemanticsLabel('Photo 1 of 1'));
      await tester.pumpAndSettle();
      expect(find.bySemanticsLabel('Remove photo'), findsOneWidget);

      expect(find.text('1 / 1'), findsNothing);
      expect(desk(tester).typing, isNotNull);
      expect(_keyboardAsked(tester), isTrue);
      expect(screen.asks.added, isEmpty);
      semantics.dispose();
    });

    group('and one of yours stays yours to change (goal #10072)', () {
      /// A tap on the note's label picks it up and the next writes in it.
      Future<void> typeInto(WidgetTester tester, String note) async {
        for (var tap = 0; tap < 2; tap++) {
          await tester.tapAt(tester.getRect(_tile(note)).topLeft + const Offset(20, 12));
          await tester.pumpAndSettle();
        }
        tester.view.viewInsets = const FakeViewPadding(bottom: _keyboard);
        await tester.pumpAndSettle();
      }

      Future<void> leave(WidgetTester tester) async {
        FocusManager.instance.primaryFocus!.unfocus();
        await tester.pumpAndSettle();
      }

      Future<void> press(WidgetTester tester, Pattern label) async {
        await tester.tap(find.bySemanticsLabel(label));
        await tester.pumpAndSettle();
      }

      /// Picks what reads as [label] and takes it off with `remove`.
      Future<void> remove(WidgetTester tester, String label) async {
        await press(tester, label);
        await press(tester, RegExp('^Remove '));
        await tester.pump(noteRemoveTime);
        await tester.pumpAndSettle();
      }

      Finder field(String note) => within(note, find.byType(EditableText));

      Finder tiles(String note) => within(note, find.byType(MediaTile));

      Finder attachKey() => find.bySemanticsLabel('Attach a photo or file');

      Attachment picked(int n) => Attachment(id: id(n), ext: 'jpg', kind: MediaKind.photo, size: 1, read: () async => Uint8List(1));

      List<Map<String, Object?>> team() => [_note('61', 'New photos', media: [item(1), item(2, 'video'), _pdfMedia])];

      const pdf = 'file · price-list.pdf';

      /// How far what is on its way off [note] has faded and shrunk.
      ({double opacity, double scale}) leaving(WidgetTester tester, String note) {
        final going = within(note, find.byWidgetPredicate((widget) => widget is PickToggle && widget.going));
        T first<T extends Widget>() => tester.widget<T>(find.descendant(of: going, matching: find.byType(T)).first);
        return (opacity: first<FadeTransition>().opacity.value, scale: first<ScaleTransition>().scale.value);
      }

      testWidgets('a second tap types into it, with what it carries to pick and the keys under it', (tester) async {
        final semantics = tester.ensureSemantics();
        await noted(tester, team());
        await typeInto(tester, '61');

        expect(tester.widget<EditableText>(field('61')).controller.text, 'New photos');
        expect(_keyboardAsked(tester), isTrue);
        for (final label in ['Photo 1 of 2', 'Video 2 of 2', pdf]) {
          final toggle = find.bySemanticsLabel(label);
          expect(tester.getSemantics(toggle), isSemantics(isButton: true, isSelected: false, hasTapAction: true));
          expect(tester.getSize(toggle).height, greaterThanOrEqualTo(AtSizes.hit));
        }
        expect(attachKey(), findsOneWidget);
        expect(find.bySemanticsLabel('Draw'), findsOneWidget);
        expect(find.bySemanticsLabel(RegExp('^Remove ')), findsNothing);
        final (room, drawn) = heights(tester, '61');
        expect(room - drawn, inInclusiveRange(0, 1));
        expect(tester.takeException(), isNull);
        semantics.dispose();
      });

      testWidgets('a tap picks one, remove takes the place of the keys, and a second tap lets it go', (tester) async {
        final semantics = tester.ensureSemantics();
        final screen = await noted(tester, team());
        await typeInto(tester, '61');

        await press(tester, 'Photo 1 of 2');
        expect(tester.getSemantics(find.bySemanticsLabel('Photo 1 of 2')), isSemantics(isSelected: true));
        expect(find.bySemanticsLabel('Remove photo'), findsOneWidget);
        expect(attachKey(), findsNothing);
        expect(find.bySemanticsLabel('Draw'), findsNothing);
        expect(find.text('1 / 1'), findsNothing);

        await press(tester, pdf);
        expect(tester.getSemantics(find.bySemanticsLabel(pdf)), isSemantics(isSelected: true));
        expect(tester.getSemantics(find.bySemanticsLabel('Photo 1 of 2')), isSemantics(isSelected: false));
        expect(find.bySemanticsLabel('Remove price-list.pdf'), findsOneWidget);

        await press(tester, pdf);
        expect(attachKey(), findsOneWidget);
        expect(find.bySemanticsLabel(RegExp('^Remove ')), findsNothing);
        expect(desk(tester).typing, isNotNull);
        expect(_keyboardAsked(tester), isTrue);
        await leave(tester);
        expect(screen.asks.edited, isEmpty);
        expect(screen.asks.added, isEmpty);
        semantics.dispose();
      });

      testWidgets('new words, one thing off and one more are one edit that keeps the rest', (tester) async {
        final semantics = tester.ensureSemantics();
        final screen = await noted(tester, team());
        screen.photos = [picked(3)];
        await typeInto(tester, '61');
        final before = heights(tester, '61').$1;

        await press(tester, 'Video 2 of 2');
        await tester.tap(find.bySemanticsLabel('Remove video'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 80));
        expect(tiles('61'), findsNWidgets(2), reason: 'it is still leaving');
        expect(leaving(tester, '61').opacity, inExclusiveRange(0, 1));
        expect(leaving(tester, '61').scale, lessThan(1));
        await tester.pump(noteRemoveTime);
        await tester.pumpAndSettle();
        expect(tiles('61'), findsOneWidget);
        expect(attachKey(), findsOneWidget);
        expect(desk(tester).typing, isNotNull);
        expect(_keyboardAsked(tester), isTrue);
        expect(screen.asks.edited, isEmpty);
        final (room, drawn) = heights(tester, '61');
        expect(room, isNot(before));
        expect(room - drawn, inInclusiveRange(0, 1));

        await press(tester, 'Attach a photo or file');
        await press(tester, 'Media');
        expect(tiles('61'), findsNWidgets(2));
        await tester.enterText(field('61'), 'Newer photos');
        await leave(tester);

        expect(screen.asks.edited.single.note, '61');
        expect(screen.asks.edited.single.text, 'Newer photos');
        expect(screen.asks.edited.single.keep, [id(1), _pdfMedia['id']]);
        expect(screen.asks.carried.single.map((each) => each.id), [id(3)]);
        expect(screen.asks.added, isEmpty);
        expect(screen.asks.acted, isEmpty);
        semantics.dispose();
      });

      testWidgets('one picked then taken off is no edit, and leaving as one goes still takes it off', (tester) async {
        final semantics = tester.ensureSemantics();
        final screen = await noted(tester, team());
        screen.files = () async => [_picked('menu.pdf', 3)];
        await typeInto(tester, '61');
        await press(tester, 'Attach a photo or file');
        await press(tester, 'Files');
        await remove(tester, 'file · menu.pdf');
        await leave(tester);
        expect(screen.asks.edited, isEmpty);

        await typeInto(tester, '61');
        await press(tester, pdf);
        await tester.tap(find.bySemanticsLabel('Remove price-list.pdf'));
        await tester.pump();
        await leave(tester);
        expect(screen.asks.edited.single.text, 'New photos');
        expect(screen.asks.edited.single.keep, [id(1), id(2)]);
        semantics.dispose();
      });

      testWidgets('of two the same, one taken off leaves the other kept', (tester) async {
        final semantics = tester.ensureSemantics();
        final screen = await noted(tester, [_note('61', 'Twice', media: [item(1), item(1), item(2)])]);
        await typeInto(tester, '61');
        await remove(tester, 'Photo 2 of 3');
        await leave(tester);

        expect(screen.asks.edited.single.keep, [id(1), id(2)]);
        semantics.dispose();
      });

      testWidgets('Escape puts back the words and all it carried', (tester) async {
        final semantics = tester.ensureSemantics();
        final screen = await noted(tester, team());
        await typeInto(tester, '61');
        await tester.enterText(field('61'), 'Nothing like it');
        await remove(tester, 'Photo 1 of 2');
        await remove(tester, pdf);

        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await tester.pumpAndSettle();

        expect(desk(tester).typing, isNull);
        expect(within('61', find.text('New photos')), findsOneWidget);
        expect(within('61', find.text(pdf)), findsOneWidget);
        expect(tiles('61'), findsNWidgets(2));
        expect(screen.asks.edited, isEmpty);
        expect(screen.asks.added, isEmpty);
        expect(screen.asks.acted, isEmpty);
        semantics.dispose();
      });

      testWidgets('one left with no words and nothing carried is discarded', (tester) async {
        final semantics = tester.ensureSemantics();
        final screen = await noted(tester, [_note('61', '', media: [item(1)])]);
        await typeInto(tester, '61');
        await remove(tester, 'Photo 1 of 1');
        expect(desk(tester).typing, isNotNull);
        expect(screen.asks.acted, isEmpty);
        await leave(tester);

        expect(screen.asks.acted.single.notes, ['61']);
        expect(screen.asks.acted.single.act, isA<DiscardNotes>());
        expect(screen.asks.edited, isEmpty);
        expect(screen.asks.added, isEmpty);
        semantics.dispose();
      });

      testWidgets('words kept with everything taken off are an edit that keeps nothing', (tester) async {
        final semantics = tester.ensureSemantics();
        final screen = await noted(tester, [_note('61', 'The window', media: [item(1)])]);
        await typeInto(tester, '61');
        await remove(tester, 'Photo 1 of 1');
        await leave(tester);

        expect(screen.asks.edited.single.keep, isEmpty);
        expect(screen.asks.added, isEmpty);
        semantics.dispose();
      });

      testWidgets('five photos lie out three a row while typed, over the note under, and fold again when left',
          (tester) async {
        final semantics = tester.ensureSemantics();
        await pictured(tester, [for (var n = 1; n <= 5; n++) n]);
        await noted(tester, [_note('61', 'Team', media: [for (var n = 1; n <= 5; n++) item(n)])]);
        await typeInto(tester, '61');

        expect(find.text('5 photos'), findsNothing);
        expect(tiles('61'), findsNWidgets(5));
        final rects = [for (var i = 0; i < 5; i++) tester.getRect(tiles('61').at(i))];
        expect(rects[2].top, rects[0].top);
        expect(rects[3].top, greaterThan(rects[0].bottom));
        expect(rects[0].width, greaterThanOrEqualTo(AtSizes.hit));
        expect(find.bySemanticsLabel(RegExp('^Open')), findsNothing);
        final (room, drawn) = heights(tester, '61');
        expect(room - drawn, inInclusiveRange(0, 1));
        expect(tester.widgetList<NoteTile>(find.byType(NoteTile)).last.card.id, '61');

        await press(tester, 'Photo 4 of 5');
        expect(find.text('4 / 5'), findsNothing);
        expect(desk(tester).typing, isNotNull);

        await leave(tester);
        expect(find.text('5 photos'), findsOneWidget);
        expect(tester.takeException(), isNull);
        semantics.dispose();
      });

      testWidgets('with reduced motion what is removed only fades', (tester) async {
        final semantics = tester.ensureSemantics();
        tester.platformDispatcher.accessibilityFeaturesTestValue = const FakeAccessibilityFeatures(disableAnimations: true);
        addTearDown(tester.platformDispatcher.clearAccessibilityFeaturesTestValue);
        await noted(tester, team());
        await typeInto(tester, '61');
        await press(tester, 'Photo 1 of 2');
        await tester.tap(find.bySemanticsLabel('Remove photo'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 80));

        expect(leaving(tester, '61').opacity, inExclusiveRange(0, 1));
        expect(leaving(tester, '61').scale, 1);
        await tester.pump(noteRemoveTime);
        await tester.pumpAndSettle();
        expect(tiles('61'), findsOneWidget);
        semantics.dispose();
      });

      testWidgets('screenshot: a note being typed with all it carries', (tester) async {
        await pictured(tester, [for (var n = 1; n <= 5; n++) n], videos: {2});
        await noted(tester, [
          _note('61', 'Price list as a PDF?', media: [for (var n = 1; n <= 5; n++) item(n), _pdfMedia]),
        ], size: const Size(412, 640));
        final canvas = tester.widget<CanvasSurface>(find.byType(CanvasSurface)).controller;
        desk(tester).edit(desk(tester).aside.card('61')!, canvas.layout.notes['61']!.topLeft);
        await tester.pumpAndSettle();
        desk(tester).mark(desk(tester).media[1]);
        await tester.pumpAndSettle();
        final controller = tester.widget<CanvasSurface>(find.byType(CanvasSurface)).controller;
        controller.jump(Camera.placing(controller.layout.notes['61']!.center, controller.viewport.center(Offset.zero), 1.6));
        await tester.pumpAndSettle();
        await decoded(tester);

        expect(tester.takeException(), isNull);
        await expectLater(find.byType(MaterialApp), matchesGoldenFile('canvas-note-edit.png'));
      });

      testWidgets('one that did not go is sent again without what was taken off', (tester) async {
        final semantics = tester.ensureSemantics();
        final edit = NoteEdit(
          id: 1,
          channel: 'nails',
          note: '61',
          text: 'Newer',
          at: 1795340400,
          kept: [Media(id: id(1), kind: MediaKind.photo)],
          media: [picked(3)],
        ).withDelivery(Delivery.failed);
        final state = _state(_canvas(notes: [_note('61', 'Old', media: [item(1)])]));
        final screen = await _mount(tester, viewOf(state.copyWith(mutations: state.mutations.add(edit))));
        await _toNotes(tester);

        expect(find.byType(NoteTile), findsOneWidget);
        expect(within('61', find.text('Newer')), findsOneWidget);
        expect(within('61', find.text('// not sent · text kept')), findsOneWidget);

        await tester.tapAt(tester.getRect(_tile('61')).topLeft + const Offset(20, 12));
        await tester.pumpAndSettle();
        await remove(tester, 'Photo 1 of 2');
        await leave(tester);

        expect(screen.asks.retriedNotes.single, (note: '61', text: null));
        expect(screen.asks.taken.single, {0});
        expect(screen.asks.forgotten, isEmpty);
        semantics.dispose();
      });
    });

    testWidgets('screenshot: one photo, three mixed and five photos', (tester) async {
      await pictured(tester, [for (var n = 1; n <= 9; n++) n], videos: {3});
      await noted(tester, [
        _note('61', 'The new front window', media: [item(1)]),
        _note('62', 'Walkthrough and prices', media: [item(2), item(3, 'video'), item(4), _pdfMedia]),
        _note('63', 'Photos for the team page', media: [for (var n = 5; n <= 9; n++) item(n)]),
      ], size: const Size(600, 520));
      final controller = tester.widget<CanvasSurface>(find.byType(CanvasSurface)).controller;
      final all = controller.layout.notes.values.reduce((a, b) => a.expandToInclude(b));
      controller.jump(Camera.placing(all.center, controller.viewport.center(Offset.zero), 1));
      await tester.pumpAndSettle();
      await decoded(tester);

      expect(tester.takeException(), isNull);
      await expectLater(find.byType(MaterialApp), matchesGoldenFile('canvas-note-media.png'));
    });
  });

  group('a note takes a drawing (goal #9732)', () {
    setUp(mediaPreviews.clear);
    tearDown(mediaPreviews.clear);

    Finder draft(Finder finder) => find.descendant(of: _tile(draftNote), matching: finder);
    Finder drawKey() => find.bySemanticsLabel('Draw');
    Finder area() => find.bySemanticsLabel('Drawing area. Draw with one finger.');

    bool enabled(WidgetTester tester, String word) =>
        tester.widget<TextKey>(find.widgetWithText(TextKey, word)).onTap != null;

    Future<_Screen> begun(WidgetTester tester, {String words = ''}) async {
      final screen = await _mount(tester, _state(_canvas(notes: _three)));
      await _toNotes(tester);
      await _addNote(tester);
      if (words.isNotEmpty) await tester.enterText(draft(find.byType(EditableText)), words);
      await tester.pumpAndSettle();
      return screen;
    }

    Future<void> open(WidgetTester tester) async {
      await tester.tap(drawKey());
      await tester.pumpAndSettle();
    }

    Future<void> stroke(WidgetTester tester, [Offset by = const Offset(80, 40)]) async {
      await tester.dragFrom(tester.getCenter(find.byType(DrawPad)), by);
      await tester.pumpAndSettle();
    }

    /// The PNG is encoded off the test's clock.
    Future<void> done(WidgetTester tester) async {
      await tester.tap(find.text('done'));
      for (var i = 0; i < 100 && find.byType(DrawPad).evaluate().isNotEmpty; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
        await tester.pumpAndSettle();
      }
      expect(find.byType(DrawPad), findsNothing);
    }

    Future<void> drawn(WidgetTester tester, [Offset by = const Offset(80, 40)]) async {
      await open(tester);
      await stroke(tester, by);
      await done(tester);
    }

    Future<void> tapAway(WidgetTester tester) async {
      FocusManager.instance.primaryFocus!.unfocus();
      await tester.pumpAndSettle();
    }

    testWidgets('done, undo and clear wait for a stroke', (tester) async {
      final semantics = tester.ensureSemantics();
      await begun(tester);
      expect(tester.getSize(drawKey()).height, greaterThanOrEqualTo(AtSizes.hit));
      await open(tester);

      expect(area(), findsOneWidget);
      expect(find.bySemanticsLabel('Drop the drawing'), findsOneWidget);
      final sheet = tester.getSize(find.descendant(of: find.byType(DrawPad), matching: find.byType(AspectRatio)));
      expect(sheet.width / sheet.height, closeTo(4 / 3, 0.01));
      for (final word in ['done', 'undo', 'clear']) {
        expect(enabled(tester, word), isFalse, reason: word);
      }

      await stroke(tester);
      await stroke(tester, const Offset(-60, 30));
      for (final word in ['done', 'undo', 'clear']) {
        expect(enabled(tester, word), isTrue, reason: word);
      }
      await expectLater(find.byType(MaterialApp), matchesGoldenFile('canvas-draw-pad.png'));
      await tester.tap(find.text('undo'));
      await tester.pumpAndSettle();
      expect(enabled(tester, 'done'), isTrue);
      await tester.tap(find.text('clear'));
      await tester.pumpAndSettle();
      expect(enabled(tester, 'done'), isFalse);
      expect(tester.takeException(), isNull);
      semantics.dispose();
    });

    testWidgets('done puts a photo on the note, which stays typed and goes with it', (tester) async {
      final semantics = tester.ensureSemantics();
      final screen = await begun(tester, words: 'Login screen like this?');
      tester.view.viewInsets = const FakeViewPadding(bottom: _keyboard);
      await tester.pumpAndSettle();
      await open(tester);
      tester.view.viewInsets = FakeViewPadding.zero;
      await tester.pumpAndSettle();
      expect(screen.asks.added, isEmpty);
      await stroke(tester);
      await done(tester);

      expect(desk(tester).typing, isNotNull);
      expect(_keyboardAsked(tester), isTrue);
      expect(find.bySemanticsLabel('Photo 1 of 1'), findsOneWidget);
      final box = tester.renderObject<RenderConstrainedOverflowBox>(draft(find.byType(OverflowBox)).first);
      expect(box.size.height - box.child!.size.height, inInclusiveRange(0, 1));

      await drawn(tester, const Offset(-70, 20));
      await tapAway(tester);

      expect(screen.asks.added.single.text, 'Login screen like this?');
      final sent = screen.asks.carried.single;
      expect(sent.map((item) => (item.ext, item.kind, item.file)), [('png', MediaKind.photo, null), ('png', MediaKind.photo, null)]);
      expect(sent.map((item) => mediaName(item.media)), ['drawing 1', 'drawing 2']);
      expect(sent.first.size, (await sent.first.read()).length);
      expect(tester.takeException(), isNull);
      semantics.dispose();
    });

    for (final (way, drop) in [
      ('✕', (WidgetTester tester) async {
        await tester.tap(find.bySemanticsLabel('Drop the drawing'));
        await tester.pumpAndSettle();
      }),
      ('Back', _back),
    ]) {
      testWidgets('$way drops the drawing and leaves the note typed', (tester) async {
        final semantics = tester.ensureSemantics();
        final screen = await begun(tester, words: 'Prices');
        await open(tester);
        await stroke(tester);
        await drop(tester);

        expect(find.byType(DrawPad), findsNothing);
        expect(desk(tester).typing, isNotNull);
        expect(desk(tester).media, isEmpty);
        expect(_keyboardAsked(tester), isTrue);
        expect(screen.asks.added, isEmpty);
        semantics.dispose();
      });
    }

    testWidgets('a second finger draws nothing and moves no canvas', (tester) async {
      await begun(tester);
      final before = _camera(tester);
      await open(tester);
      final centre = tester.getCenter(find.byType(DrawPad));
      final first = await tester.startGesture(centre);
      final second = await tester.startGesture(centre + const Offset(60, 0));
      await first.moveBy(const Offset(-60, 0));
      await second.moveBy(const Offset(60, 0));
      await first.up();
      await second.up();
      await tester.pumpAndSettle();
      await tester.tap(find.text('undo'));
      await tester.pumpAndSettle();

      expect(enabled(tester, 'done'), isFalse);
      await _back(tester);
      expect(_camera(tester), before);
    });

    testWidgets('a note may be a drawing alone, and a later pick keeps it', (tester) async {
      final semantics = tester.ensureSemantics();
      final screen = await begun(tester);
      await drawn(tester);
      screen.photos = [_photo];
      await tester.tap(find.bySemanticsLabel('Attach a photo or file'));
      await tester.pumpAndSettle();
      await tester.tap(find.bySemanticsLabel('Media'));
      await tester.pumpAndSettle();
      await tapAway(tester);

      expect(screen.asks.added.single.text, '');
      expect(screen.asks.carried.single.map((item) => mediaName(item.media)), ['photo', 'drawing 1']);
      semantics.dispose();
    });

    testWidgets('a drawing is named on its note and goes with a new goal', (tester) async {
      final semantics = tester.ensureSemantics();
      final id = 'd1' * 32;
      await _mount(tester, _state(_canvas(notes: [_note('61', 'Login screen like this?', media: [{'id': id, 'kind': 'photo'}])])));
      await _toNotes(tester);
      // As a restart leaves it: the preview comes back after the note is drawn.
      mediaPreviews[id] = MediaPreview(bytes: Uint8List(0), width: 1200, height: 900, drawing: 1);
      await tester.pumpAndSettle();
      expect(find.bySemanticsLabel(RegExp(r'Login screen like this\?, with drawing 1$')), findsOneWidget);

      await _hold(tester, '61');
      await tester.tap(find.text('Make a goal'));
      await tester.pumpAndSettle();

      expect(find.text('// goes with it · drawing 1'), findsOneWidget);
      semantics.dispose();
    });

    testWidgets('large text stacks the keys inside the note', (tester) async {
      final semantics = tester.ensureSemantics();
      tester.platformDispatcher.textScaleFactorTestValue = 1.8;
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      await begun(tester);

      final box = tester.getRect(_tile(draftNote));
      final attach = tester.getRect(find.bySemanticsLabel('Attach a photo or file'));
      final draw = tester.getRect(drawKey());
      expect(draw.top, greaterThanOrEqualTo(attach.bottom));
      for (final key in [attach, draw]) {
        expect(box.expandToInclude(key), box);
      }
      expect(tester.takeException(), isNull);
      semantics.dispose();
    });

    testWidgets('with reduced motion the pad is there, and gone, at once', (tester) async {
      tester.platformDispatcher.accessibilityFeaturesTestValue = const FakeAccessibilityFeatures(disableAnimations: true);
      addTearDown(tester.platformDispatcher.clearAccessibilityFeaturesTestValue);
      await begun(tester);
      await tester.tap(find.text('draw'));
      await tester.pump();
      await tester.pump();

      final fade = find.ancestor(of: find.byType(DrawPad), matching: find.byType(FadeTransition));
      expect(tester.widget<FadeTransition>(fade.first).opacity.value, 1);
      await tester.binding.handlePopRoute();
      await tester.pump();
      await tester.pump();
      expect(find.byType(DrawPad), findsNothing);
    });
  });

  group('a workspace with no lead and nothing on it (decision CN)', () {
    AppState listed() => _state(
          _canvas(goals: const []),
          log: _logOf(const []),
          fleet: _fleet.replaceFirst(',"member":{"lead":true}', ''),
        );

    testWidgets('a note begun under its agent list is typed on the canvas, in sight', (tester) async {
      final screen = await _mount(tester, listed());
      expect(find.byType(CanvasSurface), findsNothing);

      await tester.tap(find.text('Add a note'));
      await tester.pumpAndSettle();

      final canvas = tester.getRect(find.byType(CanvasSurface));
      expect(canvas.expandToInclude(tester.getRect(_tile(draftNote))), canvas);
      expect(_keyboardAsked(tester), isTrue);
      await tester.enterText(find.descendant(of: _tile(draftNote), matching: find.byType(EditableText)), 'First goal');
      FocusManager.instance.primaryFocus!.unfocus();
      await tester.pumpAndSettle();
      expect(screen.asks.added.single.text, 'First goal');
    });

    testWidgets('an emptied one brings the list back', (tester) async {
      await _mount(tester, listed());
      await tester.tap(find.text('Add a note'));
      await tester.pumpAndSettle();
      FocusManager.instance.primaryFocus!.unfocus();
      await tester.pumpAndSettle();

      expect(find.byType(CanvasSurface), findsNothing);
      expect(find.text('// agents · 1'), findsOneWidget);
    });

    testWidgets('the mic held there stays under the finger, and its words open as a note on the canvas', (tester) async {
      final voice = _Voice();
      tester.view.physicalSize = const Size(412, 915);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final screen = _Screen()..voice = voice;
      await tester.pumpWidget(screen.app(listed()));
      await tester.pumpAndSettle();

      final finger = await tester.startGesture(tester.getCenter(find.bySemanticsLabel(RegExp('^Hold'))));
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.byType(CanvasSurface), findsNothing, reason: 'nothing changes places under the finger');
      expect(find.text('listening · let go to check the words'), findsOneWidget);
      await finger.up();
      voice.words.complete('Reviews after each visit');
      await tester.pumpAndSettle();

      expect(desk(tester).typing, isNotNull);
      expect(desk(tester).text.text, 'Reviews after each visit');
      expect(voice.cancelled, 0);
    });
  });

  testWidgets('add to goal… files the gathered by name, and undo takes them back', (tester) async {
    final screen = await _mount(tester, _state(_canvas(notes: _three)));
    await _toNotes(tester);
    await _hold(tester, '61');

    await tester.tap(find.text('add to goal…'));
    await tester.pumpAndSettle();
    expect(find.text('// add 1 note to'), findsOneWidget);
    await tester.tap(find.text('Reminder email before'));
    await tester.pumpAndSettle();

    expect(screen.asks.acted.single.notes, ['61']);
    expect(screen.asks.acted.single.act, isA<FileNotes>().having((act) => act.goal, 'goal', '23'));
    expect(find.textContaining('1 added to #23 Reminder email before each booking'), findsOneWidget);

    await tester.tap(find.text('undo'));
    await tester.pumpAndSettle();
    expect(screen.asks.acted.last.act, isA<UnfileNotes>());
  });

  testWidgets('what stays loose stays where it was while the goal grows', (tester) async {
    final screen = await _mount(tester, _state(_canvas(notes: _three)));
    await _toNotes(tester);
    // Under the goal that will not grow.
    final stood = tester.getRect(_tile('62'));
    await _hold(tester, '61');
    await tester.tap(find.text('add to goal…'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Reminder email before'));
    await tester.pumpAndSettle();

    final filed = [
      for (final note in _three) {...note, if (note['id'] == '61') 'goal': '23'},
    ];
    await tester.pumpWidget(screen.app(_state(_canvas(notes: filed))));
    await tester.pumpAndSettle();

    expect(tester.getRect(_tile('62')), stood);
  });

  testWidgets('discard takes the gathered off, with undo', (tester) async {
    final screen = await _mount(tester, _state(_canvas(notes: _three)));
    await _toNotes(tester);
    await _hold(tester, '62');

    await tester.tap(find.text('discard'));
    await tester.pumpAndSettle();
    expect(screen.asks.acted.single.act, isA<DiscardNotes>());
    expect(find.text('discarded 1'), findsOneWidget);

    await tester.tap(find.text('undo'));
    await tester.pumpAndSettle();
    expect(screen.asks.acted.last.act, isA<RestoreNotes>());
    expect(screen.asks.acted.last.notes, ['62']);
  });

  testWidgets('dragging a note onto a goal adds it there', (tester) async {
    final screen = await _mount(tester, _state(_canvas(notes: _three)), size: const Size(800, 1200));
    final surface = tester.widget<CanvasSurface>(find.byType(CanvasSurface));
    surface.controller.jump(const Camera(scale: 0.9, offset: Offset(20, 20)));
    await tester.pumpAndSettle();
    final note = tester.getCenter(_tile('61'));
    final region = surface.controller.camera.value.rectToScreen(surface.controller.layout.regions['23']!);
    final origin = tester.getTopLeft(find.byType(CanvasSurface));

    final finger = await tester.startGesture(note);
    await tester.pump(_held);
    await finger.moveBy(const Offset(0, -20));
    await finger.moveTo(origin + region.center);
    await tester.pump();
    await finger.up();
    await tester.pumpAndSettle();

    expect(screen.asks.acted.single.act, isA<FileNotes>().having((act) => act.goal, 'goal', '23'));
  });

  group('brought in (goal #9379)', () {
    AppState shared() => _state(_canvas(notes: [
          _note('70', 'stripe.com · Apple Pay', brought: {'kind': 'link', 'waiting': true, 'suggested': '23'}),
          _note('71', 'Footer screenshot', brought: {'kind': 'text', 'waiting': true, 'suggested': '24'}),
        ]));

    Future<_Screen> opened(WidgetTester tester) async {
      final screen = await _mount(tester, shared());
      await tester.tap(find.text('brought in · 2'));
      await tester.pumpAndSettle();
      expect(find.text('// brought in · 2'), findsOneWidget);
      return screen;
    }

    testWidgets('with nothing waiting there is no button', (tester) async {
      await _mount(tester, _state(_canvas(notes: _three)));

      expect(find.byType(BroughtButton), findsNothing);
      expect(find.textContaining('brought in'), findsNothing);
      expect(find.textContaining('share to Redil'), findsNothing);
    });

    testWidgets('a suggestion files in one tap and the sheet closes', (tester) async {
      final screen = await opened(tester);
      await expectLater(find.byType(MaterialApp), matchesGoldenFile('canvas-brought.png'));

      await tester.tap(find.bySemanticsLabel('File it in Reminder email before each booking, goal 23'));
      await tester.pumpAndSettle();

      expect(find.byType(BroughtItem), findsNothing);
      expect(screen.asks.acted.single.notes, ['70']);
      expect(screen.asks.acted.single.act, isA<FileNotes>());
      expect(find.textContaining('filed in #23 Reminder email before each booking'), findsOneWidget);
    });

    testWidgets('a suggestion for a stalled goal opens the stall', (tester) async {
      final screen = await opened(tester);

      await tester.tap(find.bySemanticsLabel('Fix the footer, goal 24, is stalled. Open it first.'));
      await tester.pumpAndSettle();

      expect(find.byType(BroughtItem), findsNothing);
      expect(find.text('hermes 01 stopped without finishing or asking.'), findsOneWidget);
      expect(screen.opened, isEmpty);
      expect(screen.asks.acted, isEmpty);
    });

    testWidgets('a tap on an item puts it on the canvas', (tester) async {
      final screen = await opened(tester);

      await tester.tap(find.text('Footer screenshot'));
      await tester.pumpAndSettle();

      expect(find.byType(BroughtItem), findsNothing);
      expect(screen.asks.acted.single.notes, ['71']);
      expect(screen.asks.acted.single.act, isA<PlaceNotes>());
    });

    testWidgets('an item pulled out closes the sheet and drops where it is let go', (tester) async {
      final screen = await opened(tester);
      final words = find.text('Footer screenshot');
      final target = tester.getTopLeft(find.byType(CanvasSurface)) + const Offset(200, 200);

      final finger = await tester.startGesture(tester.getCenter(words));
      await finger.moveBy(const Offset(0, -30));
      await tester.pumpAndSettle();
      expect(find.byType(BroughtItem), findsNothing, reason: 'the sheet left');
      expect(words, findsOneWidget, reason: 'the ghost stays under the finger');
      final lifted = tester.getTopLeft(words);
      await finger.moveBy(const Offset(40, -50));
      await tester.pump();
      expect(tester.getTopLeft(words), lifted + const Offset(40, -50));
      await finger.moveTo(target);
      await finger.up();
      await tester.pumpAndSettle();

      expect(words, findsNothing);
      expect(screen.asks.acted.single.act, isA<PlaceNotes>());
      final world = _camera(tester).toWorld(const Offset(200, 200));
      expect(screen.memory.places['71'], world - const Offset(84, 24));
    });

    testWidgets('one let go off the canvas stays waiting', (tester) async {
      final screen = await opened(tester);

      final finger = await tester.startGesture(tester.getCenter(find.text('Footer screenshot')));
      await finger.moveBy(const Offset(0, -30));
      await tester.pumpAndSettle();
      await finger.moveTo(const Offset(200, 10));
      await finger.up();
      await tester.pumpAndSettle();

      expect(screen.asks.acted, isEmpty);
      expect(find.text('brought in · 2'), findsOneWidget);
    });

    for (final still in [false, true]) {
      testWidgets('one let go off the canvas ${still ? 'is gone at once under reduced motion' : 'springs back to where it was pulled from'}',
          (tester) async {
        if (still) {
          tester.platformDispatcher.accessibilityFeaturesTestValue = const FakeAccessibilityFeatures(disableAnimations: true);
          addTearDown(tester.platformDispatcher.clearAccessibilityFeaturesTestValue);
        }
        await opened(tester);
        final words = find.text('Footer screenshot');
        final finger = await tester.startGesture(tester.getCenter(words));
        await finger.moveBy(const Offset(0, -30));
        await tester.pumpAndSettle();
        final home = tester.getTopLeft(words) + const Offset(0, 30);
        await finger.moveTo(const Offset(200, 10));
        await tester.pump();
        final let = tester.getTopLeft(words);
        await finger.up();
        await tester.pump();
        if (!still) {
          await tester.pump(const Duration(milliseconds: 80));
          final going = tester.getTopLeft(words);
          expect((going - home).distance, inExclusiveRange(0, (let - home).distance));
        } else {
          expect(words, findsNothing);
        }
        await tester.pumpAndSettle();
        expect(words, findsNothing);
      });
    }
  });

  testWidgets('words that change under you never lie over the ones they replace', (tester) async {
    Widget says(String words) =>
        Directionality(textDirection: TextDirection.ltr, child: BlurSwap(child: Text(words, key: ValueKey(words))));
    double seen(String words) =>
        tester.widget<Opacity>(find.ancestor(of: find.text(words), matching: find.byType(Opacity)).first).opacity;
    await tester.pumpWidget(says('queued'));
    expect(seen('queued'), 1);

    await tester.pumpWidget(says('working'));
    await tester.pump(AtMotion.tFade * 0.25);
    expect(seen('queued'), greaterThan(0));
    expect(seen('working'), 0);

    await tester.pump(AtMotion.tFade * 0.5);
    expect(find.text('queued').evaluate().isEmpty || seen('queued') == 0, isTrue);
    expect(seen('working'), greaterThan(0));
    await tester.pumpAndSettle();
  });

  testWidgets('the shelf lists what waits on you first; putting away takes only the news', (tester) async {
    final goals = [
      ..._goals,
      _standing('18', 'Add a no-show counter', state: 'done', finished: 1795340200, waits: 'review'),
      _standing('19', 'Fix the double booking', state: 'done', finished: 1795340210, fresh: true),
    ];
    final screen = await _mount(tester, _state(_canvas(goals: goals)));

    expect(find.text('finished · 2'), findsOneWidget);
    expect(find.text('1 new'), findsOneWidget);
    await tester.tap(find.text('finished · 2'));
    await tester.pumpAndSettle();
    expect(find.text('// waiting on you · 1'), findsOneWidget);
    expect(find.text('// finished · 1 new'), findsOneWidget);

    await tester.tap(find.text('Put away the 1 shipped'));
    await tester.pumpAndSettle();
    expect(screen.asks.goals, [(goal: '19', act: GoalAct.putAway)]);
    expect(find.text('1 put away · the shelf keeps them'), findsOneWidget);

    await tester.tap(find.text('finished · 2'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('#18 Add a no-show counter'));
    await tester.pumpAndSettle();
    expect(find.text('Mark reviewed'), findsOneWidget);
    expect(screen.opened, isEmpty);
  });

  final parkedLog = _logOf([..._logged, _logGoal('21', 'Gift cards by email')]);
  List<Map<String, Object?>> parkedGoals({bool parked = true}) => [
        ..._goals,
        _standing('21', 'Gift cards by email', parked: parked ? 1795347200 : null),
        _standing('18', 'Add a no-show counter', state: 'done', finished: 1795340200, waits: 'review'),
        _standing('19', 'Fix the double booking', state: 'done', finished: 1795340210, fresh: true),
      ];

  Future<void> openShelf(WidgetTester tester, [String button = 'finished · 3']) async {
    await tester.tap(find.text(button));
    await tester.pumpAndSettle();
  }

  AtButton bringBack(WidgetTester tester) => tester.widget<AtButton>(find.widgetWithText(AtButton, 'Bring back'));

  for (final width in [360.0, 412.0]) {
    testWidgets('at ${width.toInt()} wide the shelf lists parked goals between what waits on you and the news', (tester) async {
      await _mount(tester, _state(_canvas(goals: parkedGoals()), log: parkedLog), size: Size(width, 780));
      await openShelf(tester);

      final heads = ['// waiting on you · 1', '// parked', '// finished · 1 new'];
      final tops = [for (final head in heads) tester.getTopLeft(find.text(head)).dy];
      expect(tops, [...tops]..sort());
      final parked = tester.getRect(find.text('#21 Gift cards by email'));
      expect(parked.top, inExclusiveRange(tops[1], tops[2]));
      expect(find.text('parked · was quiet 2 h · nothing lost'), findsOneWidget);
      expect(find.text('Bring back'), findsOneWidget);
      expect(find.bySemanticsLabel('Bring back #21 Gift cards by email'), findsOneWidget);
      final button = tester.getRect(find.widgetWithText(AtButton, 'Bring back'));
      expect(button.right, lessThanOrEqualTo(width));
      expect(button.height, greaterThanOrEqualTo(44));
      expect(button.left, greaterThanOrEqualTo(parked.right));
      expect(tester.takeException(), isNull);
      await expectLater(find.byType(MaterialApp), matchesGoldenFile('canvas-shelf-${width.toInt()}.png'));
    });
  }

  testWidgets("a parked goal's row opens it, and Bring back asks the host to unpark it", (tester) async {
    final screen = await _mount(tester, _state(_canvas(goals: parkedGoals()), log: parkedLog));
    await openShelf(tester);
    await tester.tap(find.text('#21 Gift cards by email'));
    await tester.pumpAndSettle();
    expect(screen.opened, ['21']);
    expect(screen.asks.goals, isEmpty);

    await openShelf(tester);
    await tester.tap(find.text('Bring back'));
    await tester.pumpAndSettle();
    expect(screen.asks.goals, [(goal: '21', act: GoalAct.unpark)]);
    expect(find.text('// parked'), findsNothing);
    expect(find.textContaining('sends when back'), findsNothing);
  });

  testWidgets('a goal brought back stands where it was on the canvas', (tester) async {
    // The stalled goal is placed first, so it tops a column with another under
    // it: placed anew it would land somewhere else.
    List<Map<String, Object?>> goals({bool parked = false}) => [
          _standing('21', 'Gift cards by email'),
          _standing('23', 'Reminder email before each booking'),
          _standing('24', 'Fix the footer', stalled: !parked, parked: parked ? 1795347200 : null),
        ];
    AppState shown({bool parked = false}) => _state(_canvas(goals: goals(parked: parked)), log: parkedLog);
    final screen = await _mount(tester, shown());
    Map<String, Rect> regions() => tester.widget<CanvasSurface>(find.byType(CanvasSurface)).controller.layout.regions;
    final before = regions();
    expect(before.keys, unorderedEquals(['21', '23', '24']));

    await tester.pumpWidget(screen.app(shown(parked: true)));
    await tester.pumpAndSettle();
    expect(regions().keys, unorderedEquals(['21', '23']));

    await tester.pumpWidget(screen.app(shown()));
    await tester.pumpAndSettle();
    expect(regions(), before);

    // And across visits: parked, left, and brought back on the way in again.
    await tester.pumpWidget(screen.app(shown(parked: true)));
    await tester.pumpAndSettle();
    await tester.pumpWidget(const SizedBox());
    await tester.pumpWidget(screen.app(shown(parked: true)));
    await tester.pumpAndSettle();
    await tester.pumpWidget(screen.app(shown()));
    await tester.pumpAndSettle();
    expect(regions(), before);
  });

  testWidgets("a goal the host would not bring back says so with the host's reason, and stays parked", (tester) async {
    var state = _state(_canvas(goals: parkedGoals()), log: parkedLog);
    state = state.copyWith(
      mutations: state.mutations.add(GoalActing(id: 5, channel: 'nails', goal: '21', act: GoalAct.unpark, at: 1795347300, sent: true)),
    );
    state = reduce(state, const ServerEvent(CanvasActFailedMsg(request: 5, reason: 'goal #21 is not parked')));
    await _mount(tester, viewOf(state));

    expect(find.text("// #21 wasn't brought back"), findsOneWidget);
    expect(find.text('goal #21 is not parked'), findsOneWidget);
    await openShelf(tester);
    expect(find.text('// parked'), findsOneWidget);
    expect(bringBack(tester).onPressed, isNotNull);
  });

  testWidgets('a goal brought back while devbox is away stays on the shelf and says it sends when back', (tester) async {
    var state = _state(_canvas(goals: parkedGoals()), log: parkedLog);
    state = reduce(state, const ConnectionEvent(Connection.reconnecting));
    final screen = await _mount(tester, state);
    await openShelf(tester);
    await tester.tap(find.text('Bring back'));
    await tester.pumpAndSettle();
    expect(screen.asks.goals, [(goal: '21', act: GoalAct.unpark)]);
    expect(find.text('#21 brought back · sends when back'), findsOneWidget);

    state = state.copyWith(
      mutations: state.mutations.add(GoalActing(id: 5, channel: 'nails', goal: '21', act: GoalAct.unpark, at: 1795347300)),
    );
    await tester.pumpWidget(screen.app(viewOf(state)));
    await tester.pump(const Duration(seconds: 10));
    await tester.pumpAndSettle();
    await openShelf(tester);
    expect(find.text('parked · was quiet 2 h · nothing lost · sends when back'), findsOneWidget);
    expect(bringBack(tester).onPressed, isNull);
  });

  testWidgets('news put away while devbox is away goes at once and says it still has to be sent', (tester) async {
    final goals = [..._goals, _standing('19', 'Fix the double booking', state: 'done', finished: 1795340210, fresh: true)];
    var state = _state(_canvas(goals: goals));
    state = reduce(state, const ConnectionEvent(Connection.reconnecting));
    state = state.copyWith(
      mutations: state.mutations.add(GoalActing(id: 5, channel: 'nails', goal: '19', act: GoalAct.putAway, at: 1795340300)),
    );
    await _mount(tester, viewOf(state));

    expect(find.text('1 new'), findsNothing);
    await tester.tap(find.text('finished · 1'));
    await tester.pumpAndSettle();
    expect(find.textContaining('· sends when back'), findsOneWidget);
  });

  testWidgets('a thinker that sits down out of view is flown to', (tester) async {
    final notes = [for (var i = 40; i < 44; i++) _note('$i', 'Idea number $i about the booking page')];
    final screen = await _mount(tester, _state(_canvas(notes: notes)));
    await _toNotes(tester);
    await _hold(tester, '40');
    for (final id in ['41', '42', '43']) {
      tester.widget<CanvasSurface>(find.byType(CanvasSurface)).desk.toggle(id);
    }
    await tester.pumpAndSettle();
    // Looking elsewhere: where the first note was is above the screen.
    final controller = tester.widget<CanvasSurface>(find.byType(CanvasSurface)).controller;
    controller.jump(controller.camera.value.translated(const Offset(0, -1200)));
    await tester.pumpAndSettle();
    final before = _camera(tester);

    await tester.tap(find.text('Think it through'));
    await tester.pumpWidget(screen.app(_state(_canvas(notes: notes, thoughts: [
      {'id': 'p1', 'at': 1795340400, 'kind': 'think', 'notes': ['40', '41', '42', '43'], 'state': {'is': 'thinking'}},
    ]))));
    await tester.pumpAndSettle();

    expect(_camera(tester), isNot(before));
    final canvas = tester.getRect(find.byType(CanvasSurface));
    final waiting = tester.getRect(_tile('tp1.wait'));
    expect(canvas.expandToInclude(waiting), canvas);
  });

  testWidgets("sort these shows the agent's bundles, and nothing moves until a tap", (tester) async {
    final notes = [for (var i = 40; i < 55; i++) _note('$i', 'Idea number $i about the booking page')];
    final screen = await _mount(tester, _state(_canvas(notes: notes)));
    await _toNotes(tester);

    await tester.tap(find.text('sort these 15'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 600));
    expect(screen.asks.thought.single.kind, ThinkKind.sort);
    expect(find.text('// reading 15 notes…'), findsOneWidget);

    final sorted = {
      'id': 'p1',
      'at': 1795340300,
      'kind': 'sort',
      'notes': [for (var i = 40; i < 55; i++) '$i'],
      'state': {'is': 'answered'},
      'bundles': [
        {
          'notes': ['40', '41'],
          'into': {'is': 'goal', 'goal': '23'},
        },
        {
          'notes': ['42'],
          'into': {'is': 'new', 'title': 'Tidy the public site'},
        },
        {
          'notes': ['43'],
          'into': {'is': 'keep'},
        },
      ],
    };
    await tester.pumpWidget(screen.app(_state(_canvas(notes: notes, thoughts: [sorted]))));
    await tester.pumpAndSettle();

    expect(find.text('belongs to #23 Reminder email before · 2'), findsOneWidget);
    expect(find.text('could be one goal · Tidy the public site · 1'), findsOneWidget);
    expect(find.text('ideas to keep as notes · 1'), findsOneWidget);
    expect(find.text('Gather'), findsNWidgets(3));
    expect(screen.asks.acted, isEmpty);

    await tester.tap(find.text('Add 2 to Reminder email before'));
    await tester.pumpAndSettle();
    expect(screen.asks.acted.single.notes, ['40', '41']);
    expect(screen.asks.acted.single.act, isA<FileNotes>());

    desk(tester).offerSort(true);
    await tester.pump();
    await tester.tap(find.textContaining('sort these'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 600));
    final again = {...sorted, 'id': 'p2'};
    await tester.pumpWidget(screen.app(_state(_canvas(notes: notes, thoughts: [again]))));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(AtButton, 'Make a goal').last);
    await tester.pumpAndSettle();

    expect(_words(tester), 'Tidy the public site\nIdea number 42 about the booking page');
    await tester.tap(find.text('Start the goal'));
    await tester.pumpAndSettle();
    expect(screen.sent.single.notes, ['42']);
  });

  testWidgets('a thought that failed keeps its card and offers another try', (tester) async {
    final failed = {
      'id': '80',
      'at': 1795340300,
      'kind': 'think',
      'notes': ['61'],
      'state': {'is': 'failed', 'reason': 'codex did not start'},
    };
    final screen = await _mount(tester, _state(_canvas(notes: _three, thoughts: [failed])), size: const Size(800, 1200));
    tester.widget<CanvasSurface>(find.byType(CanvasSurface)).controller.jump(const Camera(offset: Offset(20, -200)));
    await tester.pumpAndSettle();

    expect(find.text("// it didn't think it through"), findsOneWidget);
    expect(find.text('codex did not start'), findsOneWidget);
    await tester.tap(find.text('Try again'));
    await tester.pumpAndSettle();
    expect(screen.asks.retried, ['80']);
  });

  group('the keyboard', () {
    testWidgets('a pan or a pinch while typing keeps the note and its keyboard', (tester) async {
      final screen = await _pushed(tester, _state(_canvas(notes: _three)));
      await _type(tester, '62', words: 'Gift cards by email');
      final before = _camera(tester);

      await tester.dragFrom(_bareSpot(tester), const Offset(-60, -40));
      await tester.pumpAndSettle();
      expect(_camera(tester), isNot(before));
      expect(desk(tester).typing?.card?.id, '62');
      expect(_keyboardAsked(tester), isTrue);

      // One finger rests while the other pinches.
      final spot = _bareSpot(tester);
      final resting = await tester.startGesture(spot);
      final moving = await tester.startGesture(spot - const Offset(100, 100));
      await moving.moveBy(const Offset(-30, -30));
      await moving.up();
      await resting.up();
      await tester.pumpAndSettle();
      expect(desk(tester).typing?.card?.id, '62');
      expect(_keyboardAsked(tester), isTrue);
      expect(screen.asks.added, isEmpty);
    });

    testWidgets('a tap away ends the note and starts no other', (tester) async {
      final screen = await _pushed(tester, _state(_canvas(notes: _three)));
      await _type(tester, '62', words: 'Gift cards by email');

      final finger = await tester.startGesture(_bareSpot(tester));
      await finger.moveBy(const Offset(3, 3));
      await finger.up();
      await tester.pumpAndSettle();

      expect(screen.asks.edited.single.note, '62');
      expect(desk(tester).typing, isNull);
      expect(_keyboardAsked(tester), isFalse);
    });

    testWidgets('a touch that catches the canvas in flight keeps the note', (tester) async {
      await _pushed(tester, _state(_canvas(notes: _three)));
      await _type(tester, '62');
      final spot = _bareSpot(tester);

      await tester.flingFrom(spot, const Offset(0, -120), 1500);
      await tester.pump(const Duration(milliseconds: 16));
      final surface = tester.widget<CanvasSurface>(find.byType(CanvasSurface));
      expect(surface.controller.moving, isTrue);
      await tester.tapAt(spot);
      await tester.pumpAndSettle();

      expect(desk(tester).typing?.card?.id, '62');
      expect(_keyboardAsked(tester), isTrue);
    });

    testWidgets('a tap on the edge of the note being typed keeps it', (tester) async {
      await _pushed(tester, _state(_canvas(notes: _three)));
      await _type(tester, '62');

      await tester.tapAt(tester.getTopLeft(_tile('62')) + const Offset(4, 4));
      await tester.pumpAndSettle();

      expect(desk(tester).typing?.card?.id, '62');
      expect(_keyboardAsked(tester), isTrue);
    });

    testWidgets('a tap on another note ends the one typed and picks it up', (tester) async {
      final screen = await _pushed(tester, _state(_canvas(notes: _three)));
      await _type(tester, '62', words: 'Gift cards by email');

      await tester.tap(_tile('61'));
      await tester.pumpAndSettle();

      expect(screen.asks.edited.single.note, '62');
      expect(desk(tester).typing, isNull);
      expect(desk(tester).gathered, ['61']);
      expect(_keyboardAsked(tester), isFalse);

      await tester.tap(_tile('61'));
      await tester.pumpAndSettle();
      expect(tester.widget<EditableText>(_fieldIn('61')).focusNode.hasFocus, isTrue);
      expect(_keyboardAsked(tester), isTrue);
    });

    testWidgets('holding a note while another is typed ends it and gathers', (tester) async {
      final screen = await _pushed(tester, _state(_canvas(notes: _three)));
      await _type(tester, '62', words: 'Gift cards by email');

      await _hold(tester, '61');

      expect(screen.asks.edited.single.note, '62');
      expect(desk(tester).typing, isNull);
      expect(find.text('1 gathered'), findsOneWidget);
      expect(_keyboardAsked(tester), isFalse);
    });

    testWidgets('a pinch out until the note is part of the pile ends it', (tester) async {
      final screen = await _pushed(tester, _state(_canvas(notes: _three)));
      await _type(tester, '62', words: 'Gift cards by email');
      final spot = _bareSpot(tester);

      final one = await tester.startGesture(spot);
      final two = await tester.startGesture(spot - const Offset(200, 200));
      await one.moveBy(const Offset(-70, -70));
      await two.moveBy(const Offset(70, 70));
      await tester.pump();
      expect(desk(tester).typing, isNotNull, reason: 'the fingers may still come back');
      await one.up();
      await two.up();
      await tester.pumpAndSettle();

      expect(_camera(tester).scale, lessThan(0.85));
      expect(desk(tester).typing, isNull);
      expect(screen.asks.edited.single.note, '62');
    });

    testWidgets('the keyboard moving under a finger leaves the canvas to the finger', (tester) async {
      await _pushed(tester, _state(_canvas(notes: _three)));
      await _type(tester, '62');

      final finger = await tester.startGesture(_bareSpot(tester) - const Offset(0, 200));
      await finger.moveBy(const Offset(0, 150));
      await finger.moveBy(const Offset(0, 150));
      await tester.pump();
      final held = _camera(tester);
      tester.view.viewInsets = const FakeViewPadding(bottom: 600);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      expect(_camera(tester), held);
      await finger.up();
      await tester.pumpAndSettle();
    });

    testWidgets('a rising keyboard brings the note up one way, and putting it away moves nothing back', (tester) async {
      await _pushed(tester, _state(_canvas(notes: _three)));
      await tester.dragFrom(_bareSpot(tester), const Offset(0, 250));
      await tester.pumpAndSettle();
      await tester.tap(_tile('62'));
      await tester.pump();

      var last = _camera(tester).offset.dy;
      for (var up = 40.0; up <= 520; up += 40) {
        tester.view.viewInsets = FakeViewPadding(bottom: up);
        await tester.pump(const Duration(milliseconds: 16));
        expect(_camera(tester).offset.dy, lessThanOrEqualTo(last + 0.5));
        last = _camera(tester).offset.dy;
      }
      await tester.pumpAndSettle();
      final canvas = tester.getRect(find.byType(CanvasSurface));
      expect(tester.getRect(_tile('62')).bottom, lessThanOrEqualTo(canvas.bottom));

      final brought = _camera(tester);
      await _keyboardAway(tester);
      expect(_camera(tester), brought);
    });

    testWidgets('putting the keyboard away ends the note and stays on the canvas', (tester) async {
      final screen = await _pushed(tester, _state(_canvas(notes: _three)));
      await _type(tester, '62', words: 'Gift cards by email');

      await _keyboardAway(tester);

      expect(screen.asks.edited.single.note, '62');
      expect(desk(tester).typing, isNull);
      expect(screen.left, 0);
      await _back(tester);
      expect(screen.left, 1);
    });

    for (final way in ['Back', 'Escape', 'the back arrow']) {
      testWidgets('$way steps out one layer at a time: the note, the gathering, the dock, the canvas', (tester) async {
        final screen = await _pushed(tester, _state(_canvas(notes: _three)));
        Future<void> out() async {
          switch (way) {
            case 'Back':
              await _back(tester);
            case 'Escape':
              await tester.sendKeyEvent(LogicalKeyboardKey.escape);
              await tester.pumpAndSettle();
            default:
              await tester.tap(find.bySemanticsLabel('Back to Home'));
              await tester.pumpAndSettle();
          }
        }

        tester.widget<CanvasHead>(find.byType(CanvasHead)).onWaiting!();
        await tester.pumpAndSettle();
        final dock = find.byType(AttentionDock);
        bool docked() => tester.widget<AttentionDock>(dock).view != null;
        expect(docked(), isTrue);
        desk(tester).gather(['61']);
        await tester.pumpAndSettle();
        desk(tester).edit(desk(tester).aside.card('62')!, const Offset(0, 0));
        await tester.pumpAndSettle();
        await tester.enterText(_fieldIn('62'), 'Gift cards by email');

        await out();
        expect(desk(tester).typing, isNull);
        // Escape is the one way out that puts the note back as it was.
        expect(screen.asks.edited.map((note) => note.note), way == 'Escape' ? isEmpty : ['62']);
        expect(desk(tester).gathered, ['61']);
        await out();
        expect(desk(tester).gathered, isEmpty);
        expect(docked(), isTrue);
        await out();
        expect(docked(), isFalse);
        expect(screen.left, 0);
        await out();
        expect(screen.left, 1);
      });
    }

    testWidgets('a canvas that is swiped away keeps what was being typed', (tester) async {
      final screen = await _pushed(tester, _state(_canvas(notes: _three)));
      await _type(tester, '62', words: 'Gift cards by email');

      screen.navigator.currentState!.pop();
      await tester.pumpAndSettle();

      expect(screen.asks.edited.single.note, '62');
      expect(tester.takeException(), isNull);
    });

    testWidgets('leaving the app keeps the note, and coming back raises no keyboard', (tester) async {
      final screen = await _pushed(tester, _state(_canvas(notes: _three)));
      await _type(tester, '62', words: 'Gift cards by email');

      for (final to in [AppLifecycleState.inactive, AppLifecycleState.hidden, AppLifecycleState.paused]) {
        tester.binding.handleAppLifecycleStateChanged(to);
      }
      await tester.pump();
      for (final to in [AppLifecycleState.hidden, AppLifecycleState.inactive, AppLifecycleState.resumed]) {
        tester.binding.handleAppLifecycleStateChanged(to);
      }
      await tester.pumpAndSettle();

      expect(screen.asks.edited.single.note, '62');
      expect(desk(tester).typing, isNull);
      expect(_keyboardAsked(tester), isFalse);
    });

    testWidgets('words still being read when a goal opens are kept without a keyboard', (tester) async {
      final voice = _Voice();
      final screen = await _pushed(tester, _state(_canvas(notes: _three)), voice: voice);
      final held = desk(tester);
      unawaited(held.listen(still: true));
      await tester.pump();
      unawaited(held.heard(kept: true));
      await tester.pump(const Duration(seconds: 1));
      tester.widget<CanvasSurface>(find.byType(CanvasSurface)).onOpenGoal('23');
      await tester.pump(const Duration(seconds: 1));

      voice.words.complete('Ask about parking');
      await tester.pumpAndSettle();

      expect(screen.asks.added.single.text, 'Ask about parking');
      expect(_keyboardAsked(tester), isFalse);
      screen.navigator.currentState!.pop();
      await tester.pumpAndSettle();
      expect(desk(tester).typing, isNull);
      expect(_keyboardAsked(tester), isFalse);
    });

    testWidgets('an answer being typed outlasts a pan, and a tap away only closes it', (tester) async {
      final screen = await _pushed(tester, _state(_canvas(notes: _three, thoughts: [_asking])));
      final surface = tester.widget<CanvasSurface>(find.byType(CanvasSurface));
      final card = surface.controller.layout.notes['t80.0']!;
      surface.controller.jump(Camera.placing(card.topLeft, const Offset(60, 60), 1));
      await tester.pumpAndSettle();
      final answer = find.descendant(of: _tile('t80.0'), matching: find.byType(EditableText));
      await tester.tap(answer);
      await tester.pumpAndSettle();
      tester.view.viewInsets = const FakeViewPadding(bottom: _keyboard);
      await tester.pumpAndSettle();
      await tester.enterText(answer, 'The booking');

      await tester.dragFrom(_bareSpot(tester), const Offset(-700, 0));
      await tester.pumpAndSettle();
      expect(_keyboardAsked(tester), isTrue);
      surface.controller.jump(Camera.placing(card.topLeft, const Offset(60, 60), 1));
      await tester.pumpAndSettle();
      expect(tester.widget<EditableText>(answer).controller.text, 'The booking');
      expect(tester.widget<EditableText>(answer).focusNode.hasFocus, isTrue);

      await tester.tapAt(_bareSpot(tester));
      await tester.pumpAndSettle();
      expect(_keyboardAsked(tester), isFalse);
      expect(desk(tester).typing, isNull);
      expect(screen.asks.added, isEmpty);
    });

    testWidgets('putting the keyboard away lets go of an answer', (tester) async {
      await _pushed(tester, _state(_canvas(notes: _three, thoughts: [_asking])));
      final surface = tester.widget<CanvasSurface>(find.byType(CanvasSurface));
      surface.controller.jump(Camera.placing(surface.controller.layout.notes['t80.0']!.topLeft, const Offset(60, 60), 1));
      await tester.pumpAndSettle();
      final answer = find.descendant(of: _tile('t80.0'), matching: find.byType(EditableText));
      await tester.tap(answer);
      await tester.pumpAndSettle();
      tester.view.viewInsets = const FakeViewPadding(bottom: _keyboard);
      await tester.pumpAndSettle();

      await _keyboardAway(tester);

      expect(tester.widget<EditableText>(answer).focusNode.hasFocus, isFalse);
    });
  });

  group('tapping a note', () {
    testWidgets('the first tap picks it up and opens no keyboard', (tester) async {
      await _pushed(tester, _state(_canvas(notes: _three)));

      await tester.tap(_tile('62'));
      await tester.pumpAndSettle();

      expect(desk(tester).gathered, ['62']);
      expect(tester.widget<NoteTile>(_tile('62')).gathered, isTrue);
      expect(find.text('1 gathered'), findsOneWidget);
      expect(desk(tester).typing, isNull);
      expect(_keyboardAsked(tester), isFalse);
    });

    testWidgets('a tap on the only one picked writes in it', (tester) async {
      await _pushed(tester, _state(_canvas(notes: _three)));

      await _tapTwice(tester, '62');

      expect(desk(tester).typing?.card?.id, '62');
      expect(desk(tester).gathered, isEmpty);
      expect(_keyboardAsked(tester), isTrue);
    });

    testWidgets('more notes join it, and with two or more a tap puts one down', (tester) async {
      await _pushed(tester, _state(_canvas(notes: _three)));

      for (final id in ['62', '61']) {
        await tester.tap(_tile(id));
        await tester.pumpAndSettle();
      }
      expect(desk(tester).gathered, ['62', '61']);
      await tester.tap(_tile('62'));
      await tester.pumpAndSettle();

      expect(desk(tester).gathered, ['61']);
      expect(desk(tester).typing, isNull);
    });

    testWidgets("an agent's note, which can't be written in, is put down by the second tap", (tester) async {
      final found = {..._note('64', 'The footer links to nothing'), 'by': _hermes};
      await _pushed(tester, _state(_canvas(notes: [found])));

      await tester.tap(_tile('64'));
      await tester.pumpAndSettle();
      expect(desk(tester).gathered, ['64']);
      await tester.tap(_tile('64'));
      await tester.pumpAndSettle();

      expect(desk(tester).gathered, isEmpty);
      expect(desk(tester).typing, isNull);
    });

    testWidgets('one tap writes in a note that did not go', (tester) async {
      var state = _state(_canvas(notes: _three));
      state = state.copyWith(
        mutations: state.mutations.add(NoteAdd(id: 7, channel: 'nails', text: 'Waitlist', at: 1795340200)),
      );
      state = reduce(state, _event('{"type":"canvas_act_failed","request":7,"reason":"no board here"}'));
      await _pushed(tester, viewOf(state));
      final surface = tester.widget<CanvasSurface>(find.byType(CanvasSurface));
      surface.controller.jump(Camera.placing(surface.controller.layout.notes['p7']!.topLeft, const Offset(60, 60), 1));
      await tester.pumpAndSettle();

      await tester.tap(_tile('p7'));
      await tester.pumpAndSettle();

      expect(desk(tester).typing?.card?.id, 'p7');
      expect(desk(tester).gathered, isEmpty);
    });

    testWidgets('a double tap on bare canvas puts a picked note down and writes', (tester) async {
      final screen = await _pushed(tester, _state(_canvas(notes: _three)));
      await tester.tap(_tile('62'));
      await tester.pumpAndSettle();

      await _doubleTap(tester, _bareSpot(tester));

      expect(desk(tester).gathered, isEmpty);
      expect(desk(tester).typing?.card, isNull);
      expect(desk(tester).typing, isNotNull);
      expect(screen.asks.added, isEmpty);
    });
  });

  group('putting several down', () {
    testWidgets('a tap on bare canvas says so, and undo picks them up again', (tester) async {
      await _pushed(tester, _state(_canvas(notes: _three)));
      await _hold(tester, '62');
      await _hold(tester, '61');

      await tester.tapAt(_bareSpot(tester));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 600));

      expect(desk(tester).gathered, isEmpty);
      expect(find.text('cleared'), findsOneWidget);
      expect(desk(tester).typing, isNull);
      await tester.tap(find.text('undo'));
      await tester.pumpAndSettle();

      expect(desk(tester).gathered, ['62', '61']);
      expect(find.text('2 gathered'), findsOneWidget);
      expect(desk(tester).line, isNull);
    });

    testWidgets('a double tap puts them down, offers the way back and writes nothing', (tester) async {
      await _pushed(tester, _state(_canvas(notes: _three)));
      await _hold(tester, '62');
      await _hold(tester, '61');

      await _doubleTap(tester, _bareSpot(tester));

      expect(desk(tester).typing, isNull);
      expect(desk(tester).line?.undo, isNotNull);
      await tester.pump(const Duration(seconds: 10));
    });

    testWidgets('one picked note goes without a word, as does the clear key', (tester) async {
      await _pushed(tester, _state(_canvas(notes: _three)));
      await _hold(tester, '62');
      await tester.tapAt(_bareSpot(tester));
      await tester.pumpAndSettle(const Duration(milliseconds: 400));
      expect(desk(tester).gathered, isEmpty);
      expect(desk(tester).line, isNull);

      await _hold(tester, '62');
      await _hold(tester, '61');
      await tester.tap(find.text('clear'));
      await tester.pumpAndSettle();
      expect(desk(tester).line, isNull);
    });
  });

  group('writing on bare canvas', () {
    testWidgets('a single tap writes nothing', (tester) async {
      final screen = await _pushed(tester, _state(_canvas(notes: _three)));
      final before = _camera(tester);
      await tester.tapAt(_bareSpot(tester));
      await tester.pumpAndSettle();

      expect(desk(tester).typing, isNull);
      expect(_keyboardAsked(tester), isFalse);
      expect(_camera(tester), before);
      expect(screen.asks.added, isEmpty);
    });

    testWidgets('a double tap types a note on the spot', (tester) async {
      await _pushed(tester, _state(_canvas(notes: _three)));
      final spot = _bareSpot(tester);
      final world = _camera(tester).toWorld(spot - tester.getTopLeft(find.byType(CanvasSurface)));

      await _doubleTap(tester, spot);

      expect(desk(tester).typing?.at, world - const Offset(24, 24));
      expect(_keyboardAsked(tester), isTrue);
    });

    testWidgets('taps too far apart in time or place are two single taps', (tester) async {
      await _pushed(tester, _state(_canvas(notes: _three)));
      final spot = _bareSpot(tester);

      await tester.tapAt(spot);
      await tester.pump(kDoubleTapTimeout + const Duration(milliseconds: 20));
      await tester.tapAt(spot);
      await tester.pumpAndSettle(const Duration(milliseconds: 400));
      expect(desk(tester).typing, isNull);

      await tester.tapAt(spot);
      await tester.pump(const Duration(milliseconds: 80));
      await tester.tapAt(spot - const Offset(0, kDoubleTapSlop + 20));
      await tester.pumpAndSettle();
      expect(desk(tester).typing, isNull);
    });

    testWidgets('a pan between two taps keeps them apart', (tester) async {
      await _pushed(tester, _state(_canvas(notes: _three)));
      final spot = _bareSpot(tester);

      await tester.tapAt(spot);
      await tester.pump(const Duration(milliseconds: 40));
      await tester.dragFrom(spot, const Offset(0, -30));
      await tester.pump(const Duration(milliseconds: 40));
      await tester.tapAt(spot);
      await tester.pumpAndSettle();

      expect(desk(tester).typing, isNull);
    });

    testWidgets('the tap that closes the dock is no half of a double tap', (tester) async {
      await _pushed(tester, _state(_canvas(notes: _three)));
      tester.widget<CanvasHead>(find.byType(CanvasHead)).onWaiting!();
      await tester.pumpAndSettle();
      final spot = _bareSpot(tester, over: tester.getTopLeft(find.byType(DockGrab)).dy);

      await tester.tapAt(spot);
      await tester.pump(const Duration(milliseconds: 80));
      await tester.tapAt(spot);
      await tester.pumpAndSettle();

      expect(tester.widget<AttentionDock>(find.byType(AttentionDock)).view, isNull);
      expect(desk(tester).typing, isNull);
    });
  });

  group('gestures', () {
    bool docked(WidgetTester tester) => tester.widget<AttentionDock>(find.byType(AttentionDock)).view != null;

    Future<void> openDock(WidgetTester tester) async {
      tester.widget<CanvasHead>(find.byType(CanvasHead)).onWaiting!();
      await tester.pumpAndSettle();
      expect(docked(tester), isTrue);
    }

    testWidgets('a tap on the canvas with the dock open only closes the dock', (tester) async {
      final screen = await _pushed(tester, _state(_canvas(notes: _three)));
      await openDock(tester);

      await tester.tapAt(_bareSpot(tester, over: tester.getTopLeft(find.byType(DockGrab)).dy));
      await tester.pumpAndSettle();

      expect(docked(tester), isFalse);
      expect(desk(tester).typing, isNull);
      expect(_keyboardAsked(tester), isFalse);
      expect(screen.asks.added, isEmpty);
    });

    testWidgets('a tap on a note with the dock open closes the dock and leaves the note shut', (tester) async {
      await _pushed(tester, _state(_canvas(notes: _three)));
      await openDock(tester);
      final surface = tester.widget<CanvasSurface>(find.byType(CanvasSurface));
      surface.controller.jump(Camera.placing(surface.controller.layout.notes['62']!.topLeft, const Offset(60, 40), 1));
      await tester.pumpAndSettle();

      await tester.tap(_tile('62'));
      await tester.pumpAndSettle();

      expect(docked(tester), isFalse);
      expect(desk(tester).gathered, isEmpty);
      expect(desk(tester).typing, isNull);
      expect(_keyboardAsked(tester), isFalse);

      await tester.tap(_tile('62'));
      await tester.pumpAndSettle();
      expect(desk(tester).gathered, ['62']);
    });

    testWidgets('a tap on a note while an answer has the keyboard only lets the answer go', (tester) async {
      await _pushed(tester, _state(_canvas(notes: _three, thoughts: [_asking])));
      final surface = tester.widget<CanvasSurface>(find.byType(CanvasSurface));
      surface.controller.jump(Camera.placing(surface.controller.layout.notes['t80.0']!.topLeft, const Offset(60, 60), 1));
      await tester.pumpAndSettle();
      final answer = find.descendant(of: _tile('t80.0'), matching: find.byType(EditableText));
      await tester.tap(answer);
      await tester.pumpAndSettle();
      surface.controller.jump(Camera.placing(surface.controller.layout.notes['62']!.topLeft, const Offset(60, 60), 1));
      await tester.pumpAndSettle();

      await tester.tap(_tile('62'));
      await tester.pumpAndSettle();

      expect(desk(tester).typing, isNull);
      expect(desk(tester).answering, isNull);
      expect(_keyboardAsked(tester), isFalse);
    });

    /// The haptic ticks asked of the phone from now on.
    List<MethodCall> ticks(WidgetTester tester) {
      final calls = <MethodCall>[];
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'HapticFeedback.vibrate') calls.add(call);
        return null;
      });
      addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, null));
      return calls;
    }

    bool lifted(WidgetTester tester, String id) => tester.widget<NoteTile>(_tile(id)).lifted;

    testWidgets('a quick drag that starts on a note pans the canvas', (tester) async {
      final screen = await _pushed(tester, _state(_canvas(notes: _three)));
      final before = _camera(tester);
      final world = tester.widget<CanvasSurface>(find.byType(CanvasSurface)).controller.layout.notes['62'];

      final finger = await tester.startGesture(tester.getCenter(_tile('62')));
      await finger.moveBy(const Offset(-80, 0), timeStamp: const Duration(milliseconds: 60));
      await tester.pump();
      expect(_camera(tester).offset.dx, lessThan(before.offset.dx - 20));
      expect(lifted(tester, '62'), isFalse);
      // Resting after it moved takes no hold.
      await tester.pump(_held);
      expect(lifted(tester, '62'), isFalse);
      await finger.up(timeStamp: const Duration(milliseconds: 600));
      await tester.pumpAndSettle();

      expect(tester.widget<CanvasSurface>(find.byType(CanvasSurface)).controller.layout.notes['62'], world);
      expect(screen.asks.acted, isEmpty);
      expect(desk(tester).gathered, isEmpty);
      expect(desk(tester).typing, isNull);
    });

    testWidgets('a hold lifts a note with a tick, and letting go gathers it', (tester) async {
      await _pushed(tester, _state(_canvas(notes: _three)));
      final tick = ticks(tester);

      final finger = await tester.startGesture(tester.getCenter(_tile('62')));
      await tester.pump(const Duration(milliseconds: 300));
      expect(lifted(tester, '62'), isFalse);
      await tester.pump(_held);
      expect(lifted(tester, '62'), isTrue);
      expect(tick, hasLength(1));
      expect(desk(tester).gathered, isEmpty);
      await finger.moveBy(const Offset(3, 3));
      await finger.up();
      await tester.pumpAndSettle();

      expect(lifted(tester, '62'), isFalse);
      expect(desk(tester).gathered, ['62']);
      expect(desk(tester).typing, isNull);
    });

    testWidgets('a note held on gathers under the finger with a second tick, and letting go leaves it so', (tester) async {
      await _pushed(tester, _state(_canvas(notes: _three)));
      final tick = ticks(tester);

      final finger = await tester.startGesture(tester.getCenter(_tile('62')));
      await tester.pump(canvasGather - const Duration(milliseconds: 20));
      expect(desk(tester).gathered, isEmpty);
      await tester.pump(const Duration(milliseconds: 40));
      expect(desk(tester).gathered, ['62']);
      expect(lifted(tester, '62'), isTrue);
      expect(tick, hasLength(2));
      await tester.pump(canvasGather);
      await finger.up();
      await tester.pumpAndSettle();

      expect(desk(tester).gathered, ['62']);
      expect(lifted(tester, '62'), isFalse);
      expect(tick, hasLength(2));
      expect(desk(tester).typing, isNull);
    });

    testWidgets('a gathered note held on is put down under the finger', (tester) async {
      await _pushed(tester, _state(_canvas(notes: _three)));
      await _hold(tester, '62');

      final finger = await tester.startGesture(tester.getCenter(_tile('62')));
      await tester.pump(canvasGather);
      expect(desk(tester).gathered, isEmpty);
      await finger.up();
      await tester.pumpAndSettle();

      expect(desk(tester).gathered, isEmpty);
      expect(lifted(tester, '62'), isFalse);
    });

    testWidgets('a note gathered under the finger still moves with it and stays gathered', (tester) async {
      final screen = await _pushed(tester, _state(_canvas(notes: _three)));
      final surface = tester.widget<CanvasSurface>(find.byType(CanvasSurface));
      final stood = surface.controller.layout.notes['62']!.topLeft;
      final spot = _bareSpot(tester, over: tester.getRect(find.byType(CanvasSurface)).bottom - 150);
      final from = tester.getCenter(_tile('62'));

      final finger = await tester.startGesture(from);
      await tester.pump(canvasGather);
      await tester.pump(const Duration(milliseconds: 500));
      final camera = _camera(tester);
      await finger.moveTo(spot);
      await tester.pump();
      expect(lifted(tester, '62'), isTrue);
      expect(tester.getCenter(_tile('62')), offsetMoreOrLessEquals(spot, epsilon: 2));
      await finger.up();
      await tester.pumpAndSettle();

      expect(_camera(tester), camera);
      expect(surface.controller.layout.notes['62']!.topLeft, offsetMoreOrLessEquals(stood + (spot - from) / camera.scale, epsilon: 2));
      expect(desk(tester).gathered, ['62']);
      expect(lifted(tester, '62'), isFalse);
      expect(screen.asks.acted, isEmpty);
    });

    testWidgets('a note that moves before it gathers is never gathered', (tester) async {
      await _pushed(tester, _state(_canvas(notes: _three)));
      final spot = _bareSpot(tester);

      final finger = await tester.startGesture(tester.getCenter(_tile('62')));
      await tester.pump(_held);
      await finger.moveTo(spot);
      await tester.pump(canvasGather);
      expect(desk(tester).gathered, isEmpty);
      await finger.up();
      await tester.pumpAndSettle();

      expect(desk(tester).gathered, isEmpty);
    });

    testWidgets('a lifted note moves with the finger and is put where it is let go', (tester) async {
      final screen = await _pushed(tester, _state(_canvas(notes: _three)));
      final surface = tester.widget<CanvasSurface>(find.byType(CanvasSurface));
      final camera = _camera(tester);
      final stood = surface.controller.layout.notes['62']!.topLeft;
      final spot = _bareSpot(tester);
      final from = tester.getCenter(_tile('62'));

      final finger = await tester.startGesture(from);
      await tester.pump(_held);
      await finger.moveTo(spot);
      await tester.pump();
      expect(tester.getCenter(_tile('62')), offsetMoreOrLessEquals(spot, epsilon: 2));
      await finger.up();
      await tester.pumpAndSettle();

      expect(_camera(tester), camera);
      expect(surface.controller.layout.notes['62']!.topLeft, offsetMoreOrLessEquals(stood + (spot - from) / camera.scale, epsilon: 2));
      expect(desk(tester).gathered, isEmpty);
      expect(screen.asks.acted, isEmpty);
    });

    testWidgets('a lifted note the system takes the finger from is put down ungathered', (tester) async {
      await _pushed(tester, _state(_canvas(notes: _three)));

      final finger = await tester.startGesture(tester.getCenter(_tile('62')));
      await tester.pump(_held);
      await finger.cancel();
      await tester.pumpAndSettle();

      expect(lifted(tester, '62'), isFalse);
      expect(desk(tester).gathered, isEmpty);
    });

    /// A second finger comes down at [at] and the two draw apart.
    Future<void> pinch(WidgetTester tester, TestGesture first, Offset at) async {
      final second = await tester.startGesture(at);
      await tester.pump();
      await second.moveBy(const Offset(-30, -40));
      await first.moveBy(const Offset(30, 40));
      await tester.pump();
      await second.up();
      await first.up();
      await tester.pumpAndSettle();
    }

    testWidgets('a second finger abandons the rectangle and pinches', (tester) async {
      await _pushed(tester, _state(_canvas(notes: _three)));
      final before = _camera(tester).scale;
      final from = _bareSpot(tester);

      final finger = await tester.startGesture(from);
      await tester.pump(_held);
      await finger.moveTo(tester.getRect(find.byType(CanvasSurface)).topLeft + const Offset(10, 10));
      await tester.pump();
      await pinch(tester, finger, from - const Offset(120, 0));

      expect(desk(tester).gathered, isEmpty);
      expect(_camera(tester).scale, isNot(before));
    });

    testWidgets('a second finger puts a carried note back and pinches', (tester) async {
      final screen = await _mount(tester, _state(_canvas(notes: _three)), size: const Size(800, 1200));
      final surface = tester.widget<CanvasSurface>(find.byType(CanvasSurface));
      surface.controller.jump(const Camera(scale: 0.9, offset: Offset(20, 20)));
      await tester.pumpAndSettle();
      final stood = surface.controller.layout.notes['61'];
      final region = surface.controller.camera.value.rectToScreen(surface.controller.layout.regions['23']!);
      final origin = tester.getTopLeft(find.byType(CanvasSurface));

      final finger = await tester.startGesture(tester.getCenter(_tile('61')));
      await tester.pump(_held);
      await finger.moveTo(origin + region.center);
      await tester.pump();
      await pinch(tester, finger, origin + region.center + const Offset(0, 160));

      expect(screen.asks.acted, isEmpty);
      expect(lifted(tester, '61'), isFalse);
      expect(surface.controller.layout.notes['61'], stood);
      expect(surface.desk.over.value, isNull);
      expect(surface.controller.camera.value.scale, isNot(0.9));
      final drawn = surface.controller.camera.value.rectToScreen(stood!);
      expect(tester.getTopLeft(_tile('61')), offsetMoreOrLessEquals(origin + drawn.topLeft, epsilon: 2));
    });

    testWidgets('a second finger on another note while one is lifted pinches and gathers neither', (tester) async {
      await _pushed(tester, _state(_canvas(notes: _three)));
      final before = _camera(tester).scale;

      final finger = await tester.startGesture(tester.getCenter(_tile('62')));
      await tester.pump(_held);
      await pinch(tester, finger, tester.getCenter(_tile('61')));

      expect(lifted(tester, '62'), isFalse);
      expect(desk(tester).gathered, isEmpty);
      expect(desk(tester).typing, isNull);
      expect(_camera(tester).scale, isNot(before));
    });

    const edge = 40.0;

    /// A phone with gesture navigation, [id] standing across its left edge.
    Future<(_Screen, Offset, Offset)> atTheEdge(WidgetTester tester, String id) async {
      tester.view.systemGestureInsets = const FakeViewPadding(left: edge, right: edge);
      final screen = await _pushed(tester, _state(_canvas(notes: _three)));
      final surface = tester.widget<CanvasSurface>(find.byType(CanvasSurface));
      final note = surface.controller.layout.notes[id]!;
      surface.controller.jump(Camera.placing(note.topLeft, const Offset(4, 300), 1));
      await tester.pumpAndSettle();
      final on = tester.getTopLeft(_tile(id)) + const Offset(12, 20);
      expect(on.dx, lessThan(edge));
      return (screen, on, Offset(tester.view.physicalSize.width - 10, _bareSpot(tester).dy));
    }

    testWidgets('a tap that starts at the screen edge writes nothing', (tester) async {
      final (screen, note, right) = await atTheEdge(tester, '62');
      final surface = tester.widget<CanvasSurface>(find.byType(CanvasSurface));
      expect(
        surface.controller.layout.notes.values.followedBy(surface.controller.layout.regions.values),
        everyElement(predicate<Rect>((rect) => !rect.contains(_camera(tester).toWorld(right - tester.getTopLeft(find.byType(CanvasSurface)))))),
      );

      for (final at in [note, right]) {
        await _doubleTap(tester, at);
        expect(desk(tester).typing, isNull, reason: '$at');
        expect(_keyboardAsked(tester), isFalse, reason: '$at');
      }
      expect(screen.asks.added, isEmpty);

      expect(desk(tester).gathered, isEmpty);
      await tester.tapAt(note + const Offset(edge, 0));
      await tester.pumpAndSettle();
      expect(desk(tester).gathered, ['62']);
    });

    testWidgets('a finger resting at the screen edge takes hold of nothing and pans', (tester) async {
      final (_, note, right) = await atTheEdge(tester, '62');

      for (final (at, by) in [(note, const Offset(60, 0)), (right, const Offset(-60, 0))]) {
        final before = _camera(tester);
        final finger = await tester.startGesture(at);
        await tester.pump(_held);
        expect(lifted(tester, '62'), isFalse);
        await finger.moveBy(by);
        await tester.pump();
        expect(_camera(tester).offset.dx - before.offset.dx, isNot(0), reason: '$at');
        await finger.up();
        await tester.pumpAndSettle();
        expect(desk(tester).gathered, isEmpty, reason: '$at');
      }
    });

    testWidgets('an edge swipe the system takes leaves the canvas where it was', (tester) async {
      final (_, note, _) = await atTheEdge(tester, '62');
      final before = _camera(tester);

      final finger = await tester.startGesture(note);
      await finger.moveBy(const Offset(40, 0));
      await finger.moveBy(const Offset(40, 0));
      await tester.pump();
      expect(_camera(tester), isNot(before));
      await finger.cancel();
      await tester.pumpAndSettle();

      expect(_camera(tester).offset, offsetMoreOrLessEquals(before.offset, epsilon: 0.5));
      expect(_camera(tester).scale, before.scale);
    });

    testWidgets("a swipe right on the head closes what is open a layer at a time before it leaves", (tester) async {
      final screen = await _pushed(tester, _state(_canvas(notes: _three)), level: true);
      Future<void> swipe(double by) async {
        final head = tester.getRect(find.byType(CanvasHead));
        await tester.timedDragFrom(Offset(70, head.center.dy), Offset(by, 0), const Duration(milliseconds: 400));
        await tester.pumpAndSettle();
      }

      await openDock(tester);
      desk(tester).gather(['61']);
      await tester.pumpAndSettle();
      desk(tester).edit(desk(tester).aside.card('62')!, const Offset(0, 0));
      await tester.pumpAndSettle();
      await tester.enterText(_fieldIn('62'), 'Gift cards by email');
      final stood = tester.getTopLeft(find.byType(CanvasHead));

      // Short of landing it closes nothing.
      await swipe(90);
      expect(desk(tester).typing, isNotNull);

      final finger = await tester.startGesture(Offset(70, tester.getCenter(find.byType(CanvasHead)).dy));
      await finger.moveBy(const Offset(40, 0));
      await finger.moveBy(const Offset(240, 0));
      await tester.pump();
      expect(tester.getTopLeft(find.byType(CanvasHead)), stood, reason: 'the level stays put');
      await finger.up();
      await tester.pumpAndSettle();
      expect(desk(tester).typing, isNull);
      expect(screen.asks.edited.single.note, '62');
      expect(desk(tester).gathered, ['61']);

      await swipe(280);
      expect(desk(tester).gathered, isEmpty);
      expect(docked(tester), isTrue);
      await swipe(280);
      expect(docked(tester), isFalse);
      expect(screen.left, 0);
      await swipe(280);
      expect(screen.left, 1);
    });

    testWidgets('a tap on the canvas while a box beside it has the keyboard only closes it', (tester) async {
      tester.view.physicalSize = const Size(900, 915);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final screen = _Screen();
      final box = FocusNode();
      addTearDown(box.dispose);
      await tester.pumpWidget(screen._shell(
        home: Row(children: [
          Expanded(child: screen._workspace(_state(_canvas(notes: _three)))),
          SizedBox(width: 300, child: Material(child: TextField(focusNode: box))),
        ]),
      ));
      await tester.pumpAndSettle();
      await _toNotes(tester);

      for (final at in [() => _bareSpot(tester), () => tester.getCenter(_tile('62'))]) {
        box.requestFocus();
        await tester.pumpAndSettle();
        await tester.tapAt(at());
        await tester.pumpAndSettle();
        expect(box.hasFocus, isFalse);
        expect(desk(tester).typing, isNull);
        expect(_keyboardAsked(tester), isFalse);
      }
      expect(screen.asks.added, isEmpty);
    });
  });

  group('a rest on open canvas says a note (goal #9379)', () {
    /// A canvas near enough to hold but far enough that a said note is flown
    /// to, and a finger down on a bare spot of it.
    Future<(_Screen, _Voice, Offset, TestGesture)> resting(WidgetTester tester, {double scale = 0.75}) async {
      final voice = _Voice();
      final screen = await _pushed(tester, _state(_canvas(notes: _three)), voice: voice);
      tester.widget<CanvasSurface>(find.byType(CanvasSurface)).controller.jump(Camera(scale: scale));
      await tester.pumpAndSettle();
      final spot = _bareSpot(tester);
      return (screen, voice, spot, await tester.startGesture(spot));
    }

    double ring(WidgetTester tester) =>
        tester.widget<FadeTransition>(find.descendant(of: find.byType(HoldRing), matching: find.byType(FadeTransition))).opacity.value;

    /// The mic's wave never settles: time is let by instead.
    Future<void> later(WidgetTester tester, [int ms = 600]) async {
      await tester.pump(Duration(milliseconds: ms));
      await tester.pump(Duration(milliseconds: ms));
    }

    testWidgets('after a second it listens at the finger, and letting go opens the words there', (tester) async {
      final (screen, voice, spot, finger) = await resting(tester);
      final before = _camera(tester);
      final world = before.toWorld(spot - tester.getTopLeft(find.byType(CanvasSurface)));

      await tester.pump(const Duration(milliseconds: 300));
      expect(ring(tester), 0, reason: 'not before the hold');
      await tester.pump(const Duration(milliseconds: 170));
      await tester.pump(AtMotion.tFade);
      expect(ring(tester), 1);
      expect(tester.getCenter(find.descendant(of: find.byType(HoldRing), matching: find.byType(FadeTransition))), spot);
      expect(voice.started, 0);
      await expectLater(find.byType(MaterialApp), matchesGoldenFile('canvas-hold-ring.png'));

      await later(tester, 400);
      expect(voice.started, 1);
      expect(ring(tester), 0);
      expect(desk(tester).listening, world - const Offset(84, 0));
      expect(_tile(draftNote), findsOneWidget);
      expect(_camera(tester).scale, greaterThan(before.scale), reason: 'the camera comes in');
      expect(find.text('listening · let go to check the words'), findsOneWidget);
      await expectLater(find.byType(MaterialApp), matchesGoldenFile('canvas-listening.png'));

      // A finger that wanders now neither pans nor gathers.
      await later(tester, 1000);
      final stood = _camera(tester);
      await finger.moveBy(const Offset(-80, -120));
      await later(tester);
      expect(_camera(tester), stood);
      expect(desk(tester).listening, isNotNull);

      await finger.up();
      await later(tester);
      voice.words.complete('Ask about parking');
      await tester.pumpAndSettle();

      expect(voice.cancelled, 0);
      expect(desk(tester).text.text, 'Ask about parking');
      expect(desk(tester).typing?.at, world - const Offset(84, 0));
      expect(desk(tester).gathered, isEmpty);
      expect(screen.asks.added, isEmpty, reason: 'it opens to be checked first');
    });

    testWidgets('a rest that then moves gathers by rectangle and nothing is said', (tester) async {
      final (screen, voice, _, finger) = await resting(tester, scale: 1);
      await tester.pump(_held);
      await finger.moveTo(tester.getRect(find.byType(CanvasSurface)).topLeft + const Offset(2, 2));
      await tester.pump(AtMotion.tFade);
      expect(ring(tester), 0);
      await tester.pump(const Duration(seconds: 1));
      await finger.up();
      await tester.pumpAndSettle();

      expect(desk(tester).gathered, isNotEmpty);
      expect(voice.started, 0);
      expect(screen.asks.added, isEmpty);
      expect(tester.getRect(find.byType(CanvasFoot)).top, greaterThanOrEqualTo(tester.getRect(find.byType(CanvasSurface)).bottom));
    });

    testWidgets('a rest let go before the second does nothing', (tester) async {
      final (screen, voice, _, finger) = await resting(tester, scale: 1);
      await tester.pump(const Duration(milliseconds: 800));
      await finger.up();
      await tester.pumpAndSettle();

      expect(voice.started, 0);
      expect(ring(tester), 0);
      expect(desk(tester).typing, isNull);
      expect(desk(tester).gathered, isEmpty);
      expect(screen.asks.added, isEmpty);
    });

    for (final lost in ['a second finger', 'the system taking the touch']) {
      testWidgets('$lost drops what was being said', (tester) async {
        final (screen, voice, spot, finger) = await resting(tester, scale: 1);
        await later(tester);
        expect(desk(tester).listening, isNotNull);

        if (lost == 'a second finger') {
          final other = await tester.startGesture(spot - const Offset(100, 0));
          await later(tester);
          await other.up();
          await finger.up();
        } else {
          await finger.cancel();
        }
        await tester.pumpAndSettle();

        expect(voice.cancelled, 1);
        expect(desk(tester).listening, isNull);
        expect(desk(tester).typing, isNull);
        expect(_tile(draftNote), findsNothing);
        expect(screen.asks.added, isEmpty);
      });
    }

    testWidgets('from far, over the loose pile of a workspace, a rest still listens and comes in', (tester) async {
      final voice = _Voice();
      tester.view.physicalSize = const Size(412, 915);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final screen = _Screen()..voice = voice;
      final notes = [for (var i = 40; i < 55; i++) _note('$i', 'Idea number $i about the booking page')];
      await tester.pumpWidget(screen.app(_state(_canvas(notes: notes))));
      await tester.pumpAndSettle();
      final surface = tester.widget<CanvasSurface>(find.byType(CanvasSurface));
      expect(surface.controller.handover.value.isFar, isTrue);

      final finger = await tester.startGesture(_bareSpot(tester));
      await later(tester);
      await later(tester);

      expect(voice.started, 1);
      expect(_camera(tester).scale, 1);
      expect(_tile(draftNote), findsOneWidget);
      await finger.up();
      await later(tester);
      voice.words.complete('From far away');
      await tester.pumpAndSettle();
      expect(desk(tester).text.text, 'From far away');
    });

    testWidgets('with voice input off a rest only gathers, with no ring', (tester) async {
      await _pushed(tester, _state(_canvas(notes: _three)));
      final finger = await tester.startGesture(_bareSpot(tester));
      await tester.pump(_held);
      await tester.pump(AtMotion.tFade);
      expect(ring(tester), 0);
      await tester.pump(const Duration(seconds: 1));
      expect(desk(tester).listening, isNull);
      await finger.moveTo(tester.getRect(find.byType(CanvasSurface)).topLeft + const Offset(2, 2));
      await finger.up();
      await tester.pumpAndSettle();

      expect(desk(tester).gathered, isNotEmpty);
      expect(find.text('Say a note'), findsNothing);
    });

    testWidgets('a screen reader or a keyboard says one with a key that takes no touch', (tester) async {
      final semantics = tester.ensureSemantics();
      final voice = _Voice();
      await _pushed(tester, _state(_canvas(notes: _three)), voice: voice);
      double seen() => tester
          .widget<Opacity>(find.ancestor(of: find.text('Say a note'), matching: find.byType(Opacity)).first)
          .opacity;
      expect(seen(), 0);

      await tester.tapAt(tester.getCenter(find.text('Say a note')));
      await tester.pumpAndSettle();
      expect(voice.started, 0);

      void press(Pattern label) => tester.semantics.tap(find.semantics.byLabel(label));

      press('Say a note');
      await later(tester);
      expect(desk(tester).listening, isNotNull);
      expect(find.text('listening · press again to stop'), findsOneWidget);
      press(RegExp('^Say a note, listening'));
      await later(tester);
      voice.words.complete('Said by a key');
      await tester.pumpAndSettle();
      expect(desk(tester).text.text, 'Said by a key');

      Focus.of(tester.element(find.text('Say a note'))).requestFocus();
      await tester.pumpAndSettle();
      expect(seen(), 1);
      semantics.dispose();
    });
  });

  group('moving every canvas component (goal #11476)', () {
    const held = Duration(milliseconds: 550);

    Map<String, Object?> seatedThought() => {
          'id': '80',
          'at': 1795340200,
          'kind': 'think',
          'notes': ['61', '62'],
          'by': _hermes,
          'state': {'is': 'answered'},
          'said': [
            {'at': 1795340210, 'by': _hermes, 'kind': 'option', 'text': 'Group photos by stylist'},
            {'at': 1795340220, 'by': _hermes, 'kind': 'risk', 'text': 'Large files slow the page'},
          ],
        };

    testWidgets('holding a Think Through agent tile moves the entire stack together without gathering', (tester) async {
      await _mount(tester, _state(_canvas(notes: _three, thoughts: [seatedThought()])), size: const Size(1000, 1200));
      final surface = tester.widget<CanvasSurface>(find.byType(CanvasSurface));
      final camera = _camera(tester);
      final tileBefore = surface.controller.layout.thoughts['80']!.topLeft;
      final card0Before = surface.controller.layout.notes['t80.0']!.topLeft;
      final card1Before = surface.controller.layout.notes['t80.1']!.topLeft;

      final tileFinder = find.byKey(const ValueKey('thought 80'));
      final from = tester.getCenter(tileFinder);
      const delta = Offset(180, 120);

      final finger = await tester.startGesture(from);
      await tester.pump(held);
      await finger.moveBy(delta);
      await tester.pump();
      expect(tester.getCenter(tileFinder), offsetMoreOrLessEquals(from + delta, epsilon: 2));
      await finger.up();
      await tester.pumpAndSettle();

      final worldDelta = delta / camera.scale;
      expect(surface.controller.layout.thoughts['80']!.topLeft, offsetMoreOrLessEquals(tileBefore + worldDelta, epsilon: 2));
      expect(surface.controller.layout.notes['t80.0']!.topLeft, offsetMoreOrLessEquals(card0Before + worldDelta, epsilon: 2));
      expect(surface.controller.layout.notes['t80.1']!.topLeft, offsetMoreOrLessEquals(card1Before + worldDelta, epsilon: 2));
      expect(desk(tester).gathered, isEmpty);

      // Holding the agent tile without moving puts it back without toggling selection.
      final holdOnly = await tester.startGesture(tester.getCenter(tileFinder));
      await tester.pump(held);
      await holdOnly.up();
      await tester.pumpAndSettle();
      expect(desk(tester).gathered, isEmpty);
    });

    testWidgets('dragging one Think Through card moves only that card, then holding the agent tile moves the whole cluster', (tester) async {
      await _mount(tester, _state(_canvas(notes: _three, thoughts: [seatedThought()])), size: const Size(1000, 1200));
      final surface = tester.widget<CanvasSurface>(find.byType(CanvasSurface));
      final camera = _camera(tester);
      final tileBefore = surface.controller.layout.thoughts['80']!.topLeft;
      final card0Before = surface.controller.layout.notes['t80.0']!.topLeft;

      // Move card 0 individually.
      final card0Finder = _tile('t80.0');
      const cardDelta = Offset(220, 40);
      final finger1 = await tester.startGesture(tester.getCenter(card0Finder));
      await tester.pump(held);
      await finger1.moveBy(cardDelta);
      await tester.pump();
      await finger1.up();
      await tester.pumpAndSettle();

      final card0After = surface.controller.layout.notes['t80.0']!.topLeft;
      expect(card0After, offsetMoreOrLessEquals(card0Before + cardDelta / camera.scale, epsilon: 2));
      expect(surface.controller.layout.thoughts['80']!.topLeft, tileBefore);

      // Now hold the agent tile and move the whole cluster: both the tile and the individually moved card shift together.
      final tileFinder = find.byKey(const ValueKey('thought 80'));
      final card1BeforeStack = surface.controller.layout.notes['t80.1']!.topLeft;
      const stackDelta = Offset(0, 140);
      final finger2 = await tester.startGesture(tester.getCenter(tileFinder));
      await tester.pump(held);
      await finger2.moveBy(stackDelta);
      await tester.pump();
      await finger2.up();
      await tester.pumpAndSettle();

      final worldStackDelta = stackDelta / camera.scale;
      expect(surface.controller.layout.thoughts['80']!.topLeft, offsetMoreOrLessEquals(tileBefore + worldStackDelta, epsilon: 2));
      expect(surface.controller.layout.notes['t80.0']!.topLeft, offsetMoreOrLessEquals(card0After + worldStackDelta, epsilon: 2));
      expect(surface.controller.layout.notes['t80.1']!.topLeft, offsetMoreOrLessEquals(card1BeforeStack + worldStackDelta, epsilon: 2));
    });

    testWidgets('holding and dragging a goal region moves it with its handed notes; dragging a handed note off unfiles it', (tester) async {
      final handedNote = _note('70', 'Handed detail', goal: '23');
      final screen = await _mount(
        tester,
        _state(_canvas(notes: [handedNote, ..._three])),
        size: const Size(1200, 1200),
      );
      final surface = tester.widget<CanvasSurface>(find.byType(CanvasSurface));
      final camera = _camera(tester);
      final g23Before = surface.controller.layout.regions['23']!.topLeft;
      final g24Before = surface.controller.layout.regions['24']!.topLeft;
      final noteBefore = surface.controller.layout.notes['70']!.topLeft;

      // Hold the head of goal 23 and drag it down into clear space.
      final goal23Finder = find.byKey(const ValueKey('goal 23'));
      final start = tester.getTopLeft(goal23Finder) + const Offset(40, 24);
      const goalDelta = Offset(0, 260);
      final finger = await tester.startGesture(start);
      await tester.pump(held);
      await finger.moveBy(goalDelta);
      await tester.pump();
      await finger.up();
      await tester.pumpAndSettle();

      final worldGoalDelta = goalDelta / camera.scale;
      expect(surface.controller.layout.regions['23']!.topLeft, offsetMoreOrLessEquals(g23Before + worldGoalDelta, epsilon: 2));
      expect(surface.controller.layout.notes['70']!.topLeft, offsetMoreOrLessEquals(noteBefore + worldGoalDelta, epsilon: 2));
      expect(surface.controller.layout.regions['24']!.topLeft, g24Before);

      // Now hold the handed note itself and drag it off the goal to unfile it.
      final handedFinder = _tile('70');
      final finger2 = await tester.startGesture(tester.getCenter(handedFinder));
      await tester.pump(held);
      await finger2.moveBy(const Offset(420, 0));
      await tester.pump();
      await finger2.up();
      await tester.pumpAndSettle();

      expect(screen.asks.acted.any((a) => a.notes.contains('70') && a.act is UnfileNotes), isTrue);
    });

    testWidgets('holding and dragging a loose agent tile moves it', (tester) async {
      const fleetWithLoose = '{"type":"fleet","revision":3,"workspaces":[{"id":"w17","label":"nails","repo":"nails",'
          '"linked_worktree":false,"path":"/home/aguxez/workspace/nails","panes":['
          '{"id":"w17:p1","tab":1,"kind":{"kind":"agent","harness":{"name":"hermes"},"status":"working","completion_seq":1,"state_change_seq":1},"title":"Lead","size":{"cols":120,"rows":40},"seen":false,"member":{"lead":true}},'
          '{"id":"w17:p2","tab":2,"kind":{"kind":"agent","harness":{"name":"codex"},"status":"idle","completion_seq":1,"state_change_seq":1},"title":"Helper","size":{"cols":120,"rows":40},"seen":false}'
          '],"channel":{"id":"nails","on_hold":0,"in_play":2,"goals":[]}}]}';
      await _mount(tester, _state(_canvas(notes: _three), fleet: fleetWithLoose), size: const Size(1000, 1000));
      final surface = tester.widget<CanvasSurface>(find.byType(CanvasSurface));
      final camera = _camera(tester);
      final agentBefore = surface.controller.layout.agents['w17:p2']!.topLeft;

      final agentFinder = find.byKey(const ValueKey('agent w17:p2'));
      expect(agentFinder, findsOneWidget);
      const delta = Offset(240, 120);
      final finger = await tester.startGesture(tester.getCenter(agentFinder));
      await tester.pump(held);
      await finger.moveBy(delta);
      await tester.pump();
      await finger.up();
      await tester.pumpAndSettle();

      expect(
        surface.controller.layout.agents['w17:p2']!.topLeft,
        offsetMoreOrLessEquals(agentBefore + delta / camera.scale, epsilon: 2),
      );
    });

    testWidgets('from far zoom, holding and dragging a goal or the loose pile moves it', (tester) async {
      tester.view.physicalSize = const Size(412, 915);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final screen = _Screen();
      final notes = [for (var i = 40; i < 55; i++) _note('$i', 'Idea number $i about the booking page')];
      await tester.pumpWidget(screen.app(_state(_canvas(notes: notes))));
      await tester.pumpAndSettle();
      final surface = tester.widget<CanvasSurface>(find.byType(CanvasSurface));
      expect(surface.controller.handover.value.isFar, isTrue);

      final camera = _camera(tester);
      final pileBefore = surface.controller.layout.pile!;
      final pileFinder = find.byKey(const ValueKey('pile'));
      const pileDelta = Offset(90, 60);
      final finger = await tester.startGesture(tester.getCenter(pileFinder));
      await tester.pump(held);
      await finger.moveBy(pileDelta);
      await tester.pump();
      await finger.up();
      await tester.pumpAndSettle();

      expect(
        surface.controller.layout.pile!,
        offsetMoreOrLessEquals(pileBefore + pileDelta / camera.scale, epsilon: 4),
      );

      final goalBefore = surface.controller.layout.regions['23']!.topLeft;
      final goalFinder = find.byKey(const ValueKey('goal 23'));
      const goalDelta = Offset(0, 120);
      final finger2 = await tester.startGesture(tester.getCenter(goalFinder));
      await tester.pump(held);
      await finger2.moveBy(goalDelta);
      await tester.pump();
      await finger2.up();
      await tester.pumpAndSettle();

      expect(
        surface.controller.layout.regions['23']!.topLeft,
        offsetMoreOrLessEquals(goalBefore + goalDelta / camera.scale, epsilon: 4),
      );
    });
  });
}
