import 'dart:convert';
import 'dart:io' show FileSystemException;

import 'package:agent_terminal/design/style.dart';
import 'package:agent_terminal/design/tokens.dart';
import 'package:agent_terminal/native/fake_at_native.dart';
import 'package:agent_terminal/proto/json.dart';
import 'package:agent_terminal/proto/messages.dart';
import 'package:agent_terminal/screens/media_tiles.dart';
import 'package:agent_terminal/screens/terminal.dart';
import 'package:agent_terminal/state/app_state.dart';
import 'package:agent_terminal/state/attach_files.dart';
import 'package:agent_terminal/state/media.dart';
import 'package:agent_terminal/state/settings.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

const _welcome =
    r'{"type":"welcome","proto":1,"host":"devbox","session":"pi","mirror_argv":["redil","mirror","{pane}"]}';

const _fleet = r'''{"type":"fleet","revision":3,"workspaces":[
 {"id":"w1","label":"datfit","repo":"datfit","linked_worktree":false,"panes":[
   {"id":"w1:p1","tab":1,"kind":{"kind":"agent","harness":{"name":"hermes"},"status":"idle","completion_seq":12,"state_change_seq":40},"title":"Fix the build","size":{"cols":120,"rows":40},"seen":false}]}]}''';

final _photoId = 'ab' * 32;
final _elsewhereId = 'cd' * 32;
final _fileId = 'ef' * 32;
final _pdfId = 'e0' * 32;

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
  Future<List<PickedFile>?> Function() pickFiles = _noFiles,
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
          pickFiles: pickFiles,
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

Future<List<PickedFile>?> _noFiles() => throw StateError('this test opens no file picker');

void _phone(WidgetTester tester, {double gestureBar = 0}) {
  tester.view.physicalSize = const Size(412, 915);
  tester.view.devicePixelRatio = 1;
  tester.view.viewPadding = FakeViewPadding(bottom: gestureBar);
  tester.view.padding = FakeViewPadding(bottom: gestureBar);
  addTearDown(tester.view.reset);
}

Finder get _camera => find.bySemanticsLabel('Attach media or files');

/// What a screen reader is offered now: [_camera] can still find the node a
/// folded tray last had.
void _noCamera({String? reason}) => expect(find.semantics.byLabel('Attach media or files'), findsNothing, reason: reason);

/// The tray's + by its glyph: the composer row carries the same label over the whole row, so a tap by label lands in the box.
Finder get _trayPlus => find.byWidgetPredicate((w) => w is Glyph && w.shape == GlyphShape.plus).last;
Finder get _mediaRow => find.bySemanticsLabel('Media');
Finder get _filesRow => find.bySemanticsLabel('Files');
Finder get _stripAdd => find.bySemanticsLabel('Add more media or files');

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

/// Swipes the tray out, taps its +, then Media in the menu; the test's pickMedia stands in for the sheet.
Future<void> _attachVia(WidgetTester tester) async {
  await _swipe(tester, const Offset(-80, 0));
  await tester.tap(_trayPlus);
  await tester.pumpAndSettle();
  await tester.tap(_mediaRow);
  await tester.pumpAndSettle();
}

/// The same tray +, then Files: the test's pickFiles stands in for Android's picker.
Future<void> _filesVia(WidgetTester tester) async {
  await _swipe(tester, const Offset(-80, 0));
  await tester.tap(_trayPlus);
  await tester.pumpAndSettle();
  await tester.tap(_filesRow);
  await tester.pumpAndSettle();
}

PickedFile _file(String name, int size) => PickedFile(
      name: name,
      size: size,
      read: () async => Uint8List(size),
    );

final _log = _file('crash-2026-11-17.log', 48000);
final _pdf = _file('store-preview-brief.pdf', 1200000);
final _movie = _file('screen-recording-full.mp4', 61 * 1000000);

/// What a keyboard does when it pastes an image or clip into the box.
Future<void> _paste(WidgetTester tester, String mimeType, Uint8List bytes) async {
  final box = tester.state<EditableTextState>(find.byType(EditableText));
  await tester.runAsync(() async {
    box.insertContent(KeyboardInsertedContent(mimeType: mimeType, uri: 'content://keyboard/1', data: bytes));
    await Future<void>.delayed(const Duration(milliseconds: 50));
  });
  await tester.pumpAndSettle();
}

Finder get _enter => find.widgetWithText(AtButton, '↵');

