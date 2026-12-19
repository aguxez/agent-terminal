import 'dart:convert';

import 'package:flutter/gestures.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:redil/design/tokens.dart';
import 'package:redil/native/fake_at_native.dart';
import 'package:redil/proto/json.dart';
import 'package:redil/proto/messages.dart';
import 'package:redil/screens/conversation.dart';
import 'package:redil/screens/goal_view.dart';
import 'package:redil/screens/markdown_view.dart';
import 'package:redil/screens/media_tiles.dart';
import 'package:redil/screens/terminal.dart';
import 'package:redil/state/app_state.dart';
import 'package:redil/state/media.dart';
import 'package:redil/state/settings.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'support/screen_helpers.dart';

const _welcome =
    r'{"type":"welcome","proto":1,"host":"devbox","session":"pi","mirror_argv":["redil","mirror","{pane}"]}';

const _zenFleet = r'''{"type":"fleet","revision":3,"workspaces":[
 {"id":"w1","label":"datfit","repo":"datfit","linked_worktree":false,"panes":[
   {"id":"w1:p1","tab":1,"kind":{"kind":"agent","harness":{"name":"hermes"},"status":"idle","completion_seq":12,"state_change_seq":40},"title":"Fix the build","size":{"cols":120,"rows":40},"seen":false}]}]}''';

const _boardFleet = '{"type":"fleet","revision":3,"workspaces":[{"id":"w17","label":"nails","repo":"nails",'
    '"linked_worktree":false,"path":"/home/aguxez/workspace/nails-development","panes":['
    '{"id":"w17:p38","tab":1,"kind":{"kind":"agent","harness":{"name":"hermes"},"status":"working",'
    '"completion_seq":12,"state_change_seq":40},"title":"Lead","size":{"cols":120,"rows":40},'
    '"seen":false,"member":{"lead":true}}],'
    '"channel":{"id":"nails","on_hold":0,"in_play":1}}]}';

/// A 160x120 PNG.
final _png = base64Decode('iVBORw0KGgoAAAANSUhEUgAAAKAAAAB4CAIAAAD6wG44AAABBklEQVR42u3cwQmAMAxA0Q7iAKWjOISXOrygO+gG4klC8uAPEPpugbRd56HENU8AWIAFWIAFWIAFGLAAC7AAC7B+At7nViHAgAEDBgwYMGDAgAEDBgwYsE2WAAuwAAuwAAMWYAEWYAEWYAEGLMACLMACLMACLMCABViABViABViAAQtwme51iRlgwIABCzBgwIABAwYMGDBgwIAFGDBgwIABAwYMGDBgwEoMPEbXS2GBP84PGDBgwIABAwYMGDBgwIABAxZgwIAVIMCABViABViABViAAQuwAAuwAAuwANcFdn3kt1kBFmABFmABFmDAAizAAizAAizAgAVYgAVYgAVYgAU4fw85W6O83JW1qwAAAABJRU5ErkJggg==');

MediaPreview _picture({int? seconds}) => MediaPreview(bytes: _png, width: 160, height: 120, seconds: seconds);

String _id(int n) => '${n.toRadixString(16).padLeft(2, '0')}${'a' * 62}';

String _media(Iterable<(String, String)> items) =>
    jsonEncode([for (final (id, kind) in items) {'id': id, 'kind': kind}]);

AppState _zenState(List<String> turns) {
  var state = reduce(const AppState(), ServerEvent(ServerMsg.fromJson(jsonObject(_welcome))));
  state = reduce(state, ServerEvent(ServerMsg.fromJson(jsonObject(_zenFleet))));
  state = reduce(
    state,
    ServerEvent(ServerMsg.fromJson(jsonObject('{"type":"turns","pane":"w1:p1","from":0,"turns":[${turns.join(',')}]}'))),
  );
  return reduce(state, const ConnectionEvent(Connection.live));
}

String _reply(String text, {String media = '[]', bool complete = true}) =>
    '{"kind":"agent","text":${jsonEncode(text)},"complete":$complete${media == '[]' ? '' : ',"media":$media'}}';

