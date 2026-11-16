import 'package:agent_terminal/design/style.dart';
import 'package:agent_terminal/design/tokens.dart';
import 'package:agent_terminal/proto/json.dart';
import 'package:agent_terminal/proto/messages.dart';
import 'package:agent_terminal/screens/home.dart';
import 'package:agent_terminal/screens/voice_glyph.dart';
import 'package:agent_terminal/state/app_state.dart';
import 'package:agent_terminal/state/settings.dart';
import 'package:agent_terminal/voice/voice_session.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/rendering.dart' show RenderRepaintBoundary;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

const _welcome =
    r'{"type":"welcome","proto":1,"host":"devbox","session":"pi","mirror_argv":["agent-terminal-host","mirror","{pane}"]}';

/// nails: codex waiting on a question, claude finished and unopened; screens:
/// a second codex waiting, older than nails'. The foot shows, so the glyph has
/// something to sit 16px above.
const _fleet = r'''{"type":"fleet","revision":3,"workspaces":[
 {"id":"w1","label":"nails","repo":"nails","linked_worktree":false,"path":"/home/aguxez/workspace/nails","panes":[
   {"id":"w1:p1","tab":1,"kind":{"kind":"agent","harness":{"name":"codex"},"status":"blocked","completion_seq":2,"state_change_seq":30},"title":"Fix the build","size":null,"seen":true},
   {"id":"w1:p2","tab":2,"kind":{"kind":"agent","harness":{"name":"claude"},"status":"done","completion_seq":3,"state_change_seq":12},"title":"Devices","size":null,"seen":false},
   {"id":"w1:p3","tab":3,"kind":{"kind":"agent","harness":{"name":"hermes"},"status":"working","completion_seq":1,"state_change_seq":4},"title":"Store screenshots","size":null,"seen":true}]},
 {"id":"w2","label":"screens","repo":"nails","linked_worktree":true,"panes":[
   {"id":"w2:p1","tab":1,"kind":{"kind":"agent","harness":{"name":"codex"},"status":"blocked","completion_seq":0,"state_change_seq":9},"title":"Booking copy","size":null,"seen":true}]}]}''';

/// Only hermes works, so Home has no foot at all.
const _quiet = r'''{"type":"fleet","revision":3,"workspaces":[
 {"id":"w1","label":"nails","repo":"nails","linked_worktree":false,"path":"/home/aguxez/workspace/nails","panes":[
   {"id":"w1:p1","tab":1,"kind":{"kind":"agent","harness":{"name":"hermes"},"status":"working","completion_seq":1,"state_change_seq":4},"title":"Fix the build","size":null,"seen":true}]}]}''';

AppState _state({List<String> extra = const [], String? fleet = _fleet, Connection connection = Connection.live}) {
  var state = reduce(const AppState(), ServerEvent(ServerMsg.fromJson(jsonObject(_welcome))));
  if (fleet != null) {
    state = reduce(state, ServerEvent(ServerMsg.fromJson(jsonObject(fleet))));
  }
  for (final line in extra) {
    state = reduce(state, ServerEvent(ServerMsg.fromJson(jsonObject(line))));
  }
  return reduce(state, ConnectionEvent(connection));
}

/// The app's own session, with the phase driven by the test instead of a host.
class _Voice extends ChangeNotifier implements VoiceSession {
  _Voice({this.phase = VoicePhase.off});

  @override
  VoicePhase phase;

  @override
  String? about;

  @override
  VoiceStop? stopped;

  final _level = ValueNotifier<double>(0);
  int ons = 0;
  int offs = 0;

  /// How the real session answers a tap: the service comes up, then it is on.
  bool comesUp = true;

  @override
  ValueListenable<double> get level => _level;

  void hear(double value) => _level.value = value;

  void speak(VoicePhase to, {String? of}) {
    phase = to;
    about = of;
    notifyListeners();
  }

  void end(VoiceStop why) {
    phase = VoicePhase.off;
    about = null;
    stopped = why;
    notifyListeners();
  }

  @override
  Future<void> turnOn() async {
    ons++;
    if (!comesUp) return;
    phase = VoicePhase.starting;
    notifyListeners();
  }

  @override
  Future<void> turnOff() async {
    offs++;
    phase = VoicePhase.off;
    about = null;
    notifyListeners();
  }
}

Widget _frame(Widget child) => MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: ThemeData(fontFamily: AtFonts.sans, useMaterial3: false),
      home: Material(color: AtColors.bg, child: child),
    );

