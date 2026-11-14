import 'dart:convert';
import 'dart:typed_data';

import 'package:agent_terminal/design/style.dart';
import 'package:agent_terminal/design/tokens.dart';
import 'package:agent_terminal/native/fake_at_native.dart';
import 'package:agent_terminal/proto/json.dart';
import 'package:agent_terminal/proto/messages.dart';
import 'package:agent_terminal/screens/media_tiles.dart';
import 'package:agent_terminal/screens/terminal.dart';
import 'package:agent_terminal/state/app_state.dart';
import 'package:agent_terminal/state/media.dart';
import 'package:agent_terminal/state/settings.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

const _welcome =
    r'{"type":"welcome","proto":1,"host":"devbox","session":"pi","mirror_argv":["agent-terminal-host","mirror","{pane}"]}';

const _fleet = r'''{"type":"fleet","revision":3,"workspaces":[
 {"id":"w1","label":"datfit","repo":"datfit","linked_worktree":false,"panes":[
   {"id":"w1:p1","tab":1,"kind":{"kind":"agent","harness":{"name":"hermes"},"status":"idle","completion_seq":12,"state_change_seq":40},"title":"Fix the build","size":{"cols":120,"rows":40},"seen":false}]}]}''';

final _photoId = 'ab' * 32;
final _elsewhereId = 'cd' * 32;

String _turns(String media) =>
    '{"type":"turns","pane":"w1:p1","from":0,"turns":[{"kind":"you","text":"what is wrong here","at":1762880000,"answered":true,"media":$media},'
    '{"kind":"agent","text":"The button overlaps the bar.","complete":true}]}';

AppState _state({String? turns, bool working = false}) {
  var state = reduce(const AppState(), ServerEvent(ServerMsg.fromJson(jsonObject(_welcome))));
  final fleet = working ? _fleet.replaceFirst('"status":"idle"', '"status":"working"') : _fleet;
  state = reduce(state, ServerEvent(ServerMsg.fromJson(jsonObject(fleet))));
  if (turns != null) state = reduce(state, ServerEvent(ServerMsg.fromJson(jsonObject(turns))));
  return reduce(state, const ConnectionEvent(Connection.live));
}

typedef _Picker = Future<List<Attachment>?> Function(BuildContext, List<Attachment>);

Future<List<Attachment>?> _noSheet(BuildContext context, List<Attachment> attached) =>
    throw StateError('this test opens no media sheet');

Widget _screen(
  AppState state, {
  bool Function(String, List<Attachment>)? onSendMedia,
  _Picker pickMedia = _noSheet,
}) =>
    MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: ThemeData(fontFamily: AtFonts.sans, useMaterial3: false),
      home: Material(
        color: AtColors.bg,
        child: TerminalScreen(
          state: state,
          paneId: 'w1:p1',
          native: FakeAtNative(),
          initialView: TerminalView.zen,
          openRaw: (_) async => throw StateError('the zen view never opens a session'),
          onSend: (_) => true,
          onSendMedia: onSendMedia ?? (_, _) => true,
          pickMedia: pickMedia,
          onResend: (_) {},
          onAnswer: (_) {},
          onStop: () {},
          onBack: () {},
          onRetry: () {},
          onSwitch: (_) {},
        ),
      ),
    );

void _phone(WidgetTester tester, {double gestureBar = 0}) {
  tester.view.physicalSize = const Size(412, 915);
  tester.view.devicePixelRatio = 1;
  tester.view.viewPadding = FakeViewPadding(bottom: gestureBar);
  tester.view.padding = FakeViewPadding(bottom: gestureBar);
  addTearDown(tester.view.reset);
}

Finder get _camera => find.bySemanticsLabel('Add a photo or video');

Future<void> _swipe(WidgetTester tester, Offset by) async {
  await tester.dragFrom(tester.getCenter(find.byType(TextField)), by);
  await tester.pumpAndSettle();
}

