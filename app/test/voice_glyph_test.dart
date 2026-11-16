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
 {"id":"w2","label":"screens","repo":"nails","linked_worktree":true,"path":"/home/aguxez/workspace/nails","panes":[
   {"id":"w2:p1","tab":1,"kind":{"kind":"agent","harness":{"name":"codex"},"status":"blocked","completion_seq":0,"state_change_seq":9},"title":"Booking copy","size":null,"seen":true}]}]}''';

/// Only hermes works, so Home has no foot at all.
const _quiet = r'''{"type":"fleet","revision":3,"workspaces":[
 {"id":"w1","label":"nails","repo":"nails","linked_worktree":false,"path":"/home/aguxez/workspace/nails","panes":[
   {"id":"w1:p1","tab":1,"kind":{"kind":"agent","harness":{"name":"hermes"},"status":"working","completion_seq":1,"state_change_seq":4},"title":"Fix the build","size":null,"seen":true}]}]}''';

/// The phone the tests draw on, and voice's geometry on it: the edge runs in
/// Home's width, the glyph sits 48 wide at `AtSpace.edgeHome` from the right.
const _phoneWidth = 412.0;
const _glyphRight = _phoneWidth - AtSpace.edgeHome;
const _glyphLeft = _glyphRight - VoiceGlyph.size;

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

/// How much of the band voice's edge has left showing, from its left (1 = all).
double _band(WidgetTester tester) => tester
    .renderObject<RenderEdgeReveal>(find.descendant(of: find.byType(VoiceBand), matching: find.byType(EdgeRevealClip)))
    .part;

/// The same for the glyph's ink square.
double _ink(WidgetTester tester) => tester
    .renderObject<RenderEdgeReveal>(find.descendant(of: find.byType(VoiceGlyph), matching: find.byType(EdgeRevealClip)))
    .part;

/// Where voice's edge stands, in Home's pixels (0 is fully on).
double _edge(WidgetTester tester) => (1 - _band(tester)) * _phoneWidth;

/// What the band was told to say.
VoiceBandState _says(WidgetTester tester) => tester.widget<VoiceBandContent>(find.byType(VoiceBandContent)).state;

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
    expect(tester.getRect(find.byType(VoiceBand)).width, 412);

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
    expect(_band(tester), 0);
    expect(_ink(tester), 0);

    await tester.tap(find.byType(VoiceGlyph));
    await tester.pump();
    expect(voice.ons, 1);
    expect(voice.offs, 0);
    // starting already reads as yours: the tap was taken, the edge set off
    expect(find.bySemanticsLabel('Voice on. Tap to turn it off'), findsOneWidget);
    expect(_band(tester), 0, reason: 'the edge starts at the right edge');

    await tester.pump(AtMotion.tVoiceOn ~/ 2);
    expect(_band(tester), closeTo(AtMotion.easeInOut.transform(0.5), 0.01));
    expect(_band(tester), inInclusiveRange(0.45, 0.7), reason: 'at half the time the edge is about half way');

    // fully on once the edge has finished its one leg
    await tester.pump(AtMotion.tVoiceOn);
    expect(_band(tester), 1);
    expect(_ink(tester), 1);
    expect(voice.phase, VoicePhase.starting);

    await tester.tap(find.byType(VoiceGlyph));
    await tester.pump();
    await tester.pump(AtMotion.tVoiceOn ~/ 3);
    expect(voice.offs, 1);
    expect(_band(tester), greaterThan(0), reason: 'the edge is still on its way out');
    await tester.pump(AtMotion.tPress + AtMotion.tEnter + AtMotion.tExit);
    expect(_band(tester), 0);
    expect(_ink(tester), 0);
    expect(find.bySemanticsLabel('Voice off'), findsOneWidget);
    semantics.dispose();
  });

  testWidgets('one edge fills the glyph and leaves the band behind it', (tester) async {
    _phone(tester);
    final voice = _Voice();
    await tester.pumpWidget(_frame(_home(_state(), voice: voice)));
    await tester.pumpAndSettle();

    await tester.tap(find.byType(VoiceGlyph));
    await tester.pump();

    // a quarter in, the edge has just crossed into the glyph
    await tester.pump(AtMotion.tVoiceOn ~/ 4);
    expect(_band(tester), closeTo(AtMotion.easeInOut.transform(0.25), 0.01));
    expect(_ink(tester), greaterThan(0));
    expect(_ink(tester), lessThan(1), reason: 'the ink arrives with the edge, never before it');

    // the band and the ink read the same edge, frame after frame
    for (var i = 0; i < 6; i++) {
      await tester.pump(const Duration(milliseconds: 40));
      final ink = _ink(tester);
      expect(ink, closeTo(((_glyphRight - _edge(tester)) / VoiceGlyph.size).clamp(0.0, 1.0), 0.001));
    }

    await tester.pump(AtMotion.tVoiceOn);
    expect(_band(tester), 1);
    expect(_ink(tester), 1, reason: 'the whole glyph is ink once the edge has passed it');
  });

  testWidgets('the band is up in every phase voice is on, and says what the phase is', (tester) async {
    _phone(tester);
    final voice = _Voice();
    await tester.pumpWidget(_frame(_home(_state(), voice: voice)));
    await tester.pumpAndSettle();

    await tester.tap(find.byType(VoiceGlyph));
    await tester.pump();
    await tester.pump(AtMotion.tVoiceOn);
    expect(_band(tester), 1);
    expect(_says(tester), VoiceBandState.listening, reason: 'starting already reads as listening');

    for (final (phase, state) in [
      (VoicePhase.on, VoiceBandState.listening),
      (VoicePhase.listening, VoiceBandState.listening),
      (VoicePhase.working, VoiceBandState.working),
      (VoicePhase.speaking, VoiceBandState.speaking),
      (VoicePhase.on, VoiceBandState.listening),
    ]) {
      voice.speak(phase);
      await tester.pump();
      expect(_says(tester), state, reason: '$phase');
      expect(_band(tester), 1, reason: 'who speaks says nothing about the edge');
      expect(_ink(tester), 1);
    }
  });

  testWidgets('off waits for the word, draws the line into the glyph, then takes the ink', (tester) async {
    _phone(tester);
    final voice = _Voice(phase: VoicePhase.on);
    await tester.pumpWidget(_frame(_home(_state(), voice: voice)));
    await tester.pumpAndSettle();
    expect(_band(tester), 1);

    await tester.tap(find.byType(VoiceGlyph));
    await tester.pump();
    expect(voice.offs, 1);
    expect(_says(tester), VoiceBandState.off);
    expect(_band(tester), 1, reason: 'the band says off, then the edge takes it');

    // leg one: the word leaves and the bars lie down; the edge has not moved
    await tester.pump(AtMotion.tPress - const Duration(milliseconds: 1));
    expect(_band(tester), 1, reason: 'the edge waits while the band says off');
    expect(_ink(tester), 1);

    // leg two: from the left edge to the glyph's left side, easeInOut
    await tester.pump(const Duration(milliseconds: 1) + AtMotion.tEnter ~/ 2);
    expect(
      _edge(tester),
      closeTo(_glyphLeft * AtMotion.easeInOut.transform(0.5), 1),
      reason: 'the line is drawn into the glyph from the left edge',
    );
    expect(_ink(tester), 1, reason: 'it has not reached the ink yet');

    await tester.pump(AtMotion.tEnter ~/ 2 + const Duration(milliseconds: 1));
    expect(_edge(tester), closeTo(_glyphLeft, 1), reason: "the edge has come to the glyph's left side");
    expect(_band(tester), closeTo(1 - _glyphLeft / _phoneWidth, 0.01));

    // leg three: on to the screen's edge, easeIn, taking the ink
    await tester.pump(const Duration(milliseconds: 90));
    expect(
      _ink(tester),
      closeTo(1 - (66 * AtMotion.easeIn.transform(91 / 180)) / VoiceGlyph.size, 0.01),
      reason: 'the ink goes with the edge',
    );
    await tester.pump(const Duration(milliseconds: 60));
    expect(_ink(tester), lessThan(1));
    expect(_band(tester), greaterThan(0), reason: 'not gone before its time');

    await tester.pump(AtMotion.tExit);
    expect(_band(tester), 0);
    expect(_ink(tester), 0);
    expect(voice.phase, VoicePhase.off);
  });

  testWidgets('off from fully on is over in about 560ms', (tester) async {
    _phone(tester);
    final voice = _Voice(phase: VoicePhase.on);
    await tester.pumpWidget(_frame(_home(_state(), voice: voice)));
    await tester.pumpAndSettle();

    await tester.tap(find.byType(VoiceGlyph));
    await tester.pump();
    var spent = Duration.zero;
    while (spent < const Duration(milliseconds: 540)) {
      await tester.pump(const Duration(milliseconds: 30));
      spent += const Duration(milliseconds: 30);
      expect(_band(tester), greaterThan(0), reason: 'gone early at $spent');
    }
    await tester.pump(const Duration(milliseconds: 20));
    expect(_band(tester), 0);
    expect(_ink(tester), 0);
  });

  testWidgets('a tap mid-way turns the edge round from where it stands', (tester) async {
    _phone(tester);
    final voice = _Voice();
    await tester.pumpWidget(_frame(_home(_state(), voice: voice)));
    await tester.pumpAndSettle();

    await tester.tap(find.byType(VoiceGlyph));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 160));
    final on = _band(tester);
    expect(on, greaterThan(0.05));
    expect(on, lessThan(1));

    // off, caught mid-sweep: it leaves from where the eyes left it
    await tester.tap(find.byType(VoiceGlyph));
    await tester.pump();
    expect(voice.offs, 1, reason: 'the glyph takes the tap mid-motion');
    expect(_band(tester), closeTo(on, 0.0001), reason: 'no jump between frames');
    await tester.pump(const Duration(milliseconds: 60));
    final going = _band(tester);
    expect(going, lessThan(on));

    // on again, caught mid-leave
    await tester.tap(find.byType(VoiceGlyph));
    await tester.pump();
    expect(voice.ons, 2);
    expect(_band(tester), closeTo(going, 0.0001), reason: 'no jump between frames');
    await tester.pump(const Duration(milliseconds: 60));
    expect(_band(tester), greaterThan(going));

    await tester.pump(AtMotion.tVoiceOn);
    expect(_band(tester), 1);
    expect(_ink(tester), 1);
  });

  testWidgets('reduced motion turns voice on and off at once', (tester) async {
    _phone(tester);
    tester.platformDispatcher.accessibilityFeaturesTestValue =
        const FakeAccessibilityFeatures(disableAnimations: true);
    addTearDown(tester.platformDispatcher.clearAccessibilityFeaturesTestValue);
    final voice = _Voice();
    await tester.pumpWidget(_frame(_home(_state(), voice: voice)));
    await tester.pumpAndSettle();
    expect(_band(tester), 0);

    await tester.tap(find.byType(VoiceGlyph));
    await tester.pump();
    expect(_band(tester), 1);
    expect(_ink(tester), 1);

    await tester.tap(find.byType(VoiceGlyph));
    await tester.pump();
    expect(_band(tester), 0);
    expect(_ink(tester), 0);
    await tester.pump(const Duration(milliseconds: 600));
    expect(_band(tester), 0, reason: 'there was nothing to wait for');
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

  testWidgets('a dropped link keeps voice for its grace, then ends it; the glyph only turns it off',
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
      await tester.pump(const Duration(seconds: 29));
      expect(voice.offs, before, reason: 'a drop the engine can ride out keeps the mic');
      expect(voice.phase, VoicePhase.on);
      await tester.pump(const Duration(seconds: 2));
      await tester.pumpAndSettle();
      expect(voice.offs, before + 1, reason: 'still down past the grace: voice goes off');
      expect(voice.phase, VoicePhase.off);
      expect(find.bySemanticsLabel('Voice off'), findsOneWidget);
      expect(_band(tester), 0);
      await tester.tap(find.byType(VoiceGlyph));
      await tester.pumpAndSettle();
      expect(voice.ons, 0, reason: 'down, the glyph never turns voice on');
      await tester.pumpWidget(_frame(_home(_state(), voice: voice)));
      await tester.pumpAndSettle();
    }

    voice.speak(VoicePhase.listening);
    await tester.pumpWidget(_frame(_home(_state(connection: Connection.reconnecting), voice: voice)));
    await tester.pump();
    final before = voice.offs;
    await tester.tap(find.byType(VoiceGlyph));
    await tester.pumpAndSettle();
    expect(voice.offs, before + 1, reason: 'while it rides the drop out, a tap still turns it off');
    await tester.pumpWidget(_frame(_home(_state(), voice: voice)));
    await tester.pumpAndSettle();
    semantics.dispose();
  });

  testWidgets('a link that comes back within the grace keeps voice on', (tester) async {
    _phone(tester);
    final voice = _Voice(phase: VoicePhase.listening);
    await tester.pumpWidget(_frame(_home(_state(), voice: voice)));
    await tester.pumpAndSettle();
    await tester.pumpWidget(_frame(_home(_state(connection: Connection.reconnecting), voice: voice)));
    await tester.pump(const Duration(seconds: 10));
    await tester.pumpWidget(_frame(_home(_state(), voice: voice)));
    await tester.pump(const Duration(seconds: 40));
    expect(voice.offs, 0);
    expect(voice.phase, VoicePhase.listening);
  });

  testWidgets('a session that ends on its own takes the edge all the way out', (tester) async {
    _phone(tester);
    final voice = _Voice(phase: VoicePhase.listening);
    await tester.pumpWidget(_frame(_home(_state(), voice: voice)));
    await tester.pumpAndSettle();
    expect(_band(tester), 1);

    voice.end(VoiceStop.refused);
    await tester.pump();
    expect(_says(tester), VoiceBandState.off);
    await tester.pump(const Duration(milliseconds: 600));
    expect(_band(tester), 0);
    expect(_ink(tester), 0, reason: 'the design says nothing about why voice stopped');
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