Widget _home(
  AppState state, {
  VoiceSession? voice,
  ValueChanged<Pane>? onNext,
}) =>
    HomeScreen(
      state: state,
      settings: const Settings(),
      onOpenAgent: (_) {},
      onOpenWorkspace: (_) {},
      onAgentMenu: (_) {},
      onHomeMenu: () {},
      onSettings: () {},
      onRetry: () {},
      onPairAgain: () {},
      onNext: onNext,
      voice: voice,
    );

void _phone(WidgetTester tester) {
  tester.view.physicalSize = const Size(412, 915);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
}

Future<void> _shot(WidgetTester tester, Widget child, String path) async {
  _phone(tester);
  await tester.pumpWidget(_frame(child));
  await tester.pumpAndSettle();
  await expectLater(find.byType(MaterialApp), matchesGoldenFile(path));
}

/// A state that is gone by the time everything settles (the row light), caught
/// at the moment it holds.
Color? _fill(WidgetTester tester) {
  final box = tester.widget<Container>(
    find.descendant(of: find.byType(VoiceGlyph), matching: find.byType(Container)).first,
  );
  return (box.decoration as BoxDecoration?)?.color;
}

double _reveal(WidgetTester tester) => tester
    .renderObject<RenderBandReveal>(
      find.byType(BandRevealClip),
    )
    .part;