/// A 160x120 PNG of a screen with a button over a bar.
final _png = base64Decode('iVBORw0KGgoAAAANSUhEUgAAAKAAAAB4CAIAAAD6wG44AAABBklEQVR42u3cwQmAMAxA0Q7iAKWjOISXOrygO+gG4klC8uAPEPpugbRd56HENU8AWIAFWIAFWIAFGLAAC7AAC7B+At7nViHAgAEDBgwYMGDAgAEDBgwYsE2WAAuwAAuwAAMWYAEWYAEWYAEGLMACLMACLMACLMCABViABViABViAAQtwme51iRlgwIABCzBgwIABAwYMGDBgwIAFGDBgwIABAwYMGDBgwEoMPEbXS2GBP84PGDBgwIABAwYMGDBgwIABAxZgwIAVIMCABViABViABViAAQuwAAuwAAuwANcFdn3kt1kBFmABFmABFmDAAizAAizAAizAgAVYgAVYgAVYgAU4fw85W6O83JW1qwAAAABJRU5ErkJggg==');

Attachment _picked(String id, {MediaKind kind = MediaKind.photo}) => Attachment(
      id: id,
      ext: kind == MediaKind.video ? 'mp4' : 'jpg',
      kind: kind,
      size: 10,
      read: () async => Uint8List(10),
      preview: MediaPreview(bytes: _png, width: 160, height: 120, seconds: kind == MediaKind.video ? 12 : null),
      assetId: 'asset-$id',
    );

final _first = _picked('11' * 32);
final _second = _picked('22' * 32, kind: MediaKind.video);

/// Swipes the camera out and taps it; the test's pickMedia stands in for the sheet.
Future<void> _attachVia(WidgetTester tester) async {
  await _swipe(tester, const Offset(-80, 0));
  // The tray button by its glyph: with text in the box the label's node is the whole row.
  await tester.tap(find.byWidgetPredicate((w) => w is Glyph && w.shape == GlyphShape.camera));
  await tester.pumpAndSettle();
}

Finder get _enter => find.widgetWithText(AtButton, '↵');