Widget _zen(AppState state) => MaterialApp(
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

AppState _goalState(List<String> entries) {
  var state = reduce(const AppState(), ServerEvent(ServerMsg.fromJson(jsonObject(_welcome))));
  state = reduce(state, ServerEvent(ServerMsg.fromJson(jsonObject(_boardFleet))));
  state = reduce(
    state,
    ServerEvent(ServerMsg.fromJson(jsonObject(
        '{"type":"channel","channel":"nails","from":0,"entries":[${[_goal, ...entries].join(',')}]}'))),
  );
  return reduce(state, const ConnectionEvent(Connection.live));
}

const _goal = '{"kind":"goal","id":"2","by":{"kind":"you"},"at":1795340030,"text":"Send the reminder",'
    '"state":"working","tasks":1,"lead":$_agent}';

String _message(String id, String by, String text, {String media = '[]', String thread = '2'}) =>
    '{"kind":"message","id":"$id","by":$by,"at":1795340040,"text":${jsonEncode(text)},'
    '"thread":"$thread"${media == '[]' ? '' : ',"media":$media'}}';

const _agent = '{"kind":"agent","pane":"w17:p38","profile":"hermes"}';
const _ada = '{"kind":"someone","handle":"ada"}';

Widget _board(AppState state) => MaterialApp(
      theme: ThemeData(useMaterial3: false, fontFamily: AtFonts.sans),
      home: Material(
        color: AtColors.bg,
        child: GoalScreen(
          state: state,
          workspaceId: 'w17',
          goalId: '2',
          onBack: () {},
          onOpenAgent: (_) {},
          onOpenTerminal: (_) {},
          onWatch: (_) {},
          onUnwatch: (_) {},
          onPost: (_, _, {required thread, mentions = const [], media = const [], resume = false, agrees, hardline}) => true,
          onResume: (_, _) => true,
          onRetryPost: (_) {},
          onDeletePost: (_) {},
          onRetry: () {},
          pickFiles: () async => null,
          pickMedia: (_, _) async => null,
        ),
      ),
    );

void main() {
  setUp(() {
    mediaPreviews.clear();
    mediaPreviews.fetcher = null;
  });

  group('decoding', () {
    test('an agent turn reads its media, and one without reads as before', () {
      final id = _id(1);
      final turn = Turn.fromJson(jsonObject(_reply('see', media: _media([(id, 'photo'), (_id(2), 'video')]))));
      expect(turn, isA<AgentTurn>());
      final media = (turn as AgentTurn).media;
      expect([for (final item in media) (item.id, item.kind)], [(id, MediaKind.photo), (_id(2), MediaKind.video)]);
      expect(turn.toJson()['media'], [
        {'id': id, 'kind': 'photo'},
        {'id': _id(2), 'kind': 'video'},
      ]);
      final bare = Turn.fromJson(jsonObject('{"kind":"agent","text":"ok","complete":true}')) as AgentTurn;
      expect(bare.media, isEmpty);
      expect(bare.toJson().containsKey('media'), isFalse);
    });

    test('fetch_preview, preview and preview_failed have the wire shape', () {
      expect(const FetchPreview('ab').toJson(), {'type': 'fetch_preview', 'id': 'ab'});
      expect(ClientMsg.fromJson(jsonObject('{"type":"fetch_preview","id":"ab"}')), isA<FetchPreview>());
      final video = ServerMsg.fromJson(jsonObject(
          '{"type":"preview","id":"ab","width":1920,"height":1080,"seconds":12,"offset":4,"data":"AAAA","last":false}'));
      expect(video, isA<PreviewMsg>());
      final chunk = video as PreviewMsg;
      expect((chunk.id, chunk.width, chunk.height, chunk.seconds, chunk.offset, chunk.data, chunk.last),
          ('ab', 1920, 1080, 12, 4, 'AAAA', false));
      final photo = ServerMsg.fromJson(jsonObject(
          '{"type":"preview","id":"ab","width":40,"height":30,"offset":0,"data":"AAAA","last":true}')) as PreviewMsg;
      expect(photo.seconds, isNull);
      expect(photo.toJson().containsKey('seconds'), isFalse);
      final failed = ServerMsg.fromJson(jsonObject('{"type":"preview_failed","id":"ab","reason":"unknown"}'));
      expect((failed as PreviewFailedMsg).reason, 'unknown');
    });
  });

  group('zen', () {
    testWidgets('one photo draws full frame, 10px under the reply text', (tester) async {
      phone(tester);
      final id = _id(1);
      mediaPreviews[id] = _picture();
      await tester.pumpWidget(_zen(_zenState([_reply('Here is the screenshot.', media: _media([(id, 'photo')]))])));
      await tester.pumpAndSettle();
      final tile = tester.widget<MediaTile>(find.byType(MediaTile));
      expect(tile.bytes, _png);
      final text = tester.getRect(find.byType(MarkdownView));
      final picture = tester.getRect(find.byType(MediaTile));
      expect(picture.top - text.bottom, 10);
      expect(picture.width / picture.height, closeTo(160 / 120, .01), reason: 'a lone photo keeps its shape');
    });

    testWidgets('three photos sit in one row of open-photo buttons', (tester) async {
      phone(tester);
      final semantics = tester.ensureSemantics();
      final ids = [for (var i = 1; i <= 3; i++) _id(i)];
      for (final id in ids) {
        mediaPreviews[id] = _picture();
      }
      await tester.pumpWidget(_zen(_zenState([_reply('Three.', media: _media([for (final id in ids) (id, 'photo')]))])));
      await tester.pumpAndSettle();
      expect(find.byType(MediaTile), findsNWidgets(3));
      final tops = [for (var i = 1; i <= 3; i++) tester.getTopLeft(find.bySemanticsLabel('Open photo $i of 3')).dy];
      expect(tops.toSet(), hasLength(1));
      semantics.dispose();
    });

    testWidgets('five photos fold into the stack', (tester) async {
      phone(tester);
      final ids = [for (var i = 1; i <= 5; i++) _id(i)];
      for (final id in ids) {
        mediaPreviews[id] = _picture();
      }
      await tester.pumpWidget(_zen(_zenState([_reply('Five.', media: _media([for (final id in ids) (id, 'photo')]))])));
      await tester.pumpAndSettle();
      expect(find.text('5 photos'), findsOneWidget);
    });

    testWidgets('a video shows its length', (tester) async {
      phone(tester);
      final id = _id(7);
      mediaPreviews[id] = _picture(seconds: 12);
      await tester.pumpWidget(_zen(_zenState([_reply('Recorded it.', media: _media([(id, 'video')]))])));
      await tester.pumpAndSettle();
      expect(tester.widget<DurationBadge>(find.byType(DurationBadge)).seconds, 12);
      expect(find.text('0:12'), findsOneWidget);
    });

    testWidgets('a preview that arrives after the row is drawn swaps the plain tile for the picture', (tester) async {
      phone(tester);
      final id = _id(3);
      final asked = <String>[];
      mediaPreviews.fetcher = (id) {
        asked.add(id);
        return true;
      };
      await tester.pumpWidget(_zen(_zenState([_reply('Done.', media: _media([(id, 'photo')]))])));
      await tester.pumpAndSettle();
      expect(asked, [id]);
      expect(tester.widget<MediaTile>(find.byType(MediaTile)).bytes, isNull);
      expect(find.text('photo'), findsOneWidget);

      mediaPreviews[id] = _picture();
      await tester.pump();
      expect(tester.widget<MediaTile>(find.byType(MediaTile)).bytes, _png);
      expect(find.text('photo'), findsNothing);
    });

    testWidgets('a failed preview leaves the plain tile and is not asked for again', (tester) async {
      phone(tester);
      final id = _id(4);
      final asked = <String>[];
      mediaPreviews.fetcher = (id) {
        asked.add(id);
        return true;
      };
      await tester.pumpWidget(_zen(_zenState([_reply('Done.', media: _media([(id, 'photo')]))])));
      await tester.pumpAndSettle();
      mediaPreviews.failed(id);
      mediaPreviews.want([id]);
      await tester.pumpAndSettle();
      expect(asked, [id]);
      expect(tester.widget<MediaTile>(find.byType(MediaTile)).bytes, isNull);
    });

    testWidgets('a photo with no id (a failed send) is never asked for', (tester) async {
      phone(tester);
      final asked = <String>[];
      mediaPreviews.fetcher = (id) {
        asked.add(id);
        return true;
      };
      await tester.pumpWidget(_zen(_zenState([_reply('Done.', media: _media([('', 'photo'), (_id(6), 'photo')]))])));
      await tester.pumpAndSettle();
      expect(asked, [_id(6)]);
    });

    testWidgets('a folded reply still shows its media', (tester) async {
      phone(tester);
      final id = _id(5);
      mediaPreviews[id] = _picture();
      final long = List.generate(40, (i) => 'line $i of a long reply').join('\n\n');
      await tester.pumpWidget(_zen(_zenState([
        _reply(long, media: _media([(id, 'photo')])),
        _reply('And the next reply.'),
      ])));
      await tester.pumpAndSettle();
      // The fold clips a taller markdown column, which debug builds report as an overflow.
      tester.takeException();
      expect(find.textContaining('more lines'), findsOneWidget, reason: 'the first reply is folded');
      expect(find.byType(MediaTile), findsOneWidget);
      expect(tester.widget<MediaTile>(find.byType(MediaTile)).bytes, _png);
    });
  });

  group("a goal's conversation", () {
    testWidgets('an agent message draws its photos under its text, as zen does', (tester) async {
      phone(tester);
      final ids = [for (var i = 1; i <= 3; i++) _id(i)];
      for (final id in ids) {
        mediaPreviews[id] = _picture();
      }
      await tester.pumpWidget(_board(_goalState([
        _message('3', _agent, 'Saved the shots.', media: _media([for (final id in ids) (id, 'photo')])),
      ])));
      await tester.pumpAndSettle();
      expect(find.byType(MediaTile), findsNWidgets(3));
      final text = tester.getRect(find.text('Saved the shots.'));
      expect(tester.getRect(find.byType(MediaTile).first).top - text.bottom, greaterThanOrEqualTo(10));
    });

    testWidgets('five photos fold into the stack and a video shows its length', (tester) async {
      phone(tester);
      final ids = [for (var i = 1; i <= 5; i++) _id(i)];
      for (final id in ids) {
        mediaPreviews[id] = _picture();
      }
      mediaPreviews[_id(9)] = _picture(seconds: 75);
      await tester.pumpWidget(_board(_goalState([
        _message('3', _agent, 'Photos.', media: _media([for (final id in ids) (id, 'photo')])),
        _message('4', _agent, 'Clip.', media: _media([(_id(9), 'video')])),
      ])));
      await tester.pumpAndSettle();
      expect(find.text('5 photos'), findsOneWidget);
      expect(find.text('1:15'), findsOneWidget);
    });

    testWidgets("another person's message and an agent's get their previews when they arrive", (tester) async {
      phone(tester);
      final asked = <String>[];
      mediaPreviews.fetcher = (id) {
        asked.add(id);
        return true;
      };
      await tester.pumpWidget(_board(_goalState([
        _message('3', _agent, 'From the agent.', media: _media([(_id(1), 'photo')])),
        _message('4', _ada, 'From ada.', media: _media([(_id(2), 'photo')])),
      ])));
      await tester.pumpAndSettle();
      expect(asked, unorderedEquals([_id(1), _id(2)]));
      expect(find.text('photo'), findsNWidgets(2));

      mediaPreviews[_id(2)] = _picture();
      await tester.pump();
      final tiles = tester.widgetList<MediaTile>(find.byType(MediaTile)).toList();
      expect(tiles.where((tile) => tile.bytes != null), hasLength(1), reason: 'only the row that shows the id changed');
      expect(find.text('photo'), findsOneWidget);
    });

    testWidgets("a task's note draws its media in the plan", (tester) async {
      phone(tester);
      mediaPreviews[_id(1)] = _picture();
      const task = '{"kind":"task","id":"8","goal":"2","by":$_agent,"at":1795340035,"title":"The template",'
          '"state":"working","holder":$_agent}';
      await tester.pumpWidget(_board(_goalState([
        task,
        _message('14', _agent, 'Shot of the template.', thread: '8', media: _media([(_id(1), 'photo')])),
      ])));
      await tester.pumpAndSettle();
      expect(find.byType(MediaTile), findsNothing);
      await tester.tap(find.textContaining('// tasks', findRichText: true));
      await tester.pumpAndSettle();
      await tester.tap(find.text('The template'));
      await tester.pumpAndSettle();
      expect(find.byType(MediaTile), findsOneWidget);
      expect(tester.widget<MediaTile>(find.byType(MediaTile)).bytes, _png);
    });
  });

  void setViewport(WidgetTester tester, Size size) {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
  }

  group('mobile and desktop layout', () {
    for (final (label, size, isDesktop) in [
      ('mobile', const Size(390, 844), false),
      ('desktop', const Size(1280, 800), true),
    ]) {
      testWidgets('zen chat renders single, grid, and 5-photo stack on $label without overflow', (tester) async {
        setViewport(tester, size);
        final ids = [for (var i = 1; i <= 9; i++) _id(i)];
        for (final id in ids) {
          mediaPreviews[id] = _picture();
        }
        await tester.pumpWidget(_zen(_zenState([
          _reply('Single.', media: _media([(ids[0], 'photo')])),
          _reply('Grid.', media: _media([for (final id in ids.sublist(1, 4)) (id, 'photo')])),
          _reply('Stack.', media: _media([for (final id in ids.sublist(4, 9)) (id, 'photo')])),
        ])));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expect(find.byType(MediaTile), findsNWidgets(7));
        expect(find.text('5 photos'), findsOneWidget);

        if (isDesktop) {
          final replyMediaRect = tester.getRect(find.byType(ReplyMedia).first);
          final messageMediaRect = tester.getRect(find.byType(MessageMedia).first);
          expect(messageMediaRect.width, AtSizes.msgYouMax);
          expect(messageMediaRect.left, replyMediaRect.left);
        }
      });

      testWidgets('goal chat renders single, grid, and 5-photo stack on $label without overflow', (tester) async {
        setViewport(tester, size);
        final ids = [for (var i = 1; i <= 9; i++) _id(i)];
        for (final id in ids) {
          mediaPreviews[id] = _picture();
        }
        await tester.pumpWidget(_board(_goalState([
          _message('3', _agent, 'Single.', media: _media([(ids[0], 'photo')])),
          _message('4', _agent, 'Grid.', media: _media([for (final id in ids.sublist(1, 4)) (id, 'photo')])),
          _message('5', _agent, 'Stack.', media: _media([for (final id in ids.sublist(4, 9)) (id, 'photo')])),
        ])));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expect(find.byType(MediaTile), findsNWidgets(7));
        expect(find.text('5 photos'), findsOneWidget);

        if (isDesktop) {
          final replyMediaRect = tester.getRect(find.byType(ReplyMedia).first);
          final messageMediaRect = tester.getRect(find.byType(MessageMedia).first);
          expect(messageMediaRect.width, AtSizes.msgYouMax);
          expect(messageMediaRect.left, replyMediaRect.left);
        }
      });
    }

    testWidgets('desktop hover on agent reply attachment shows pointer cursor', (tester) async {
      setViewport(tester, const Size(1280, 800));
      final id = _id(1);
      mediaPreviews[id] = _picture();
      await tester.pumpWidget(_zen(_zenState([_reply('Shot.', media: _media([(id, 'photo')]))])));
      await tester.pumpAndSettle();

      final pointer = TestPointer(1, PointerDeviceKind.mouse);
      await tester.sendEventToBinding(pointer.hover(tester.getCenter(find.byType(MediaTile))));
      await tester.pump();
      expect(
        RendererBinding.instance.mouseTracker.debugDeviceActiveCursor(1),
        SystemMouseCursors.click,
      );
    });
  });

  group('image-only agent replies', () {
    testWidgets('render in zen chat without top gap', (tester) async {
      setViewport(tester, const Size(390, 844));
      final id = _id(1);
      mediaPreviews[id] = _picture();
      await tester.pumpWidget(_zen(_zenState([_reply('', media: _media([(id, 'photo')]))])));
      await tester.pumpAndSettle();
      expect(find.byType(MediaTile), findsOneWidget);
      final replyMediaRect = tester.getRect(find.byType(ReplyMedia));
      final tileRect = tester.getRect(find.byType(MediaTile));
      expect(tileRect.top, replyMediaRect.top);
    });

    testWidgets('render in goal chat without top gap', (tester) async {
      setViewport(tester, const Size(390, 844));
      final id = _id(1);
      mediaPreviews[id] = _picture();
      await tester.pumpWidget(_board(_goalState([
        _message('3', _agent, '', media: _media([(id, 'photo')])),
      ])));
      await tester.pumpAndSettle();
      expect(find.byType(MediaTile), findsOneWidget);
      final replyMediaRect = tester.getRect(find.byType(ReplyMedia));
      final tileRect = tester.getRect(find.byType(MediaTile));
      expect(tileRect.top, replyMediaRect.top);
    });
  });

  group('photo viewer', () {
    testWidgets('tapping an agent reply photo opens PhotoViewer and Escape closes it in zen chat', (tester) async {
      setViewport(tester, const Size(1280, 800));
      final id = _id(1);
      mediaPreviews[id] = _picture();
      await tester.pumpWidget(_zen(_zenState([_reply('Shot.', media: _media([(id, 'photo')]))])));
      await tester.pumpAndSettle();

      await tester.tap(find.byType(MediaTile));
      await tester.pumpAndSettle();
      expect(find.text('attachments'), findsOneWidget);
      expect(find.text('1 / 1'), findsOneWidget);

      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(find.text('attachments'), findsNothing);
    });

    testWidgets('tapping an agent reply photo opens PhotoViewer and Escape closes it in goal chat', (tester) async {
      setViewport(tester, const Size(1280, 800));
      final id = _id(1);
      mediaPreviews[id] = _picture();
      await tester.pumpWidget(_board(_goalState([
        _message('3', _agent, 'Shot.', media: _media([(id, 'photo')])),
      ])));
      await tester.pumpAndSettle();

      await tester.tap(find.byType(MediaTile));
      await tester.pumpAndSettle();
      expect(find.text('attachments'), findsOneWidget);
      expect(find.text('1 / 1'), findsOneWidget);

      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(find.text('attachments'), findsNothing);
    });
  });
}