void main() {
  setUp(() => TestWidgetsFlutterBinding.ensureInitialized());

  testWidgets('the glyph sits 16px above the foot and never moves', (tester) async {
    _phone(tester);
    await tester.pumpWidget(_frame(_home(_state(), voice: _Voice(), onNext: (_) {})));
    await tester.pumpAndSettle();

    final glyph = tester.getRect(find.byType(VoiceGlyph));
    final next = tester.getRect(find.widgetWithText(AtButton, 'Next'));
    // the foot: a hairline, then 14 of padding above its content
    final footTop = next.top - 15;
    expect(glyph.size, const Size(48, 48));
    expect(glyph.right, 412 - AtSpace.edgeHome);
    expect(glyph.bottom, footTop - 16);
    expect(tester.getRect(find.byType(VoiceBand)).bottom, footTop);

    // with nothing ready Home has no foot: the glyph keeps its place at the bottom
    await tester.pumpWidget(_frame(_home(_state(fleet: _quiet), voice: _Voice(), onNext: (_) {})));
    await tester.pumpAndSettle();
    expect(find.widgetWithText(AtButton, 'Next'), findsNothing);
    expect(tester.getRect(find.byType(VoiceGlyph)).bottom, 915 - 16);
  });

  testWidgets('a tap turns voice on and again off', (tester) async {
    _phone(tester);
    final semantics = tester.ensureSemantics();
    final voice = _Voice();
    await tester.pumpWidget(_frame(_home(_state(), voice: voice)));
    await tester.pumpAndSettle();

    expect(find.bySemanticsLabel('Voice off'), findsOneWidget);
    expect(_fill(tester), AtColors.bg);

    await tester.tap(find.byType(VoiceGlyph));
    await tester.pump();
    expect(voice.ons, 1);
    expect(voice.offs, 0);
    // starting already reads as yours: the tap was taken
    await tester.pump(AtMotion.tFade);
    expect(_fill(tester), AtColors.ink);
    expect(find.bySemanticsLabel('Voice on. Tap to turn it off'), findsOneWidget);

    voice.speak(VoicePhase.on);
    await tester.pumpAndSettle();
    expect(_fill(tester), AtColors.ink);

    await tester.tap(find.byType(VoiceGlyph));
    await tester.pumpAndSettle();
    expect(voice.offs, 1);
    expect(_fill(tester), AtColors.bg);
    expect(find.bySemanticsLabel('Voice off'), findsOneWidget);
    semantics.dispose();
  });

  testWidgets('the band grows out of the glyph once voice is on, and listens until the conductor speaks',
      (tester) async {
    _phone(tester);
    final voice = _Voice(phase: VoicePhase.starting);
    await tester.pumpWidget(_frame(_home(_state(), voice: voice)));
    await tester.pumpAndSettle();
    expect(_reveal(tester), 0, reason: 'nothing hears you before the host is ready');

    voice.speak(VoicePhase.on);
    await tester.pump();
    expect(find.text('listening…'), findsOneWidget);
    await tester.pump(AtMotion.tEnter);
    expect(_reveal(tester), 1);

    for (final (phase, word) in [
      (VoicePhase.listening, 'listening…'),
      (VoicePhase.speaking, 'speaking…'),
      (VoicePhase.on, 'listening…'),
    ]) {
      voice.speak(phase);
      await tester.pump();
      expect(find.text(word), findsOneWidget, reason: '$phase');
      expect(_reveal(tester), 1, reason: 'who speaks says nothing about the band');
    }

    voice.speak(VoicePhase.off);
    await tester.pump();
    expect(find.text('listening…'), findsOneWidget, reason: 'the word stays while it draws back');
    await tester.pump(AtMotion.tExit);
    expect(_reveal(tester), 0);
  });

  testWidgets('voice going off mid-growth reverses the band from where it is', (tester) async {
    _phone(tester);
    final voice = _Voice(phase: VoicePhase.starting);
    await tester.pumpWidget(_frame(_home(_state(), voice: voice)));
    await tester.pumpAndSettle();

    voice.speak(VoicePhase.on);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    final caught = _reveal(tester);
    expect(caught, greaterThan(0.2));
    expect(caught, lessThan(1));

    voice.speak(VoicePhase.off);
    await tester.pump();
    expect(_reveal(tester), closeTo(caught, 0.01), reason: 'it picks the band up where the eyes left it');
    await tester.pump(const Duration(milliseconds: 60));
    final going = _reveal(tester);
    expect(going, lessThan(caught));
    await tester.pump(const Duration(milliseconds: 60));
    expect(_reveal(tester), lessThan(going));
    await tester.pump(AtMotion.tExit);
    expect(_reveal(tester), 0);
  });

  testWidgets('a tap mid-band leaves it growing until voice is off', (tester) async {
    _phone(tester);
    final voice = _Voice(phase: VoicePhase.starting);
    await tester.pumpWidget(_frame(_home(_state(), voice: voice)));
    await tester.pumpAndSettle();

    voice.speak(VoicePhase.on);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 120));
    final caught = _reveal(tester);
    expect(caught, greaterThan(0));
    expect(caught, lessThan(1));

    await tester.tap(find.byType(VoiceGlyph));
    await tester.pump(const Duration(milliseconds: 30));
    expect(voice.offs, 1);
    expect(_reveal(tester), greaterThan(caught), reason: 'the band leaves with voice, not on the tap');
    voice.speak(VoicePhase.off);
    await tester.pumpAndSettle();
    expect(_reveal(tester), 0);
  });

  testWidgets('the level moves the meter, 28 bars of 2px', (tester) async {
    expect(VoiceMeter.heights(0).every((h) => h == 0.1), isTrue);
    final quiet = VoiceMeter.heights(0.2);
    final loud = VoiceMeter.heights(0.9);
    expect(quiet.length, 28);
    for (var i = 0; i < quiet.length; i++) {
      expect(loud[i], greaterThan(quiet[i]));
      expect(loud[i], lessThanOrEqualTo(1));
    }

    _phone(tester);
    final voice = _Voice(phase: VoicePhase.on);
    await tester.pumpWidget(_frame(_home(_state(), voice: voice)));
    await tester.pumpAndSettle();
    voice.speak(VoicePhase.listening);
    await tester.pump();
    await tester.pump(AtMotion.tEnter);

    final boundary = tester.renderObject<RenderRepaintBoundary>(
      find.descendant(of: find.byType(VoiceMeter), matching: find.byType(RepaintBoundary)),
    );
    voice.hear(0.15);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    late List<int> quietBars;
    await tester.runAsync(() async {
      final image = await boundary.toImage();
      quietBars = (await image.toByteData())!.buffer.asUint8List();
      image.dispose();
    });
    voice.hear(0.95);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    late List<int> loudBars;
    await tester.runAsync(() async {
      final image = await boundary.toImage();
      loudBars = (await image.toByteData())!.buffer.asUint8List();
      image.dispose();
    });
    expect(loudBars, isNot(quietBars));
  });

  testWidgets('the row the conductor names takes the light, and keeps it', (tester) async {
    _phone(tester);
    final voice = _Voice(phase: VoicePhase.on);
    await tester.pumpWidget(_frame(_home(_state(), voice: voice)));
    await tester.pumpAndSettle();
    expect(find.byType(RowLight), findsNothing);

    voice.speak(VoicePhase.speaking, of: 'w1:p2');
    await tester.pump();
    expect(_lit(tester, 'w1'), isTrue);
    expect(_lit(tester, 'w2'), isFalse);

    // the light is 1960ms of colour; the band closing before it settles does not cut it
    voice.speak(VoicePhase.on);
    await tester.pump(const Duration(milliseconds: 400));
    expect(_lit(tester, 'w1'), isTrue);

    voice.speak(VoicePhase.speaking, of: 'w2:p1');
    await tester.pump();
    expect(_lit(tester, 'w2'), isTrue);
    expect(_lit(tester, 'w1'), isFalse);

    // a pane nobody has lights nothing
    voice.speak(VoicePhase.speaking, of: 'w9:p9');
    await tester.pump();
    expect(_lit(tester, 'w2'), isTrue, reason: 'a stale pane keeps the last light where it was');
  });

  testWidgets('offline, reconnecting or no herdr session disables the glyph and ends voice',
      (tester) async {
    _phone(tester);
    final semantics = tester.ensureSemantics();
    final voice = _Voice(phase: VoicePhase.on);
    await tester.pumpWidget(_frame(_home(_state(), voice: voice)));
    await tester.pumpAndSettle();

    for (final down in [
      _state(connection: Connection.offline),
      _state(connection: Connection.reconnecting),
      // the host answers but never named a herdr session
      _state(fleet: null, connection: Connection.live),
    ]) {
      final before = voice.offs;
      voice.speak(VoicePhase.on);
      await tester.pumpWidget(_frame(_home(down, voice: voice)));
      await tester.pumpAndSettle();
      expect(voice.offs, before + 1, reason: 'voice goes off with the link');
      expect(voice.phase, VoicePhase.off);
      expect(find.bySemanticsLabel('Voice off'), findsOneWidget);
      await tester.tap(find.byType(VoiceGlyph));
      await tester.pumpAndSettle();
      expect(voice.ons, 0, reason: 'a disabled glyph takes no tap');
      expect(voice.offs, before + 1, reason: 'and asks nothing twice');
    }
    semantics.dispose();
  });

  testWidgets('a session that ends on its own draws nothing', (tester) async {
    _phone(tester);
    final voice = _Voice(phase: VoicePhase.listening);
    await tester.pumpWidget(_frame(_home(_state(), voice: voice)));
    await tester.pumpAndSettle();
    expect(find.text('listening…'), findsOneWidget);

    voice.end(VoiceStop.refused);
    await tester.pumpAndSettle();
    expect(find.text('listening…'), findsNothing);
    expect(find.text('speaking…'), findsNothing);
    expect(_fill(tester), AtColors.bg, reason: 'the design says nothing about why voice stopped');
  });

  testWidgets('voice screens', (tester) async {
    _phone(tester);
    final lit = _Voice(phase: VoicePhase.speaking)
      ..about = 'w1:p2'
      ..hear(0.75);

    await _shot(tester, _home(_state(), voice: _Voice(), onNext: (_) {}), '../docs/screens/home-voice-off.png');
    await _shot(
      tester,
      _home(_state(), voice: _Voice(phase: VoicePhase.on), onNext: (_) {}),
      '../docs/screens/home-voice-on.png',
    );

    final listening = _Voice(phase: VoicePhase.listening)..hear(0.85);
    await _shot(
      tester,
      _home(_state(), voice: listening, onNext: (_) {}),
      '../docs/screens/home-voice-listening.png',
    );

    final speaking = _Voice(phase: VoicePhase.speaking)..hear(0.6);
    await _shot(
      tester,
      _home(_state(), voice: speaking, onNext: (_) {}),
      '../docs/screens/home-voice-speaking.png',
    );
    // The light starts when `about` names a row, so it is named after Home is up.
    lit.about = null;
    _phone(tester);
    await tester.pumpWidget(_frame(_home(_state(), voice: lit, onNext: (_) {})));
    lit.speak(VoicePhase.speaking, of: 'w1:p2');
    // the light's clock starts on the first frame after it mounts
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 600));
    await expectLater(find.byType(MaterialApp), matchesGoldenFile('../docs/screens/home-voice-lit.png'));
    await _shot(
      tester,
      _home(_state(connection: Connection.offline), voice: _Voice()),
      '../docs/screens/home-voice-offline.png',
    );
  });
}

/// The row for [workspace] is wrapped in the light (its key names the mention).
bool _lit(WidgetTester tester, String workspace) => find
    .byWidgetPredicate((w) => w is RowLight && '${w.key}'.contains('voice-') && '${w.key}'.contains(workspace))
    .evaluate()
    .isNotEmpty;