void main() {
  tearDown(mediaPreviews.clear);

  testWidgets('a right-to-left swipe on the message box slides the camera out beside Enter', (tester) async {
    _phone(tester);
    final semantics = tester.ensureSemantics();
    await tester.pumpWidget(_screen(_state()));
    final closedWidth = tester.getSize(find.byType(TextField)).width;
    expect(_camera, findsNothing, reason: 'nothing hints at it while closed');

    await _swipe(tester, const Offset(-80, 0));
    expect(_camera, findsOneWidget);
    expect(tester.getSize(find.byType(TextField)).width, lessThan(closedWidth - 40));

    await _swipe(tester, const Offset(80, 0));
    expect(_camera, findsNothing);
    expect(tester.getSize(find.byType(TextField)).width, closedWidth);

    await _swipe(tester, const Offset(-80, 0));
    await tester.tapAt(const Offset(200, 400));
    await tester.pumpAndSettle();
    expect(_camera, findsNothing, reason: 'a tap on the chat puts it back');
    semantics.dispose();
  });

  testWidgets('a short or vertical drag leaves the tray alone', (tester) async {
    _phone(tester);
    final semantics = tester.ensureSemantics();
    await tester.pumpWidget(_screen(_state()));
    await _swipe(tester, const Offset(-16, 0));
    await _swipe(tester, const Offset(-30, -60));
    expect(_camera, findsNothing);
    semantics.dispose();
  });

  testWidgets('without a media sender the message box has no tray to swipe out', (tester) async {
    _phone(tester);
    final semantics = tester.ensureSemantics();
    await tester.pumpWidget(MaterialApp(
      home: Material(
        child: TerminalScreen(
          state: _state(),
          paneId: 'w1:p1',
          native: FakeAtNative(),
          initialView: TerminalView.zen,
          openRaw: (_) async => throw StateError('unused'),
          onSend: (_) => true,
          onResend: (_) {},
          onAnswer: (_) {},
          onStop: () {},
          onBack: () {},
          onRetry: () {},
          onSwitch: (_) {},
        ),
      ),
    ));
    await _swipe(tester, const Offset(-80, 0));
    expect(_camera, findsNothing);
    semantics.dispose();
  });

  testWidgets('the message box keeps 28px off the bottom edge, and clears a gesture bar', (tester) async {
    _phone(tester);
    await tester.pumpWidget(_screen(_state()));
    final bottom = tester.getBottomLeft(find.byType(TextField).hitTestable()).dy;
    final box = tester.getRect(find.ancestor(of: find.byType(TextField), matching: find.byType(Container)).first);
    expect(915 - box.bottom, 28);
    expect(bottom, lessThan(915 - 28));

    _phone(tester, gestureBar: 24);
    await tester.pumpWidget(_screen(_state()));
    await tester.pumpAndSettle();
    final lifted = tester.getRect(find.ancestor(of: find.byType(TextField), matching: find.byType(Container)).first);
    expect(915 - lifted.bottom, 36, reason: '12px above a 24px bar');
  });

  testWidgets('a stored message shows its photo above the text; one from elsewhere is a plain tile', (tester) async {
    _phone(tester);
    mediaPreviews[_photoId] = MediaPreview(bytes: _png, width: 160, height: 120);
    await tester.pumpWidget(_screen(_state(
      turns: _turns('[{"id":"$_photoId","kind":"photo"},{"id":"$_elsewhereId","kind":"video"}]'),
    )));
    await tester.pumpAndSettle();
    expect(find.text('what is wrong here'), findsOneWidget);
    final tiles = tester.widgetList<MediaTile>(find.byType(MediaTile)).toList();
    expect(tiles, hasLength(2));
    expect(tiles.first.bytes, _png);
    expect(tiles.last.bytes, isNull);
    expect(find.text('video'), findsOneWidget, reason: 'no preview on this phone');
    final tile = tester.getRect(find.byType(MediaTile).first);
    expect(tile.width, tile.height, reason: 'two or more are square crops');
    expect(tester.getTopLeft(find.text('what is wrong here')).dy, greaterThan(tile.bottom));
  });

  testWidgets('a message on its way says how much of its media arrived, then that it was not sent', (tester) async {
    _phone(tester);
    final photo = Attachment(
      id: _photoId,
      ext: 'jpg',
      kind: MediaKind.photo,
      size: 10,
      read: () async => Uint8List(10),
      preview: MediaPreview(bytes: _png, width: 160, height: 120),
    );
    mediaPreviews[_photoId] = photo.preview;
    var state = promptSent(_state(), 'w1:p1', '', 1762880000, media: [photo]);
    state = updatePending(state, 'w1:p1', 1762880000, (p) => p.withUploaded(0.4));
    await tester.pumpWidget(_screen(state));
    await tester.pumpAndSettle();
    expect(find.text('you · sending 40%'), findsOneWidget);
    final lone = tester.getSize(find.byType(MediaTile));
    expect(lone.width / lone.height, closeTo(4 / 3, 0.01), reason: 'a lone photo keeps its frame');

    state = updatePending(state, 'w1:p1', 1762880000, (p) => p.withDelivery(Delivery.failed));
    await tester.pumpWidget(_screen(state));
    expect(find.text('you · not sent · tap to resend'), findsOneWidget);

    state = sendFailed(state, 'w1:p1', 1762880000, '', 'the agent did not take Enter');
    await tester.pumpWidget(_screen(state));
    expect(find.text('you · not sent · the agent did not take Enter · tap to resend'), findsOneWidget);
  });

  testWidgets('picked media waits in the box, and Enter sends it with the text as one message', (tester) async {
    _phone(tester);
    final semantics = tester.ensureSemantics();
    final sent = <(String, List<Attachment>)>[];
    List<Attachment>? offered;
    await tester.pumpWidget(_screen(
      _state(),
      onSendMedia: (text, media) {
        sent.add((text, media));
        return true;
      },
      pickMedia: (_, attached) async {
        offered = attached;
        return [_first, _second];
      },
    ));
    await tester.enterText(find.byType(TextField), 'the sidebar overlaps the board');
    await _attachVia(tester);
    expect(offered, isEmpty);
    expect(sent, isEmpty, reason: 'the sheet only attaches');
    expect(find.bySemanticsLabel('Remove photo'), findsOneWidget);
    expect(find.bySemanticsLabel('Remove video'), findsOneWidget);
    expect(find.bySemanticsLabel('Add more photos or videos'), findsOneWidget);
    expect(find.text('the sidebar overlaps the board'), findsOneWidget, reason: 'the text stays in the box');
    final strip = tester.getRect(find.byType(MediaTile).first);
    expect(strip.bottom, lessThanOrEqualTo(tester.getTopLeft(find.byType(TextField)).dy));

    await tester.tap(_enter);
    await tester.pumpAndSettle();
    expect(sent, hasLength(1));
    expect(sent.single.$1, 'the sidebar overlaps the board');
    expect(sent.single.$2.map((a) => a.id), [_first.id, _second.id]);
    expect(find.bySemanticsLabel('Remove photo'), findsNothing);
    expect(tester.widget<TextField>(find.byType(TextField)).controller!.text, isEmpty);
    semantics.dispose();
  });

  testWidgets('media alone sends, and a working agent offers Enter instead of stop while it is attached', (tester) async {
    _phone(tester);
    final semantics = tester.ensureSemantics();
    final sent = <(String, List<Attachment>)>[];
    await tester.pumpWidget(_screen(
      _state(turns: _turns('[]'), working: true),
      onSendMedia: (text, media) {
        sent.add((text, media));
        return true;
      },
      pickMedia: (_, _) async => [_first],
    ));
    expect(_enter, findsNothing, reason: 'an empty box over a working agent is stop');
    await _attachVia(tester);
    expect(_enter, findsOneWidget);
    await tester.tap(_enter);
    await tester.pumpAndSettle();
    expect(sent.single.$1, isEmpty);
    expect(sent.single.$2.single.id, _first.id);
    expect(_enter, findsNothing, reason: 'sent: the box is empty again');
    semantics.dispose();
  });

  testWidgets('the ✕ removes one item, + reopens the sheet with what is attached, and Close keeps it', (tester) async {
    _phone(tester);
    final semantics = tester.ensureSemantics();
    final answers = <List<Attachment>?>[
      [_first, _second],
      null,
    ];
    final offered = <List<Attachment>>[];
    await tester.pumpWidget(_screen(
      _state(),
      pickMedia: (_, attached) async {
        offered.add(attached);
        return answers.removeAt(0);
      },
    ));
    await tester.enterText(find.byType(TextField), 'keep me');
    await _attachVia(tester);
    await tester.tap(find.bySemanticsLabel('Remove photo'));
    await tester.pumpAndSettle();
    expect(find.bySemanticsLabel('Remove photo'), findsNothing);
    expect(find.bySemanticsLabel('Remove video'), findsOneWidget);
    expect(find.text('keep me'), findsOneWidget);

    await tester.tap(find.bySemanticsLabel('Add more photos or videos'));
    await tester.pumpAndSettle();
    expect(offered.last.map((a) => a.id), [_second.id]);
    expect(find.bySemanticsLabel('Remove video'), findsOneWidget, reason: 'closing the sheet changes nothing');

    await tester.tap(find.bySemanticsLabel('Remove video'));
    await tester.pumpAndSettle();
    expect(find.byType(MediaTile), findsNothing);
    expect(find.bySemanticsLabel('Add more photos or videos'), findsNothing, reason: 'the strip goes with the last item');
    semantics.dispose();
  });

  testWidgets('a message that never left the phone keeps its text and media', (tester) async {
    _phone(tester);
    final semantics = tester.ensureSemantics();
    await tester.pumpWidget(_screen(
      _state(),
      onSendMedia: (_, _) => false,
      pickMedia: (_, _) async => [_first],
    ));
    await tester.enterText(find.byType(TextField), 'look');
    await _attachVia(tester);
    await tester.tap(_enter);
    await tester.pumpAndSettle();
    expect(find.text('// not sent: no connection, your text is kept'), findsOneWidget);
    expect(find.text('look'), findsOneWidget);
    expect(find.bySemanticsLabel('Remove photo'), findsOneWidget);
    semantics.dispose();
  });

  testWidgets('terminal with two photos attached to a message', (tester) async {
    _phone(tester, gestureBar: 24);
    await tester.pumpWidget(_screen(_state(), pickMedia: (_, _) async => [_first, _second]));
    await tester.enterText(find.byType(TextField), 'the sidebar overlaps the board on these two');
    await _attachVia(tester);
    FocusManager.instance.primaryFocus?.unfocus();
    await tester.pumpAndSettle();
    await expectLater(find.byType(MaterialApp), matchesGoldenFile('../docs/screens/terminal-attached.png'));
  });

  testWidgets('terminal with a photo sent and the camera out', (tester) async {
    _phone(tester, gestureBar: 24);
    mediaPreviews[_photoId] = MediaPreview(bytes: _png, width: 160, height: 120);
    await tester.pumpWidget(_screen(_state(turns: _turns('[{"id":"$_photoId","kind":"photo"}]'))));
    await _swipe(tester, const Offset(-80, 0));
    await expectLater(find.byType(MaterialApp), matchesGoldenFile('../docs/screens/terminal-attach.png'));
  });
}