void main() {
  tearDown(mediaPreviews.clear);

  testWidgets('a right-to-left swipe on the message box slides the + out beside Enter', (tester) async {
    _phone(tester);
    final semantics = tester.ensureSemantics();
    await tester.pumpWidget(_screen(_state()));
    final closedWidth = tester.getSize(find.byType(TextField)).width;
    _noCamera(reason: 'nothing hints at it while closed');

    await _swipe(tester, const Offset(-80, 0));
    expect(_camera, findsOneWidget);
    expect(tester.getSize(find.byType(TextField)).width, lessThan(closedWidth - 40));

    await _swipe(tester, const Offset(80, 0));
    _noCamera();
    expect(tester.getSize(find.byType(TextField)).width, closedWidth);

    await _swipe(tester, const Offset(-80, 0));
    await tester.tapAt(const Offset(200, 400));
    await tester.pumpAndSettle();
    _noCamera(reason: 'a tap on the chat puts it back');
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
          onDelete: (_) {},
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

  testWidgets('three photos show in one row and a larger stack opens into rows of three', (tester) async {
    _phone(tester);
    final semantics = tester.ensureSemantics();
    try {
      final ids = [for (var i = 0; i < 5; i++) 'a${i + 1}' * 32];
      for (final id in ids) {
        mediaPreviews[id] = MediaPreview(bytes: _png, width: 160, height: 120);
      }
      AppState withPhotos(int count) => _state(
            turns: _turns(jsonEncode([
              for (final id in ids.take(count)) {'id': id, 'kind': 'photo'},
            ])),
          );
      Finder photo(int i, int total) => find.bySemanticsLabel('Open photo $i of $total');

      await tester.pumpWidget(_screen(withPhotos(3)));
      await tester.pumpAndSettle();
      expect(find.text('3 photos'), findsNothing);
      final firstRow = tester.getTopLeft(photo(1, 3)).dy;
      expect(tester.getTopLeft(photo(2, 3)).dy, firstRow);
      expect(tester.getTopLeft(photo(3, 3)).dy, firstRow);

      await tester.pumpWidget(_screen(withPhotos(5)));
      await tester.pumpAndSettle();
      final stack = find.text('5 photos');
      final reply = find.text('The button overlaps the bar.');
      final collapsed = tester.getTopLeft(reply).dy - tester.getTopLeft(stack).dy;
      expect(photo(1, 5), findsNothing);

      await tester.tap(stack);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 80));
      final during = tester.getTopLeft(reply).dy - tester.getTopLeft(stack).dy;
      await tester.pumpAndSettle();
      final expanded = tester.getTopLeft(reply).dy - tester.getTopLeft(stack).dy;
      expect(during, greaterThan(collapsed));
      expect(during, lessThan(expanded));

      final top = tester.getTopLeft(photo(1, 5));
      expect(tester.getTopLeft(photo(3, 5)).dy, top.dy);
      final secondRow = tester.getTopLeft(photo(4, 5));
      expect(secondRow.dx, top.dx);
      expect(secondRow.dy, greaterThan(top.dy));
      expect(tester.getTopLeft(photo(5, 5)).dy, secondRow.dy);

      await tester.tap(photo(5, 5));
      await tester.pumpAndSettle();
      expect(find.bySemanticsLabel('Photo 5 of 5'), findsOneWidget);
      await tester.drag(find.byType(PageView), const Offset(300, 0));
      await tester.pumpAndSettle();
      expect(find.bySemanticsLabel('Photo 4 of 5'), findsOneWidget);
      await tester.tap(find.bySemanticsLabel('Show photo 2'));
      await tester.pumpAndSettle();
      expect(find.bySemanticsLabel('Photo 2 of 5'), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(photo(5, 5), findsOneWidget);

      await tester.tap(stack);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 40));
      expect(photo(1, 5).hitTestable(), findsNothing);
      await tester.tap(stack);
      await tester.pumpAndSettle();
      expect(photo(5, 5), findsOneWidget);
      await tester.tap(stack);
      await tester.pumpAndSettle();
      expect(photo(5, 5), findsNothing);
      expect(tester.getTopLeft(reply).dy - tester.getTopLeft(stack).dy, collapsed);
    } finally {
      semantics.dispose();
    }
  });

  testWidgets('four photos open immediately under reduced motion and older photos keep their placeholder', (tester) async {
    _phone(tester);
    final semantics = tester.ensureSemantics();
    tester.platformDispatcher.accessibilityFeaturesTestValue = const FakeAccessibilityFeatures(disableAnimations: true);
    addTearDown(tester.platformDispatcher.clearAccessibilityFeaturesTestValue);
    try {
      mediaPreviews[_photoId] = MediaPreview(bytes: _png, width: 160, height: 120);
      await tester.pumpWidget(_screen(_state(turns: _turns(jsonEncode([
        {'id': _photoId, 'kind': 'photo'},
        for (final id in ['a1', 'b2', 'c3']) {'id': id * 32, 'kind': 'photo'},
      ])))));
      await tester.pumpAndSettle();

      final stack = find.text('4 photos');
      final open = find.bySemanticsLabel('Open photo 1 of 4');
      expect(open, findsNothing);
      await tester.tap(stack);
      await tester.pump();
      expect(tester.getSize(open).height, greaterThan(0));
      expect(tester.getTopLeft(open).dy + tester.getSize(open).height,
          lessThanOrEqualTo(tester.getTopLeft(find.text('what is wrong here')).dy));
      expect(find.bySemanticsLabel(RegExp(r'^Open photo [2-4]')), findsNothing);
      await tester.tap(open);
      await tester.pumpAndSettle();
      expect(find.text('1 / 4'), findsOneWidget);
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(open, findsOneWidget);
      await tester.tap(stack);
      await tester.pump();
      expect(open, findsNothing);
    } finally {
      semantics.dispose();
    }
  });

  testWidgets('a message on its way says how much of its media arrived, then that it was not sent', (tester) async {
    _phone(tester);
    final preview = MediaPreview(bytes: _png, width: 160, height: 120);
    final photo = Attachment(
      id: _photoId,
      ext: 'jpg',
      kind: MediaKind.photo,
      size: 10,
      read: () async => Uint8List(10),
      preview: preview,
    );
    mediaPreviews[_photoId] = preview;
    var state = promptSent(_state(), 'w1:p1', '', 1762880000, media: [photo]);
    state = updatePending(state, 1, (p) => p.withUploaded(0.4));
    await tester.pumpWidget(_screen(state));
    await tester.pumpAndSettle();
    expect(find.text('you · sending 40%'), findsOneWidget);
    final lone = tester.getSize(find.byType(MediaTile));
    expect(lone.width / lone.height, closeTo(4 / 3, 0.01), reason: 'a lone photo keeps its frame');

    state = updatePending(state, 1, (p) => p.withDelivery(Delivery.failed));
    await tester.pumpWidget(_screen(state));
    expect(find.text('you · not sent · tap to resend'), findsOneWidget);

    state = sendFailed(state, 1, 'the agent did not take Enter');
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
    expect(_stripAdd, findsOneWidget);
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

    await tester.tap(_stripAdd);
    await tester.pumpAndSettle();
    await tester.tap(_mediaRow);
    await tester.pumpAndSettle();
    expect(offered.last.map((a) => a.id), [_second.id]);
    expect(find.bySemanticsLabel('Remove video'), findsOneWidget, reason: 'closing the sheet changes nothing');

    await tester.tap(find.bySemanticsLabel('Remove video'));
    await tester.pumpAndSettle();
    expect(find.byType(MediaTile), findsNothing);
    expect(_stripAdd, findsNothing, reason: 'the strip goes with the last item');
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
    expect(find.text('// not sent · text kept'), findsOneWidget);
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

  testWidgets('terminal with a photo sent and the + out', (tester) async {
    _phone(tester, gestureBar: 24);
    mediaPreviews[_photoId] = MediaPreview(bytes: _png, width: 160, height: 120);
    await tester.pumpWidget(_screen(_state(turns: _turns('[{"id":"$_photoId","kind":"photo"}]'))));
    await _swipe(tester, const Offset(-80, 0));
    await expectLater(find.byType(MaterialApp), matchesGoldenFile('../docs/screens/terminal-attach.png'));
  });

  testWidgets('the attach menu has Media and Files and no title, and closes without a choice on scrim, Back, drag or Esc',
      (tester) async {
    _phone(tester);
    final semantics = tester.ensureSemantics();
    await tester.pumpWidget(_screen(_state()));
    await tester.enterText(find.byType(TextField), 'draft');
    await _swipe(tester, const Offset(-80, 0));

    Future<void> openMenu() async {
      await tester.tap(_trayPlus);
      await tester.pumpAndSettle();
      expect(_mediaRow, findsOneWidget);
      expect(_filesRow, findsOneWidget);
    }

    await openMenu();
    expect(find.byWidgetPredicate((w) => w is Glyph && w.shape == GlyphShape.media), findsOneWidget);
    expect(find.byWidgetPredicate((w) => w is Glyph && w.shape == GlyphShape.file), findsOneWidget);

    await tester.tapAt(const Offset(200, 40));
    await tester.pumpAndSettle();
    expect(_mediaRow, findsNothing, reason: 'the scrim closes it');

    await openMenu();
    expect(await tester.binding.handlePopRoute(), isTrue);
    await tester.pumpAndSettle();
    expect(_mediaRow, findsNothing, reason: 'Back closes it');

    await openMenu();
    await tester.fling(_mediaRow, const Offset(0, 400), 1200);
    await tester.pumpAndSettle();
    expect(_mediaRow, findsNothing, reason: 'a drag down closes it');

    await openMenu();
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(_mediaRow, findsNothing, reason: 'Esc closes it');

    expect(find.text('draft'), findsOneWidget, reason: 'the box keeps its text and the tray stays out');
    expect(_camera, findsOneWidget);
    semantics.dispose();
  });

  testWidgets('the menu takes no motion when the system asks for less', (tester) async {
    _phone(tester);
    await tester.pumpWidget(MediaQuery(
      data: const MediaQueryData(size: Size(412, 915), disableAnimations: true),
      child: _screen(_state()),
    ));
    await _swipe(tester, const Offset(-80, 0));
    await tester.tap(_trayPlus);
    await tester.pump();
    await tester.pump();
    expect(tester.getTopLeft(_filesRow).dy + tester.getSize(_filesRow).height, lessThanOrEqualTo(915),
        reason: 'the menu is fully up on the frame after the tap');
    expect(tester.hasRunningAnimations, isFalse);
  });

  testWidgets('a pick the phone cannot read leaves one ink line and the box as it was', (tester) async {
    _phone(tester);
    await tester.pumpWidget(_screen(_state(), pickFiles: () async => throw const FileSystemException('gone')));
    await tester.enterText(find.byType(TextField), 'keep me');
    await _filesVia(tester);
    expect(find.text('// that file could not be read · try again'), findsOneWidget);
    expect(find.text('keep me'), findsOneWidget);
  });

  testWidgets('on a Mac the + opens the file picker at once, with no Media to reach', (tester) async {
    _phone(tester);
    final semantics = tester.ensureSemantics();
    await tester.pumpWidget(_screen(_state(), pickFiles: () async => [_log]));
    await _swipe(tester, const Offset(-80, 0));
    await tester.tap(_trayPlus);
    await tester.pumpAndSettle();
    expect(_mediaRow, findsNothing);
    expect(find.bySemanticsLabel('File, crash-2026-11-17.log, 48 KB'), findsOneWidget);
    semantics.dispose();
  }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

  testWidgets('the same file picked twice lands once', (tester) async {
    _phone(tester);
    final semantics = tester.ensureSemantics();
    await tester.pumpWidget(_screen(_state(), pickFiles: () async => [_log]));
    await _filesVia(tester);
    await _filesVia(tester);
    expect(find.bySemanticsLabel('File, crash-2026-11-17.log, 48 KB'), findsOneWidget);
    semantics.dispose();
  });

  testWidgets('picked files land in the box after the media, the text stays, and Enter sends them together',
      (tester) async {
    _phone(tester);
    final semantics = tester.ensureSemantics();
    final sent = <(String, List<Attachment>)>[];
    await tester.pumpWidget(_screen(
      _state(),
      onSendMedia: (text, media) {
        sent.add((text, media));
        return true;
      },
      pickMedia: (_, _) async => [_first],
      pickFiles: () async => [_log, _pdf],
    ));
    await tester.enterText(find.byType(TextField), 'the crash starts at boot');
    await _attachVia(tester);
    await _filesVia(tester);

    final photo = tester.getRect(find.byType(MediaTile).first);
    final log = find.bySemanticsLabel('File, crash-2026-11-17.log, 48 KB');
    expect(log, findsOneWidget);
    expect(find.bySemanticsLabel('File, store-preview-brief.pdf, 1.2 MB'), findsOneWidget);
    expect(find.text('crash-2026-11-17.log'), findsOneWidget);
    expect(find.textContaining('LOG'), findsOneWidget);
    expect(tester.getSize(log), const Size(156, 72));
    expect(tester.getRect(log).left, greaterThan(photo.right), reason: 'after the media');
    expect(find.text('the crash starts at boot'), findsOneWidget, reason: 'the text stays in the box');
    expect(find.bySemanticsLabel('Remove crash-2026-11-17.log'), findsOneWidget);
    expect(_stripAdd, findsOneWidget, reason: 'the strip keeps its + tile');

    await tester.tap(_enter);
    await tester.pumpAndSettle();
    expect(sent, hasLength(1));
    expect(sent.single.$1, 'the crash starts at boot');
    expect([for (final a in sent.single.$2) a.kind], [MediaKind.photo, MediaKind.file, MediaKind.file]);
    expect([for (final a in sent.single.$2.skip(1)) a.file?.name], ['crash-2026-11-17.log', 'store-preview-brief.pdf']);
    expect(find.bySemanticsLabel('Remove crash-2026-11-17.log'), findsNothing);
    semantics.dispose();
  });

  testWidgets('a file over 25 MB stays out with one ink line, the rest of the pick lands and the text stays',
      (tester) async {
    _phone(tester);
    final semantics = tester.ensureSemantics();
    final sent = <(String, List<Attachment>)>[];
    await tester.pumpWidget(_screen(
      _state(),
      onSendMedia: (text, media) {
        sent.add((text, media));
        return true;
      },
      pickFiles: () async => [_movie, _log],
    ));
    await tester.enterText(find.byType(TextField), 'the recording is too big');
    await _filesVia(tester);

    expect(find.text('// screen-recording-full.mp4 is 61\u00a0MB · limit 25\u00a0MB'), findsOneWidget);
    expect(find.bySemanticsLabel('File, screen-recording-full.mp4, 61 MB'), findsNothing);
    expect(find.bySemanticsLabel('File, crash-2026-11-17.log, 48 KB'), findsOneWidget);
    expect(find.text('the recording is too big'), findsOneWidget);

    await tester.tap(_enter);
    await tester.pumpAndSettle();
    expect(sent.single.$1, 'the recording is too big');
    expect(sent.single.$2.single.file?.name, 'crash-2026-11-17.log');
    expect(find.text('// screen-recording-full.mp4 is 61\u00a0MB · limit 25\u00a0MB'), findsNothing,
        reason: 'the line goes once the message is sent');
    semantics.dispose();
  });

  testWidgets('a photo the keyboard pastes joins the box as a photo, and Enter sends it with the text', (tester) async {
    _phone(tester);
    final semantics = tester.ensureSemantics();
    final sent = <(String, List<Attachment>)>[];
    await tester.pumpWidget(_screen(
      _state(),
      onSendMedia: (text, media) {
        sent.add((text, media));
        return true;
      },
    ));
    await tester.enterText(find.byType(TextField), 'this one');
    expect(tester.widget<TextField>(find.byType(TextField)).contentInsertionConfiguration?.allowedMimeTypes,
        contains('image/png'));
    await _paste(tester, 'image/png', _png);

    expect(find.bySemanticsLabel('Remove photo'), findsOneWidget);
    expect(find.text('this one'), findsOneWidget, reason: 'the text stays in the box');
    await tester.tap(_enter);
    await tester.pumpAndSettle();
    expect(sent.single.$1, 'this one');
    expect(sent.single.$2.single.kind, MediaKind.photo);
    expect(sent.single.$2.single.ext, 'png');
    semantics.dispose();
  });

  testWidgets('a paste over 25 MB stays out with the ink line files get', (tester) async {
    _phone(tester);
    final semantics = tester.ensureSemantics();
    await tester.pumpWidget(_screen(_state()));
    await _paste(tester, 'video/mp4', Uint8List(61 * 1000000));
    expect(find.text('// pasted.mp4 is 61\u00a0MB · limit 25\u00a0MB'), findsOneWidget);
    expect(_stripAdd, findsNothing);
    semantics.dispose();
  });

  testWidgets('without a media sender the box tells the keyboard it takes text only', (tester) async {
    _phone(tester);
    await tester.pumpWidget(MaterialApp(
      home: Material(
        child: TerminalScreen(
          state: _state(),
          paneId: 'w1:p1',
          native: FakeAtNative(),
          initialView: TerminalView.zen,
          openRaw: (_) async => throw StateError('the zen view never opens a session'),
          onSend: (_) => true,
          pickFiles: _noFiles,
          onResend: (_) {},
          onDelete: (_) {},
          onAnswer: (_) {},
          onStop: () {},
          onBack: () {},
          onRetry: () {},
          onSwitch: (_) {},
        ),
      ),
    ));
    expect(tester.widget<TextField>(find.byType(TextField)).contentInsertionConfiguration, isNull);
  });

  testWidgets('the ink line goes once the strip changes: a ✕ on a file takes it away', (tester) async {
    _phone(tester);
    final semantics = tester.ensureSemantics();
    await tester.pumpWidget(_screen(_state(), pickFiles: () async => [_movie, _log]));
    await tester.enterText(find.byType(TextField), 'keep me');
    await _filesVia(tester);
    expect(find.textContaining('is 61\u00a0MB'), findsOneWidget);

    await tester.tap(find.bySemanticsLabel('Remove crash-2026-11-17.log'));
    await tester.pumpAndSettle();
    expect(find.textContaining('is 61\u00a0MB'), findsNothing);
    expect(find.bySemanticsLabel('File, crash-2026-11-17.log, 48 KB'), findsNothing);
    expect(find.text('keep me'), findsOneWidget);
    semantics.dispose();
  });

  testWidgets('a cancelled picker changes nothing and keeps the box', (tester) async {
    _phone(tester);
    final semantics = tester.ensureSemantics();
    await tester.pumpWidget(_screen(_state(), pickFiles: () async => null));
    await tester.enterText(find.byType(TextField), 'still here');
    await _filesVia(tester);
    expect(_stripAdd, findsNothing);
    expect(find.textContaining('is 61\u00a0MB'), findsNothing);
    expect(find.text('still here'), findsOneWidget);
    semantics.dispose();
  });

  testWidgets('a sent file is a hairline row under the photo and above the text', (tester) async {
    _phone(tester);
    await tester.pumpWidget(_screen(_state(
      turns: _turns(
        '[{"id":"$_photoId","kind":"photo"},'
        '{"id":"$_fileId","kind":"file","file":{"name":"crash-2026-11-17.log","bytes":48000}}]',
      ),
    )));
    await tester.pumpAndSettle();
    final row = find.bySemanticsLabel('File, crash-2026-11-17.log, 48 KB');
    expect(row, findsOneWidget);
    expect(find.text('crash-2026-11-17.log'), findsOneWidget);
    expect(find.text('48 KB'), findsOneWidget);
    expect(tester.getTopLeft(row).dy, greaterThan(tester.getBottomLeft(find.byType(MediaTile).first).dy));
    expect(tester.getTopLeft(find.text('what is wrong here')).dy, greaterThan(tester.getBottomLeft(row).dy));
    expect(tester.getSize(row).height, greaterThanOrEqualTo(44));
  });

  testWidgets('a file on its way shows its row in the pending message', (tester) async {
    _phone(tester);
    final file = fileAttachment(name: 'crash-2026-11-17.log', bytes: Uint8List(48000));
    final state = promptSent(_state(), 'w1:p1', 'look at this', 1762880000, media: [file]);
    await tester.pumpWidget(_screen(state));
    await tester.pumpAndSettle();
    expect(find.bySemanticsLabel('File, crash-2026-11-17.log, 48 KB'), findsOneWidget);
    expect(find.text('look at this'), findsOneWidget);
  });

  testWidgets('terminal with a photo and two files in the box, and one file too big left out', (tester) async {
    _phone(tester, gestureBar: 24);
    await tester.pumpWidget(_screen(
      _state(),
      pickMedia: (_, _) async => [_first],
      pickFiles: () async => [_movie, _log, _pdf],
    ));
    await tester.enterText(find.byType(TextField), 'the sidebar overlaps the board, and here are the logs');
    await _attachVia(tester);
    await _filesVia(tester);
    FocusManager.instance.primaryFocus?.unfocus();
    await tester.pumpAndSettle();
    await expectLater(find.byType(MaterialApp), matchesGoldenFile('../docs/screens/terminal-files.png'));
  });

  testWidgets('terminal with a photo and two files sent, the text under them', (tester) async {
    _phone(tester, gestureBar: 24);
    mediaPreviews[_photoId] = MediaPreview(bytes: _png, width: 160, height: 120);
    await tester.pumpWidget(_screen(_state(
      turns: _turns(
        '[{"id":"$_photoId","kind":"photo"},'
        '{"id":"$_fileId","kind":"file","file":{"name":"crash-2026-11-17.log","bytes":48000}},'
        '{"id":"$_pdfId","kind":"file","file":{"name":"store-preview-brief.pdf","bytes":1200000}}]',
      ),
    )));
    await tester.pumpAndSettle();
    await expectLater(find.byType(MaterialApp), matchesGoldenFile('../docs/screens/terminal-files-sent.png'));
  });
}
