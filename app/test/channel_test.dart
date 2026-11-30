import 'dart:convert';
import 'dart:typed_data';

import 'package:agent_terminal/design/style.dart';
import 'package:agent_terminal/design/tokens.dart';
import 'package:agent_terminal/proto/json.dart';
import 'package:agent_terminal/proto/messages.dart';
import 'package:agent_terminal/screens/channel.dart';
import 'package:agent_terminal/screens/composer.dart' show SweepClip;
import 'package:agent_terminal/screens/conversation.dart';
import 'package:agent_terminal/screens/home.dart' show AgentTile;
import 'package:agent_terminal/screens/menu_parts.dart';
import 'package:agent_terminal/screens/slash_list.dart';
import 'package:agent_terminal/screens/media_tiles.dart';
import 'package:agent_terminal/screens/mention_list.dart';
import 'package:agent_terminal/screens/workspace_menu.dart';
import 'package:agent_terminal/state/app_state.dart';
import 'package:agent_terminal/state/attach_files.dart';
import 'package:agent_terminal/state/media.dart';
import 'package:agent_terminal/voice/voice_input.dart';
import 'package:flutter/gestures.dart' show kLongPressTimeout;
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart' show LogicalKeyboardKey, TextInputAction, TextInputType;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

const _welcome =
    r'{"type":"welcome","proto":1,"host":"devbox","session":"pi","mirror_argv":["redil","mirror","{pane}"]}';

/// nails: hermes 01 leads, hermes 02 and 03 rest, codex 01 holds #6 (the
/// workers the host started), claude 01 works #8.
String _fleet({int onHold = 1, int inPlay = 4, bool joiners = false}) =>
    '{"type":"fleet","revision":3,"workspaces":[{"id":"w17","label":"nails","repo":"nails",'
    '"linked_worktree":false,"path":"/home/aguxez/workspace/nails-development","panes":['
    '{"id":"w17:p38","tab":1,"kind":{"kind":"agent","harness":{"name":"hermes"},"status":"working",'
    '"completion_seq":12,"state_change_seq":40},"title":"Lead","size":{"cols":120,"rows":40},'
    '"seen":false,"member":{"lead":true}},'
    '{"id":"w17:p3G","tab":2,"kind":{"kind":"agent","harness":{"name":"hermes"},"status":"idle",'
    '"completion_seq":1,"state_change_seq":1},"title":"Help","size":{"cols":120,"rows":40},'
    '"seen":false,"member":{"worker_of":"w17:p38"}},'
    '{"id":"w17:p3S","tab":3,"kind":{"kind":"agent","harness":{"name":"hermes"},"status":"idle",'
    '"completion_seq":1,"state_change_seq":1},"title":"Help","size":{"cols":120,"rows":40},'
    '"seen":false,"member":{"worker_of":"w17:p38"}},'
    '{"id":"w17:pZ1","tab":4,"kind":{"kind":"agent","harness":{"name":"codex"},"status":"blocked",'
    '"completion_seq":3,"state_change_seq":9},"title":"Add reminder_at","size":{"cols":120,"rows":40},'
    '"seen":false,"member":{"worker_of":"w17:p38","hold":"6"}},'
    '{"id":"w17:pZ2","tab":5,"kind":{"kind":"agent","harness":{"name":"claude"},"status":"working",'
    '"completion_seq":4,"state_change_seq":9},"title":"Send the reminder","size":{"cols":120,"rows":40},'
    '"seen":false,"member":{"worker_of":"w17:p38"}}'
    '${joiners ? ',{"id":"w17:p9","tab":6,"kind":{"kind":"agent","harness":{"name":"codex"},"status":"idle",'
        '"completion_seq":0,"state_change_seq":0},"title":"Ran by hand","size":{"cols":120,"rows":40},"seen":true},'
        '{"id":"w17:p9S","tab":7,"kind":{"kind":"shell"},"title":"","size":{"cols":120,"rows":40},"seen":true}' : ''}],'
    '"channel":{"id":"nails","on_hold":$onHold,"in_play":$inPlay}}]}';

/// The channel's log as `app/channel.html` draws it. [answered] is the demo's
/// `done`: your reply in #6 went, the hold is lifted, and #6's line came back
/// after it, done, with its result.
String _channel({
  bool answered = false,
  bool taskStates = false,
  bool strangers = false,
  bool thread9 = false,
  bool mentions = false,
  String detail9 = 'One template the job runner fills in for every booking: when it starts, and the link to change it.',
  String detail8 = 'Queues the mail from the existing job runner.',
  String title8 = 'Send the reminder 24 h before',
}) {
  final hold = answered
      ? '{"by":{"kind":"agent","pane":"w17:pZ1","profile":"codex"},"answered":true,'
          '"text":"The migration is written and its tests pass. My sandbox can\'t write .git, so I can\'t commit. Can you commit migrations/0042_reminder_at.sql and tell me the sha?"}'
      : '{"by":{"kind":"agent","pane":"w17:pZ1","profile":"codex"},'
          '"text":"The migration is written and its tests pass. My sandbox can\'t write .git, so I can\'t commit. Can you commit migrations/0042_reminder_at.sql and tell me the sha?"}';
  final done = answered
      ? ',{"kind":"message","id":"31","by":{"kind":"you"},"at":1795340790,"thread":"6","text":"Committed as a1c9e3."},'
          '{"kind":"task","id":"6","by":{"kind":"agent","pane":"w17:p38","profile":"hermes"},"at":1795340050,'
          '"title":"Add reminder_at to bookings","state":"done","holder":{"kind":"agent","pane":"w17:pZ1","profile":"codex"},'
          '"hold":$hold,"result":"migration 0042 · a1c9e3","finished_at":1795340800}'
      : '';
  final task6 = answered
      ? '{"kind":"task","id":"6","by":{"kind":"agent","pane":"w17:p38","profile":"hermes"},"at":1795340050,'
          '"title":"Add reminder_at to bookings","state":"blocked","holder":{"kind":"agent","pane":"w17:pZ1","profile":"codex"},'
          '"hold":$hold}'
      : '{"kind":"task","id":"6","by":{"kind":"agent","pane":"w17:p38","profile":"hermes"},"at":1795340050,'
          '"title":"Add reminder_at to bookings","state":"blocked","holder":{"kind":"agent","pane":"w17:pZ1","profile":"codex"},'
          '"hold":$hold}';
  final extras = taskStates
      ? ',{"kind":"task","id":"13","by":{"kind":"agent","pane":"w17:p38","profile":"hermes"},"at":1795340060,'
          '"title":"Reminder copy for the mail","state":"ready"},'
          '{"kind":"task","id":"14","by":{"kind":"agent","pane":"w17:p38","profile":"hermes"},"at":1795340061,'
          '"title":"Backfill reminder_at on old rows","state":"failed",'
          '"holder":{"kind":"agent","pane":"w17:pZ1","profile":"codex"},"result":"tests failed: 3 of 41"},'
          '{"kind":"task","id":"15","by":{"kind":"agent","pane":"w17:p38","profile":"hermes"},"at":1795340062,'
          '"title":"Drop the old cron job","state":"canceled","result":"never ran"}'
      : '';
  // The lead names a worker it holds and a pane the fleet no longer has
  // (decision BW).
  final naming = mentions
      ? ',{"kind":"message","id":"50","by":{"kind":"agent","pane":"w17:p38","profile":"hermes"},"at":1795340500,'
          '"text":"Over to @[w17:pZ2]; @[w17:pGone] has left."}'
      : '';
  // Voices the fleet does not hold (decision BH): a board agent whose pane is
  // gone, and a handle from outside it.
  final away = strangers
      ? ',{"kind":"message","id":"41","by":{"kind":"agent","profile":"codex-2"},"at":1795340400,'
          '"text":"Ran the suite on the board: 38 of 41 pass; the same three tests fail."},'
          '{"kind":"message","id":"42","by":{"kind":"someone","handle":"ada"},"at":1795340410,'
          '"text":"Reviewed the template this morning."}'
      : '';
  // #9's thread, with no replies yet (decision BH): nothing sits under its root.
  final empty = thread9
      ? ',{"kind":"task","id":"9","by":{"kind":"agent","pane":"w17:p38","profile":"hermes"},"at":1795340053,'
          '"title":"Write the reminder email template",'
          '"detail":"$detail9",'
          '"state":"working","holder":{"kind":"agent","pane":"w17:pZ2","profile":"claude"}}'
      : '';
  return '{"type":"channel","channel":"nails","from":0,"entries":['
      '{"kind":"message","id":"2","by":{"kind":"you"},"at":1795340020,'
      '"text":"@[w17:p38] add a reminder email 24 h before each booking. Split it into tasks; start workers if you need them."},'
      '{"kind":"message","id":"3","by":{"kind":"agent","pane":"w17:p38","profile":"hermes"},"at":1795340040,'
      '"text":"Planned four tasks. Starting codex 01 and claude 01 for the first two."},'
      '{"kind":"message","id":"4","by":{"kind":"agent","pane":"w17:p38","profile":"hermes"},"at":1795340041,'
      '"text":"Codex 01 takes the migration, claude 01 the job. I\'ll review when both are done."},'
      '{"kind":"host","at":1795340045,"did":{"kind":"started","lead":"w17:p38","workers":["w17:pZ1","w17:pZ2"]}},'
      '$task6,'
      '{"kind":"task","id":"8","by":{"kind":"agent","pane":"w17:p38","profile":"hermes"},"at":1795340051,'
      '"title":"$title8","detail":"$detail8",'
      '"state":"working","holder":{"kind":"agent","pane":"w17:pZ2","profile":"claude"}},'
      '{"kind":"task","id":"10","by":{"kind":"agent","pane":"w17:p38","profile":"hermes"},"at":1795340052,'
      '"title":"Tests for the reminder job","state":"waiting","needs":["8"]},'
      '{"kind":"message","id":"14","by":{"kind":"agent","pane":"w17:pZ2","profile":"claude"},"at":1795340300,'
      '"thread":"8","text":"Job scheduled with the existing queue; writing the template now."}'
      '$extras$away$empty$done$naming]}';
}

const _shortDetail9 = 'One template the job runner fills in for every booking: when it starts, and the link to change it.';
const _shortDetail8 = 'Queues the mail from the existing job runner.';

/// A lead's whole spec as a task's description (channel #104).
final _longDetail = List.filled(60, 'The spec goes on with file paths, test commands and the rules to follow.').join(' ');

AppState _state({
  bool answered = false,
  int onHold = 1,
  int inPlay = 4,
  bool joiners = false,
  bool taskStates = false,
  bool strangers = false,
  bool thread9 = false,
  bool mentions = false,
  String? detail9,
  String? detail8,
  String? title8,
  bool log = true,
  Connection connection = Connection.live,
}) {
  var state = reduce(const AppState(), ServerEvent(ServerMsg.fromJson(jsonObject(_welcome))));
  state = reduce(state, ServerEvent(ServerMsg.fromJson(jsonObject(_fleet(onHold: onHold, inPlay: inPlay, joiners: joiners)))));
  if (!log) return reduce(state, ConnectionEvent(connection));
  state = reduce(state, ServerEvent(ServerMsg.fromJson(jsonObject(
      _channel(
        answered: answered,
        taskStates: taskStates,
        strangers: strangers,
        mentions: mentions,
        thread9: thread9,
        detail9: detail9 ?? _shortDetail9,
        detail8: detail8 ?? _shortDetail8,
        title8: title8 ?? 'Send the reminder 24 h before',
      )))));
  return reduce(state, ConnectionEvent(connection));
}

/// The host could not serve the channel: no board, or a board not answering.
AppState _unavailable(AppState state, {String reason = 'connection refused'}) => reduce(
      state,
      ServerEvent(ServerMsg.fromJson(jsonObject(
          '{"type":"channel_failed","channel":"nails","reason":"$reason"}'))),
    );

/// One more entry at the log's end, as the host streams it.
AppState _more(AppState state, String entry) {
  final from = state.channelById('nails')?.entries.length ?? 0;
  return reduce(
    state,
    ServerEvent(ServerMsg.fromJson(jsonObject('{"type":"channel","channel":"nails","from":$from,"entries":[$entry]}'))),
  );
}

/// The log at its end: where each log was left outlives a test (as in zen),
/// so a test that needs the end flings there first.
Future<void> _atEnd(WidgetTester tester) async {
  await tester.fling(_log, const Offset(0, -20000), 8000);
  await tester.pumpAndSettle();
}

/// Scrolls the log up until [target], which a lazy log may not have built, is on screen.
Future<void> _reveal(WidgetTester tester, Finder target) async {
  await tester.scrollUntilVisible(target, -200, scrollable: find.descendant(of: _log, matching: find.byType(Scrollable)));
  await tester.pumpAndSettle();
}

/// The log's scroll, not the thread head's (which keeps no controller).
final _log = find.byWidgetPredicate((w) => w is CustomScrollView && w.controller != null);

/// How far down the log is scrolled.
double _offset(WidgetTester tester) => tester.widget<CustomScrollView>(_log).controller?.offset ?? -1;

String _said(String id, String text, {int at = 1795341000}) =>
    '{"kind":"message","id":"$id","by":{"kind":"agent","pane":"w17:pZ2","profile":"claude"},"at":$at,"text":"$text"}';

/// The same log with [count] agent messages after everything else, so its foot
/// sits well below the hold a screen opens on.
AppState _chatty(AppState state, {int count = 40}) {
  final entries = [
    for (var i = 0; i < count; i++)
      '{"kind":"message","id":"c$i","by":{"kind":"agent","pane":"w17:pZ2","profile":"claude"},'
          '"at":${1795340900 + i},"text":"queued the template run $i"}',
  ].join(',');
  return reduce(
    state,
    ServerEvent(ServerMsg.fromJson(jsonObject(
        '{"type":"channel","channel":"nails","from":999,"entries":[$entries]}'))),
  );
}

/// A lazy log builds only what is near the screen; a test that reads rows
/// across the whole log gives the phone [height] enough to hold them.
void _phone(WidgetTester tester, {double height = 915}) {
  tester.view.physicalSize = Size(412, height);
  tester.view.devicePixelRatio = 1;
  tester.view.viewPadding = const FakeViewPadding(bottom: 24);
  tester.view.padding = const FakeViewPadding(bottom: 24);
  addTearDown(tester.view.reset);
}

Workspace _workspace(AppState state) => state.workspaceById('w17')!;

Widget _menu(AppState state, {VoidCallback? onChannel}) => MaterialApp(
      theme: ThemeData(useMaterial3: false, fontFamily: AtFonts.sans),
      home: Material(
        color: AtColors.bg,
        child: WorkspaceMenu(
          state: state,
          workspace: _workspace(state),
          onClose: () {},
          onChannel: onChannel ?? () {},
          onStart: (_) {},
          onCreateWorktree: (_, _, _) {},
        ),
      ),
    );

Widget _screen(
  AppState state, {
  ChannelPost? onPost,
  void Function(String)? onResume,
  void Function(Pane)? onOpenAgent,
  void Function(PendingPost)? onRetryPost,
  void Function(PendingPost)? onDeletePost,
  VoidCallback? onWatch,
  VoidCallback? onUnwatch,
  VoiceInputFake? voice,
  String? focusTask,
  Future<List<PickedFile>?> Function()? pickFiles,
  VoidCallback? onSettings,
}) =>
    MaterialApp(
      theme: ThemeData(useMaterial3: false, fontFamily: AtFonts.sans),
      home: Material(
        color: AtColors.bg,
        child: ChannelScreen(
          state: state,
          workspaceId: 'w17',
          focusTask: focusTask,
          onBack: () {},
          onOpenAgent: onOpenAgent ?? (_) {},
          onWatch: onWatch ?? () {},
          onUnwatch: onUnwatch ?? () {},
          onPost: onPost ?? (_, {thread, mentions = const [], media = const [], resume = false, terms, agrees}) => true,
          onResume: (task) {
            onResume?.call(task);
            return true;
          },
          onRetryPost: onRetryPost ?? (_) {},
          onDeletePost: onDeletePost ?? (_) {},
          onRetry: () {},
          voice: voice,
          pickFiles: pickFiles ?? () async => null,
          pickMedia: (_, _) async => null,
          onSettings: onSettings,
        ),
      ),
    );

/// A member's row in the @ list, by the label a screen reader hears.
Finder _mentionRow(String name, {String state = 'needs you|working|finished|resting'}) =>
    find.descendant(
      of: find.byType(MentionList),
      matching: find.byWidgetPredicate(
        (w) => w is SuggestionRow && RegExp('^${RegExp.escape(name)}, ($state)\$').hasMatch(w.semanticsLabel ?? ''),
      ),
    );

/// A 1x1 PNG.
final _pastedPng = base64Decode('iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==');

void main() {
  group('opening an agent from the log (decision BW)', () {
    Future<List<String>> mount(WidgetTester tester, {bool strangers = false}) async {
      _phone(tester);
      final opened = <String>[];
      await tester.pumpWidget(_screen(
        _state(mentions: true, strangers: strangers),
        onOpenAgent: (pane) => opened.add(pane.id),
      ));
      await tester.pumpAndSettle();
      await _atEnd(tester);
      return opened;
    }

    // Where a semantics node with [label] sits on screen: the [nth] one.
    Offset centerOf(String label, {required int nth}) {
      final node = find.semantics.byLabel(label).evaluate().elementAt(nth);
      var to = Matrix4.identity();
      for (SemanticsNode? up = node; up != null; up = up.parent) {
        final local = up.transform;
        if (local != null) to = local.multiplied(to);
      }
      return MatrixUtils.transformPoint(to, node.rect.center);
    }

    int count(String label) => find.semantics.byLabel(label).evaluate().length;

    testWidgets('a tap on a run\'s tile opens that agent, and the tile says so', (tester) async {
      final semantics = tester.ensureSemantics();
      final opened = await mount(tester);
      expect(find.semantics.byLabel('Open hermes 01'), findsWidgets);
      // The tile is 32px at the run's left, 44px of tap area, its text 44px to its right.
      final label = tester.getTopLeft(find.textContaining('hermes 01 · ').last);
      await tester.tapAt(label + const Offset(-44 + 16, 16));
      await tester.pumpAndSettle();
      expect(opened, ['w17:p38']);
      semantics.dispose();
    });

    testWidgets('the name and time beside the tile open it too', (tester) async {
      final opened = await mount(tester);
      await tester.tap(find.textContaining('hermes 01 · ').last);
      await tester.pumpAndSettle();
      expect(opened, ['w17:p38']);
    });

    testWidgets('a tap on an @name of a held member opens that agent, once', (tester) async {
      final semantics = tester.ensureSemantics();
      final opened = await mount(tester);
      expect(find.semantics.byLabel('Open claude 01'), findsOneWidget);
      await tester.tapAt(centerOf('Open claude 01', nth: 0));
      await tester.pumpAndSettle();
      expect(opened, ['w17:pZ2']);
      semantics.dispose();
    });

    testWidgets('a screen reader opens it from the @name\'s own button', (tester) async {
      final semantics = tester.ensureSemantics();
      final opened = await mount(tester);
      tester.semantics.tap(find.semantics.byLabel('Open claude 01'));
      await tester.pumpAndSettle();
      expect(opened, ['w17:pZ2']);
      semantics.dispose();
    });

    testWidgets('your own @name opens the agent too', (tester) async {
      final semantics = tester.ensureSemantics();
      _phone(tester);
      final opened = <String>[];
      await tester.pumpWidget(_screen(_state(), onOpenAgent: (pane) => opened.add(pane.id)));
      await tester.pumpAndSettle();
      await tester.fling(find.byType(Scrollable).first, const Offset(0, 3000), 5000);
      await tester.pumpAndSettle();
      final first = find.semantics.byLabel('Open hermes 01').evaluate().first;
      expect(first.rect.height, lessThan(AtSizes.hit), reason: 'the words of your message, not a run\'s tile');
      await tester.tapAt(centerOf('Open hermes 01', nth: 0));
      await tester.pumpAndSettle();
      expect(opened, ['w17:p38']);
      semantics.dispose();
    });

    testWidgets('a pane the fleet no longer holds, and a board-only author, stay inert', (tester) async {
      final semantics = tester.ensureSemantics();
      final opened = await mount(tester, strangers: true);
      expect(count('Open w17:pGone'), 0);
      expect(count('Open codex-2'), 0);
      expect(find.textContaining('@w17:pGone', findRichText: true), findsOneWidget);
      await tester.tap(find.textContaining('codex-2 · ').last);
      await tester.tap(find.textContaining('@w17:pGone', findRichText: true).last);
      await tester.pumpAndSettle();
      expect(opened, isEmpty);
      semantics.dispose();
    });

    testWidgets('held text still selects around a mention', (tester) async {
      await mount(tester);
      final words = find.textContaining('has left', findRichText: true);
      final start = tester.getTopLeft(words.last) + const Offset(2, 12);
      final hold = await tester.startGesture(start);
      await tester.pump(kLongPressTimeout + const Duration(milliseconds: 100));
      await hold.up();
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    });
  });

  testWidgets('the head has a 44px Channel settings control at its right end, and it opens them (BU)', (tester) async {
    _phone(tester);
    final semantics = tester.ensureSemantics();
    var opened = 0;
    await tester.pumpWidget(_screen(_state(), onSettings: () => opened++));
    await tester.pumpAndSettle();

    final control = find.bySemanticsLabel('Channel settings');
    expect(control, findsOneWidget);
    final box = tester.getRect(find.ancestor(of: find.byWidgetPredicate((w) => w is Glyph && w.shape == GlyphShape.settings), matching: find.byType(SizedBox)).first);
    expect(box.size, const Size(44, 44));
    expect(box.right, closeTo(412 - AtSpace.edgeInput, 0.5), reason: 'at the rail\'s right end, where Home\'s Settings sits');
    await tester.tap(control);
    expect(opened, 1);
    semantics.dispose();
  });

  testWidgets('with no way to read the settings the control is hidden and its slot stays empty', (tester) async {
    _phone(tester);
    final semantics = tester.ensureSemantics();
    await tester.pumpWidget(_screen(_state()));
    await tester.pumpAndSettle();

    expect(find.bySemanticsLabel('Channel settings'), findsNothing);
    expect(find.byWidgetPredicate((w) => w is Glyph && w.shape == GlyphShape.settings), findsNothing);
    final crumb = tester.getRect(find.bySemanticsLabel(RegExp('^Switch pane')));
    expect(crumb.right, closeTo(412 - AtSpace.edgeInput - 44, 0.5), reason: 'the breadcrumb stops short of the empty slot');
    semantics.dispose();
  });

  testWidgets('on a Mac the channel box + opens the file picker at once, with no Media to reach', (tester) async {
    _phone(tester);
    final semantics = tester.ensureSemantics();
    var picks = 0;
    await tester.pumpWidget(_screen(_state(), pickFiles: () async {
      picks++;
      return null;
    }));
    await tester.pumpAndSettle();
    await tester.dragFrom(tester.getCenter(find.byType(TextField)), const Offset(-80, 0));
    await tester.pumpAndSettle();
    await tester.tap(find.byWidgetPredicate((w) => w is Glyph && w.shape == GlyphShape.plus).last);
    await tester.pumpAndSettle();
    expect(find.bySemanticsLabel('Media'), findsNothing);
    expect(picks, 1);
    semantics.dispose();
  }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

  testWidgets('the workspace menu leads with Channel, and says what waits there', (tester) async {
    _phone(tester);
    final semantics = tester.ensureSemantics();
    var opened = 0;
    await tester.pumpWidget(_menu(_state(), onChannel: () => opened++));

    expect(find.text('Channel'), findsOneWidget);
    expect(find.text('its agents coordinate here'), findsNothing);
    expect(find.text('1 needs you'), findsOneWidget);
    expect(find.byType(StatusDot), findsOneWidget, reason: 'the yellow square rides the words');
    expect(tester.widget<StatusDot>(find.byType(StatusDot)).blocked, isTrue);

    // The menu's first row, above New agent.
    final rows = tester.widgetList<MenuRow>(find.byType(MenuRow)).toList();
    expect(rows.first.name, 'Channel');
    expect(rows[1].name, 'New agent');

    await tester.tap(find.text('Channel'));
    await tester.pumpAndSettle();
    expect(opened, 1);
    semantics.dispose();
  });

  testWidgets('two holds read as one count with the yellow square', (tester) async {
    _phone(tester);
    await tester.pumpWidget(_menu(_state(onHold: 2)));

    expect(find.text('2 need you'), findsOneWidget);
    expect(find.text('1 needs you'), findsNothing);
    expect(tester.widget<StatusDot>(find.byType(StatusDot)).blocked, isTrue);
  });

  testWidgets('with nothing on hold the row counts the tasks in play, in --mu', (tester) async {
    _phone(tester);
    await tester.pumpWidget(_menu(_state(onHold: 0)));

    expect(find.text('4 tasks'), findsOneWidget);
    expect(find.text('1 needs you'), findsNothing);
    expect(find.byType(StatusDot), findsNothing, reason: 'no square without a hold');
    final label = tester.widget<Text>(find.text('4 tasks'));
    expect(label.style?.color, AtColors.mu);
  });

  testWidgets('a workspace with no board has no Channel row', (tester) async {
    _phone(tester);
    final state = _state();
    final bare = state.workspaceById('w17')!;
    await tester.pumpWidget(MaterialApp(
      theme: ThemeData(useMaterial3: false, fontFamily: AtFonts.sans),
      home: Material(
        color: AtColors.bg,
        child: WorkspaceMenu(
          state: state,
          workspace: Workspace(
            id: bare.id,
            label: bare.label,
            repo: bare.repo,
            linkedWorktree: bare.linkedWorktree,
            path: bare.path,
            panes: bare.panes,
          ),
          onClose: () {},
          onStart: (_) {},
          onCreateWorktree: (_, _, _) {},
        ),
      ),
    ));
    expect(find.text('Channel'), findsNothing);
  });

  testWidgets('the channel: its rail, the members in Home\'s rank, the log as one story', (tester) async {
    _phone(tester, height: 3000);
    final semantics = tester.ensureSemantics();
    var watched = 0;
    var left = 0;
    Pane? opened;
    await tester.pumpWidget(_screen(
      _state(),
      onWatch: () => watched++,
      onUnwatch: () => left++,
      onOpenAgent: (pane) => opened = pane,
    ));

    expect(watched, 1, reason: 'WatchChannel goes out when it opens');
    expect(find.text('// devbox [ pi ]'), findsOneWidget);
    expect(find.text('nails › channel'), findsOneWidget);

    // Home's rank: needs you, working, resting — codex 01 leads the strip.
    final tiles = tester.widgetList<AgentTile>(find.byType(AgentTile)).toList();
    expect(tiles.first.pane.id, 'w17:pZ1');
    expect(tiles.take(5).map((t) => t.pane.id).toList(),
        ['w17:pZ1', 'w17:p38', 'w17:pZ2', 'w17:p3G', 'w17:p3S']);
    // The lead keeps its 2px bar under the tile; no other tile has one.
    expect(find.byKey(const ValueKey('lead w17:p38')), findsAtLeastNWidgets(1));
    expect(find.byKey(const ValueKey('lead w17:pZ1')), findsNothing);

    // A run: hermes 01's two messages under one mark, then claude 01's
    // comment in #8.
    expect(tiles.length, 7, reason: 'five members, two marks in the log');
    expect(find.textContaining('Planned four tasks'), findsOneWidget);
    expect(find.textContaining("Codex 01 takes the migration"), findsOneWidget);
    expect(find.text('#8 '), findsOneWidget);

    // The host's own line, quiet mono.
    expect(find.text('hermes 01 started codex 01 · claude 01'), findsOneWidget);

    // Task lines end on one column, with the state and its holder.
    expect(find.text('#6'), findsOneWidget);
    expect(find.text('needs you · codex 01'), findsOneWidget);
    expect(find.text('working · claude 01'), findsOneWidget);
    expect(find.text('waiting · #8'), findsOneWidget);

    // The hold: who needs you, the question, and its two answers.
    expect(find.text('codex 01 needs you'), findsOneWidget);
    expect(find.text(' · #6'), findsOneWidget);
    expect(find.textContaining('Can you commit migrations/0042_reminder_at.sql'), findsOneWidget);
    expect(find.text('Reply'), findsOneWidget);
    expect(find.text('Resume'), findsOneWidget);
    expect(find.text('result'), findsNothing, reason: 'a task still on hold has left nothing');

    // Your message is the ink block, its mention drawn as the member's name.
    expect(find.textContaining('add a reminder email', findRichText: true), findsOneWidget);

    await tester.tap(find.byType(AgentTile).first);
    expect(opened?.id, 'w17:pZ1', reason: 'a member tile opens its terminal');

    await tester.pumpWidget(const SizedBox.shrink());
    expect(left, 1, reason: 'UnwatchChannel goes out when it leaves');
    semantics.dispose();
  });

  testWidgets('an ended worker leaves the strip, and the log says where its work went (BM)', (tester) async {
    _phone(tester);
    var state = _state(answered: true);
    state = reduce(state, ServerEvent(ServerMsg.fromJson(jsonObject('{"type":"gone","revision":4,"pane":"w17:pZ1"}'))));
    state = _more(state, '{"kind":"host","at":1795340900,"did":{"kind":"ended","lead":"w17:p38","worker":"w17:pZ1","name":"codex 01"}}');
    await tester.pumpWidget(_screen(state));
    await _atEnd(tester);

    final tiles = tester.widgetList<AgentTile>(find.byType(AgentTile)).map((tile) => tile.pane.id);
    expect(tiles, isNot(contains('w17:pZ1')), reason: 'its tile left the strip');
    final ended = find.text('codex 01 ended · hermes 01 has its work');
    expect(ended, findsOneWidget);
    expect(tester.widget<Text>(ended).style?.color, AtColors.mu);
    expect(tester.widget<Text>(ended).style?.fontFamily, tester.widget<Text>(find.text('hermes 01 started codex 01 · claude 01')).style?.fontFamily,
        reason: 'the same quiet mono line as the started one, which still names the worker that is gone');
    final done = find.text('migration 0042 · a1c9e3');
    expect(done, findsOneWidget);
    expect(tester.getTopLeft(ended).dy, greaterThan(tester.getTopLeft(done).dy), reason: 'after its done task line');
  });

  testWidgets('Next lands in the channel on the task it holds, scrolled to the ask', (tester) async {
    _phone(tester);
    final semantics = tester.ensureSemantics();
    final state = _chatty(_state());
    final foot = tester.view.physicalSize.height;

    await tester.pumpWidget(_screen(state));
    await tester.pumpAndSettle();
    expect(find.text('codex 01 needs you').hitTestable(), findsNothing,
        reason: 'a channel opened at its end leaves the ask above the screen');

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpWidget(_screen(state, focusTask: '6'));
    await tester.pumpAndSettle();
    final ask = tester.getTopLeft(find.text('codex 01 needs you')).dy;
    expect(ask, greaterThanOrEqualTo(0), reason: 'Next opens on the question it holds');
    expect(ask, lessThan(foot));
    // It lands on the ask, not the foot: the newest message waits below.
    expect(find.textContaining('queued the template run 39').hitTestable(), findsNothing);
    expect(ask, lessThan(400), reason: 'the ask sits near the top, not at the end');
    semantics.dispose();
  });

  testWidgets('Next lands on a hold far above the rows a long log builds first', (tester) async {
    _phone(tester);
    var state = _state();
    final entries = [
      for (var i = 0; i < 200; i++)
        i.isEven
            ? '{"kind":"message","id":"c$i","by":{"kind":"agent","pane":"w17:pZ2","profile":"claude"},"at":${1795340900 + i},"text":"queued the template run $i"}'
            : '{"kind":"message","id":"c$i","by":{"kind":"you"},"at":${1795340900 + i},"text":"go on $i"}',
    ].join(',');
    state = reduce(
      state,
      ServerEvent(ServerMsg.fromJson(jsonObject('{"type":"channel","channel":"nails","from":999,"entries":[$entries]}'))),
    );
    await tester.pumpWidget(_screen(state, focusTask: '6'));
    await tester.pumpAndSettle();
    final found = find.text('codex 01 needs you');
    expect(found, findsOneWidget, reason: 'the hold is built');
    final top = tester.getTopLeft(found).dy;
    expect(top, greaterThanOrEqualTo(0));
    expect(top, lessThan(tester.view.physicalSize.height / tester.view.devicePixelRatio));
  });

  testWidgets('Reply addresses the box, and sending posts in the thread, resuming it', (tester) async {
    _phone(tester);
    final semantics = tester.ensureSemantics();
    final posted = <({String text, String? thread, List<String> mentions, bool resume})>[];
    await tester.pumpWidget(_screen(
      _state(),
      onPost: (text, {thread, mentions = const [], media = const [], resume = false, terms, agrees}) {
        posted.add((text: text, thread: thread, mentions: mentions, resume: resume));
        return true;
      },
    ));

    expect(find.textContaining('reply · '), findsNothing);
    await tester.tap(find.text('Reply'));
    await tester.pumpAndSettle();
    expect(find.text('reply · #6 codex 01'), findsOneWidget);

    // A member named the way the log draws them travels as its token.
    await tester.enterText(find.byType(TextField), 'Committed as a1c9e3. @codex 01 pull main.');
    await tester.pump();
    await tester.tap(find.widgetWithText(AtButton, '↵'));
    await tester.pumpAndSettle();

    expect(posted, hasLength(1));
    expect(posted.first.thread, '6');
    expect(posted.first.resume, isTrue, reason: 'answering a hold lifts it');
    expect(posted.first.mentions, ['w17:pZ1']);
    expect(posted.first.text, 'Committed as a1c9e3. @[w17:pZ1] pull main.');
    expect(find.text('reply · #6 codex 01'), findsNothing, reason: 'the box went back to the channel');
    expect(tester.widget<TextField>(find.byType(TextField)).controller?.text, '');
    semantics.dispose();
  });

  testWidgets('a photo the keyboard pastes into the channel box joins it, and posts with the text, as in zen',
      (tester) async {
    _phone(tester);
    final semantics = tester.ensureSemantics();
    final posted = <({String text, List<Attachment> media})>[];
    await tester.pumpWidget(_screen(
      _state(),
      onPost: (text, {thread, mentions = const [], media = const [], resume = false, terms, agrees}) {
        posted.add((text: text, media: media));
        return true;
      },
    ));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), 'this one');
    final box = tester.state<EditableTextState>(find.byType(EditableText));
    await tester.runAsync(() async {
      box.insertContent(KeyboardInsertedContent(mimeType: 'image/png', uri: 'content://keyboard/1', data: _pastedPng));
      await Future<void>.delayed(const Duration(milliseconds: 50));
    });
    await tester.pumpAndSettle();
    expect(find.bySemanticsLabel('Remove photo'), findsOneWidget);

    await tester.tap(find.widgetWithText(AtButton, '↵'));
    await tester.pumpAndSettle();
    expect(posted.single.text, 'this one');
    expect(posted.single.media.single.kind, MediaKind.photo);
    expect(posted.single.media.single.ext, 'png');
    semantics.dispose();
  });

  testWidgets('a paste over 25 MB stays out of the channel box with the ink line files get', (tester) async {
    _phone(tester);
    final semantics = tester.ensureSemantics();
    await tester.pumpWidget(_screen(_state()));
    await tester.pumpAndSettle();
    final box = tester.state<EditableTextState>(find.byType(EditableText));
    await tester.runAsync(() async {
      box.insertContent(
          KeyboardInsertedContent(mimeType: 'video/mp4', uri: 'content://keyboard/2', data: Uint8List(61 * 1000000)));
      await Future<void>.delayed(const Duration(milliseconds: 50));
    });
    await tester.pumpAndSettle();
    expect(find.text('// pasted.mp4 is 61\u00a0MB · limit 25\u00a0MB'), findsOneWidget);
    expect(find.bySemanticsLabel('Remove photo'), findsNothing);
    semantics.dispose();
  });

  testWidgets('the × above the box drops the reply; the post goes to the channel', (tester) async {
    _phone(tester);
    final semantics = tester.ensureSemantics();
    final posted = <({String? thread, bool resume})>[];
    await tester.pumpWidget(_screen(
      _state(),
      onPost: (text, {thread, mentions = const [], media = const [], resume = false, terms, agrees}) {
        posted.add((thread: thread, resume: resume));
        return true;
      },
    ));
    await tester.tap(find.text('Reply'));
    await tester.pumpAndSettle();
    await tester.tap(find.bySemanticsLabel('Close the reply context'));
    await tester.pumpAndSettle();
    expect(find.textContaining('reply · '), findsNothing);

    await tester.enterText(find.byType(TextField), 'hello channel');
    await tester.pump();
    await tester.tap(find.widgetWithText(AtButton, '↵'));
    await tester.pumpAndSettle();
    expect(posted, hasLength(1));
    expect(posted.first.thread, isNull);
    expect(posted.first.resume, isFalse);
    semantics.dispose();
  });

  testWidgets('done: the answered hold keeps the question and drops its buttons', (tester) async {
    _phone(tester, height: 3000);
    final semantics = tester.ensureSemantics();
    await tester.pumpWidget(_screen(_state(answered: true, onHold: 0)));

    expect(find.text('codex 01 needs you'), findsOneWidget, reason: 'the ask stays as the record');
    expect(find.text('Reply'), findsNothing);
    expect(find.text('Resume'), findsNothing);
    // Your answer is `answered` in the ink block, and #6's line came back done.
    expect(find.textContaining('you · answered · '), findsOneWidget);
    expect(find.text('done · codex 01'), findsOneWidget);

    // What it left, under its line: the verb in the tool line's column, the
    // value beside it, after the task finished — not where it was posed.
    expect(find.text('result'), findsOneWidget);
    expect(find.text('migration 0042 · a1c9e3'), findsOneWidget);
    final answeredY = tester.getTopLeft(find.textContaining('you · answered · ')).dy;
    final doneY = tester.getTopLeft(find.text('done · codex 01')).dy;
    final resultY = tester.getTopLeft(find.text('migration 0042 · a1c9e3')).dy;
    expect(doneY, greaterThan(answeredY), reason: 'the done line comes after your reply');
    expect(resultY, greaterThan(doneY), reason: 'the result sits under its line');
    semantics.dispose();
  });

  testWidgets('a thread with no replies draws its task and nothing under it', (tester) async {
    _phone(tester, height: 3000);
    final semantics = tester.ensureSemantics();
    await tester.pumpWidget(_screen(_state(thread9: true)));

    await tester.tap(find.text('Write the reminder email template'));
    await tester.pumpAndSettle();

    expect(find.text('nails › #9'), findsOneWidget);
    expect(find.bySemanticsLabel('Write the reminder email template, working · claude 01'), findsOneWidget);
    await tester.tap(find.text('Write the reminder email template'));
    await tester.pumpAndSettle();
    expect(find.text('working · claude 01'), findsOneWidget);
    expect(find.textContaining(RegExp('no replies|nothing yet|be the first', caseSensitive: false)), findsNothing);
    expect(find.text('Job scheduled with the existing queue; writing the template now.'), findsNothing,
        reason: "another task's reply never leaks in");
    expect(find.textContaining('Planned four tasks'), findsNothing);
    expect(find.bySemanticsLabel('Reply in #9'), findsOneWidget);
    semantics.dispose();
  });

  testWidgets('a long task description folds to four lines, and the box stays on screen (decision BL)', (tester) async {
    _phone(tester, height: 3000);
    final semantics = tester.ensureSemantics();
    await tester.pumpWidget(_screen(_state(thread9: true, detail9: _longDetail)));

    await tester.tap(find.text('Write the reminder email template'));
    await tester.pumpAndSettle();
    _phone(tester);
    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull);
    final box = find.bySemanticsLabel('Reply in #9');
    expect(box, findsOneWidget);
    expect(tester.getRect(box).bottom, lessThanOrEqualTo(915));
    expect(tester.getRect(box).top, greaterThan(400), reason: 'the box keeps its place at the foot');

    // Decision CC: the head rests folded to one line; description and state line are hidden until tapped.
    final title = find.text('Write the reminder email template');
    expect(tester.widget<Text>(title).maxLines, 1);
    expect(find.text(_longDetail), findsNothing);
    expect(find.text('working · claude 01'), findsNothing);
    expect(find.textContaining('more lines'), findsNothing);
    expect(
      tester.getSemantics(find.bySemanticsLabel('Write the reminder email template, working · claude 01')),
      isSemantics(isButton: true, hasExpandedState: true, isExpanded: false),
    );
    semantics.dispose();
  });

  testWidgets('a thread head unfolds in place on tap, capped at 55%, and folds again (decision CC)', (tester) async {
    _phone(tester);
    final semantics = tester.ensureSemantics();
    await tester.pumpWidget(_screen(_state(detail8: _longDetail)));
    await tester.tap(find.text('Send the reminder 24 h before'));
    await tester.pumpAndSettle();
    final rail = tester.getRect(find.text('nails › #8'));
    final box = find.bySemanticsLabel('Reply in #8');
    final foot = tester.getRect(box).top;

    // Starts folded: one line, detail hidden.
    expect(find.text(_longDetail), findsNothing);
    final foldBtn = find.bySemanticsLabel('Send the reminder 24 h before, working · claude 01');
    expect(tester.getSemantics(foldBtn), isSemantics(isButton: true, hasExpandedState: true, isExpanded: false));

    // Tap unfolds the full description and state line in place.
    await tester.tap(foldBtn);
    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull);
    expect(find.text(_longDetail), findsOneWidget);
    expect(find.text('working · claude 01'), findsOneWidget);
    expect(tester.getSemantics(foldBtn), isSemantics(isButton: true, hasExpandedState: true, isExpanded: true));
    expect(find.byType(ShaderMask), findsNothing);

    // The head stops at 55% of the room between the rail and the box; the reply and the box keep the rest.
    final head = tester.getRect(find.ancestor(of: find.text(_longDetail), matching: find.byType(SingleChildScrollView)));
    expect(head.height, lessThanOrEqualTo((foot - rail.bottom) * 0.55 + 1));
    final reply = tester.getRect(find.text('Job scheduled with the existing queue; writing the template now.'));
    expect(reply.top, greaterThan(head.bottom));
    expect(reply.bottom, lessThan(tester.getRect(box).top));
    expect(tester.getRect(box).top, foot, reason: 'the box did not move');

    // A second tap on the title line folds it back to one line.
    await tester.tap(find.text('Send the reminder 24 h before'));
    await tester.pumpAndSettle();
    expect(find.text(_longDetail), findsNothing);
    expect(tester.getSemantics(foldBtn), isSemantics(isButton: true, hasExpandedState: true, isExpanded: false));
    semantics.dispose();
  });

  testWidgets('a task written as one long line never draws over its replies (goal #474)', (tester) async {
    _phone(tester);
    final semantics = tester.ensureSemantics();
    await tester.pumpWidget(_screen(_state(title8: _longDetail, detail8: '')));
    await tester.tap(find.textContaining('The spec goes on with').first);
    await tester.pumpAndSettle();

    // Unfold to verify the long title scrolls inside the 55% cap.
    await tester.tap(find.text(_longDetail));
    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull, reason: 'the head fits its 55% instead of overflowing');
    final rail = tester.getRect(find.text('nails › #8'));
    final box = find.bySemanticsLabel('Reply in #8');
    final foot = tester.getRect(box).top;
    final scroll = find.ancestor(of: find.text('working · claude 01'), matching: find.byType(SingleChildScrollView));
    final head = tester.getRect(scroll);
    expect(head.height, lessThanOrEqualTo((foot - rail.bottom) * 0.55 + 1));
    final inside = tester.state<ScrollableState>(find.descendant(of: scroll, matching: find.byType(Scrollable)));
    expect(inside.position.maxScrollExtent, greaterThan(0), reason: 'the rest of the title scrolls, not clipped away');
    final reply = tester.getRect(find.text('Job scheduled with the existing queue; writing the template now.'));
    expect(reply.top, greaterThanOrEqualTo(head.bottom), reason: 'the reply starts under the head, not under its text');
    expect(reply.bottom, lessThan(foot));
    semantics.dispose();
  });

  testWidgets('a short description also rests folded and unfolds whole on tap (decision CC)', (tester) async {
    _phone(tester);
    await tester.pumpWidget(_screen(_state()));
    await tester.tap(find.text('Send the reminder 24 h before'));
    await tester.pumpAndSettle();
    expect(find.text('Queues the mail from the existing job runner.'), findsNothing);
    await tester.tap(find.text('Send the reminder 24 h before'));
    await tester.pumpAndSettle();
    expect(find.text('Queues the mail from the existing job runner.'), findsOneWidget);
    expect(find.textContaining('more lines'), findsNothing);
    expect(find.byType(ShaderMask), findsNothing);
    // The head takes only what it draws: the first reply sits right under it.
    final state = tester.getRect(find.text('working · claude 01'));
    final reply = tester.getRect(find.text('Job scheduled with the existing queue; writing the template now.'));
    expect(reply.top - state.bottom, lessThan(80));
  });

  testWidgets('a task line opens its thread: the task in zen\'s title type, its replies, the box addressed to it',
      (tester) async {
    _phone(tester);
    final semantics = tester.ensureSemantics();
    final posted = <({String text, String? thread})>[];
    await tester.pumpWidget(_screen(
      _state(),
      onPost: (text, {thread, mentions = const [], media = const [], resume = false, terms, agrees}) {
        posted.add((text: text, thread: thread));
        return true;
      },
    ));

    await tester.tap(find.text('Send the reminder 24 h before'));
    await tester.pumpAndSettle();

    // The crumb ends on the task; the members are the channel's, not the thread's.
    expect(find.text('nails › #8'), findsOneWidget);
    expect(find.text('nails › channel'), findsNothing);
    // The strip is gone: the only tile left is the mark over the thread's run.
    final marks = tester.widgetList<AgentTile>(find.byType(AgentTile)).toList();
    expect(marks, hasLength(1));
    expect(marks.single.size, 32);

    // Decision CC: the head rests folded in zen's title type (22/300); tap unfolds detail and state.
    final root = tester.widget<Text>(find.text('Send the reminder 24 h before'));
    expect(root.style?.fontSize, 22);
    expect(root.style?.fontWeight, FontWeight.w300);
    expect(root.maxLines, 1);
    expect(find.textContaining('Queues the mail from the existing job runner'), findsNothing);
    await tester.tap(find.text('Send the reminder 24 h before'));
    await tester.pumpAndSettle();
    expect(find.textContaining('Queues the mail from the existing job runner'), findsOneWidget);
    expect(find.text('working · claude 01'), findsOneWidget);

    // Its replies, and nothing of the channel's own log.
    expect(find.text('Job scheduled with the existing queue; writing the template now.'),
        findsOneWidget);
    expect(find.textContaining('Planned four tasks'), findsNothing);
    expect(find.text('hermes 01 started codex 01 · claude 01'), findsNothing);

    // The box is addressed to the task and posts in it.
    expect(find.bySemanticsLabel('Reply in #8'), findsOneWidget);
    await tester.enterText(find.byType(TextField), 'the queue is fine, ship it');
    await tester.pump();
    await tester.tap(find.widgetWithText(AtButton, '↵'));
    await tester.pumpAndSettle();
    expect(posted.single.text, 'the queue is fine, ship it');
    expect(posted.single.thread, '8');

    // Back returns to the log.
    await tester.tap(find.bySemanticsLabel('Back to the channel'));
    await tester.pumpAndSettle();
    expect(find.text('nails › channel'), findsOneWidget);
    expect(find.textContaining('Planned four tasks'), findsOneWidget);
    semantics.dispose();
  });

  testWidgets('@ lists the members in the slash list, filters as you type, and travels as a token',
      (tester) async {
    _phone(tester);
    final semantics = tester.ensureSemantics();
    final posted = <({String text, List<String> mentions})>[];
    await tester.pumpWidget(_screen(
      _state(),
      onPost: (text, {thread, mentions = const [], media = const [], resume = false, terms, agrees}) {
        posted.add((text: text, mentions: mentions));
        return true;
      },
    ));

    expect(find.byType(MentionList), findsNothing);
    await tester.enterText(find.byType(TextField), '@');
    await tester.pumpAndSettle();

    // Every member, in the strip's order, under `// members`.
    expect(find.text('// members'), findsOneWidget);
    expect(_mentionRow('codex 01'), findsOneWidget);
    expect(_mentionRow('hermes 03'), findsOneWidget);
    final rows = tester.widgetList<MentionList>(find.byType(MentionList)).single.rows;
    expect(rows.map((p) => p.id).toList(),
        ['w17:pZ1', 'w17:p38', 'w17:pZ2', 'w17:p3G', 'w17:p3S']);

    // Typing narrows it to what the name holds.
    await tester.enterText(find.byType(TextField), '@cl');
    await tester.pumpAndSettle();
    expect(_mentionRow('claude 01', state: 'working'), findsOneWidget);
    expect(_mentionRow('codex 01'), findsNothing);

    // Picking leaves the member's name in the box; the post carries the token.
    await tester.tap(_mentionRow('claude 01'));
    await tester.pumpAndSettle();
    expect(tester.widget<TextField>(find.byType(TextField)).controller?.text, '@claude 01 ');
    expect(find.byType(MentionList), findsNothing, reason: 'the list goes once it is picked');

    await tester.enterText(find.byType(TextField), '@claude 01 ship it');
    await tester.pump();
    await tester.tap(find.widgetWithText(AtButton, '↵'));
    await tester.pumpAndSettle();
    expect(posted.single.text, '@[w17:pZ2] ship it');
    expect(posted.single.mentions, ['w17:pZ2']);
    semantics.dispose();
  });

  testWidgets('Enter in the channel box adds a line and sends nothing; only ↵ sends (decision BI)', (tester) async {
    _phone(tester);
    final posted = <String>[];
    await tester.pumpWidget(_screen(
      _state(),
      onPost: (text, {thread, mentions = const [], media = const [], resume = false, terms, agrees}) {
        posted.add(text);
        return true;
      },
    ));
    final box = tester.widget<EditableText>(find.byType(EditableText));
    expect(box.keyboardType, TextInputType.multiline);
    expect(box.textInputAction, TextInputAction.newline);

    await tester.tap(find.byType(TextField));
    await tester.enterText(find.byType(TextField), 'one');
    await tester.pump();
    await tester.testTextInput.receiveAction(TextInputAction.newline);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();
    expect(posted, isEmpty);
    expect(tester.widget<TextField>(find.byType(TextField)).controller?.text, startsWith('one'));

    await tester.tap(find.widgetWithText(AtButton, '↵'));
    await tester.pumpAndSettle();
    expect(posted, ['one']);
  });

  testWidgets('a hardware Enter takes the member the @ list marks and sends nothing', (tester) async {
    _phone(tester);
    final posted = <String>[];
    await tester.pumpWidget(_screen(
      _state(),
      onPost: (text, {thread, mentions = const [], media = const [], resume = false, terms, agrees}) {
        posted.add(text);
        return true;
      },
    ));
    await tester.tap(find.byType(TextField));
    await tester.enterText(find.byType(TextField), '@cl');
    await tester.pumpAndSettle();
    expect(find.byType(MentionList), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(tester.widget<TextField>(find.byType(TextField)).controller?.text, '@claude 01 ');
    expect(find.byType(MentionList), findsNothing);
    expect(posted, isEmpty);
  });

  group('↵ sweeps as zen\'s does (decisions AO, BI)', () {
    double fill(WidgetTester tester) => tester.widget<SweepClip>(find.byType(SweepClip)).part;

    testWidgets('it sweeps in when the box can send, draws back when it can\'t, and reverses mid-way', (tester) async {
      _phone(tester);
      await tester.pumpWidget(_screen(_state()));
      await tester.pumpAndSettle();
      expect(fill(tester), 0, reason: 'nothing to send: the outline alone');

      await tester.enterText(find.byType(TextField), 'a');
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 40));
      final mid = fill(tester);
      expect(mid, inExclusiveRange(0, 1), reason: 'partly painted mid-animation');
      await tester.tapAt(tester.getCenter(find.widgetWithText(AtButton, '↵')));
      await tester.pumpAndSettle();
      expect(fill(tester), 0, reason: 'the send emptied the box and the fill drew back');

      await tester.enterText(find.byType(TextField), 'a');
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 40));
      final again = fill(tester);
      await tester.enterText(find.byType(TextField), '');
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 20));
      expect(fill(tester), inExclusiveRange(0, again), reason: 'deleting turns it back from where it is');

      await tester.enterText(find.byType(TextField), 'a');
      await tester.pumpAndSettle();
      expect(fill(tester), 1);
    });

    testWidgets('reduced motion is full at once', (tester) async {
      _phone(tester);
      tester.platformDispatcher.accessibilityFeaturesTestValue = const FakeAccessibilityFeatures(disableAnimations: true);
      addTearDown(tester.platformDispatcher.clearAccessibilityFeaturesTestValue);
      await tester.pumpWidget(_screen(_state()));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), 'a');
      await tester.pump();
      expect(fill(tester), 1);
      await tester.enterText(find.byType(TextField), '');
      await tester.pump();
      expect(fill(tester), 0);
    });
  });

  testWidgets('@ offers the agents that are not members yet, never a shell, and posts them as tokens',
      (tester) async {
    _phone(tester);
    final posted = <({String text, List<String> mentions})>[];
    await tester.pumpWidget(_screen(
      _state(joiners: true),
      onPost: (text, {thread, mentions = const [], media = const [], resume = false, terms, agrees}) {
        posted.add((text: text, mentions: mentions));
        return true;
      },
    ));

    await tester.enterText(find.byType(TextField), '@');
    await tester.pumpAndSettle();

    final rows = tester.widgetList<MentionList>(find.byType(MentionList)).single.rows;
    expect(
      rows.map((p) => p.id).toList(),
      ['w17:pZ1', 'w17:p38', 'w17:pZ2', 'w17:p3G', 'w17:p3S', 'w17:p9'],
      reason: 'the members in the strip order first, then the agents that are not members',
    );
    expect(rows.any((p) => p.id == 'w17:p9S'), isFalse, reason: 'a shell is never offered');
    expect(_mentionRow('codex 02', state: 'resting'), findsOneWidget);

    await tester.enterText(find.byType(TextField), '@codex');
    await tester.pumpAndSettle();
    await tester.tap(_mentionRow('codex 02', state: 'resting'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), '@codex 02 ship it');
    await tester.pump();
    await tester.tap(find.widgetWithText(AtButton, '↵'));
    await tester.pumpAndSettle();
    expect(posted.single.text, '@[w17:p9] ship it', reason: 'a picked non-member becomes its pane token');
    expect(posted.single.mentions, ['w17:p9']);
  });

  testWidgets('a worker the lead just started lights its strip tile with an ink edge, once', (tester) async {
    _phone(tester);
    final state = _state().copyWith(joined: {'w17:pZ2': DateTime.now()});
    await tester.pumpWidget(_screen(state));
    double lightOf(String pane) => tester
        .widget<AgentTile>(find.byWidgetPredicate((w) => w is AgentTile && w.pane.id == pane && w.size == 40))
        .light;

    await tester.pump(const Duration(milliseconds: 600));
    expect(lightOf('w17:pZ2'), greaterThan(0.5), reason: 'AE holds the light from about 448 to 880 ms');
    expect(lightOf('w17:pZ1'), 0, reason: 'a member already in the fleet takes no light');
    final edge = find.descendant(
      of: find.byWidgetPredicate((w) => w is AgentTile && w.pane.id == 'w17:pZ2' && w.size == 40),
      matching: find.byWidgetPredicate(
        (w) => w is DecoratedBox && w.decoration is BoxDecoration && (w.decoration as BoxDecoration).border != null,
      ),
    );
    expect(edge, findsWidgets, reason: 'the lit tile carries its 1px ink edge');

    await tester.pump(const Duration(milliseconds: 1500));
    expect(lightOf('w17:pZ2'), 0, reason: 'it settles by about 1960 ms and does not play again');
  });

  testWidgets('ready and canceled are muted with no holder; failed wears the red dot and the board\'s reason',
      (tester) async {
    _phone(tester, height: 3000);
    final semantics = tester.ensureSemantics();
    await tester.pumpWidget(_screen(_state(taskStates: true)));

    // A ready task says `ready` — anyone may take it, so it holds no name.
    expect(find.text('ready'), findsOneWidget);
    expect(find.bySemanticsLabel('#13 Reminder copy for the mail, ready'), findsOneWidget);
    expect(find.text('waiting'), findsNothing, reason: 'only a waiting task is `waiting`');

    // A failed task says who held it, and puts the board's reason on the
    // result line's grid, under `reason`.
    expect(find.text('failed · codex 01'), findsOneWidget);
    expect(find.text('reason'), findsOneWidget);
    expect(find.text('tests failed: 3 of 41'), findsOneWidget);
    expect(tester.getTopLeft(find.text('tests failed: 3 of 41')).dy,
        greaterThan(tester.getTopLeft(find.text('failed · codex 01')).dy),
        reason: 'the reason sits under its line');

    // Its dot is the design's crimson, not the resting grey.
    Color? dotOf(String id) => tester
        .widget<StatusDot>(find.descendant(
          of: find.ancestor(of: find.text('#$id'), matching: find.byType(Pressable)),
          matching: find.byType(StatusDot),
        ))
        .color;
    expect(dotOf('14'), AtColors.stFailed);
    expect(dotOf('13'), AtColors.stIdle, reason: 'a ready task rests grey, as a waiting one does');

    // A canceled task is muted with no holder, and draws none of its result.
    expect(find.text('canceled'), findsOneWidget);
    expect(find.bySemanticsLabel('#15 Drop the old cron job, canceled'), findsOneWidget);
    expect(find.text('never ran'), findsNothing);

    // A failed thread's own head wears the same crimson (dot visible folded; state line on unfold).
    await tester.tap(find.text('Backfill reminder_at on old rows'));
    await tester.pumpAndSettle();
    expect(tester.widget<StatusDot>(find.byType(StatusDot).last).color, AtColors.stFailed);
    await tester.tap(find.text('Backfill reminder_at on old rows'));
    await tester.pumpAndSettle();
    expect(find.text('failed · codex 01'), findsOneWidget);
    expect(tester.widget<StatusDot>(find.byType(StatusDot).last).color, AtColors.stFailed);
    semantics.dispose();
  });

  testWidgets('a post on its way says sending; a refused one says why and the whole block sends it again',
      (tester) async {
    _phone(tester, height: 3000);
    final semantics = tester.ensureSemantics();
    PendingPost? retried;
    final state = _state().copyWith(mutations: Mutations.empty.add(const PendingPost(request: 41, channel: 'nails', text: 'Committed as a1c9e3.')).add(const PendingPost(
        request: 42,
        channel: 'nails',
        text: 'Pushed and released.',
        delivery: Delivery.failed,
        reason: 'board unavailable',
      )));
    await tester.pumpWidget(_screen(state, onRetryPost: (post) => retried = post));

    expect(find.text('you · still sending · tap for options'), findsOneWidget, reason: 'sent with no time known, it offers its options at once');
    expect(find.text('you · not sent · board unavailable · tap to resend'), findsOneWidget);
    expect(find.text('board unavailable'), findsNothing, reason: 'the reason rides the block\'s label');

    await tester.tap(find.text('Pushed and released.'));
    await tester.pumpAndSettle();
    expect(retried?.request, 42, reason: 'the whole block is the tap target');
    semantics.dispose();
  });

  testWidgets('a post the host may not have got reads as zen does and the whole block sends it again',
      (tester) async {
    _phone(tester, height: 3000);
    PendingPost? retried;
    final state = _state().copyWith(
      mutations: Mutations.empty.add(const PendingPost(
        request: 43,
        channel: 'nails',
        text: 'Cut the release.',
        delivery: Delivery.unconfirmed,
      )),
    );
    await tester.pumpWidget(_screen(state, onRetryPost: (post) => retried = post));

    expect(find.text('you · not confirmed · tap to resend'), findsOneWidget);
    expect(find.text('you · sending …'), findsNothing);

    await tester.tap(find.text('Cut the release.'));
    await tester.pumpAndSettle();
    expect(retried?.request, 43);
  });

  group('a post that will not finish sending (decision CF)', () {
    PendingPost sending(int at) => PendingPost(request: 41, channel: 'nails', text: 'Ship it.', at: at);

    testWidgets('says still sending at 5 s and its two rows act, as zen\'s do', (tester) async {
      _phone(tester, height: 3000);
      PendingPost? retried;
      PendingPost? deleted;
      final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      final state = _state().copyWith(mutations: Mutations.empty.add(sending(now)));
      await tester.pumpWidget(_screen(state, onRetryPost: (p) => retried = p, onDeletePost: (p) => deleted = p));

      await tester.pump(SlowSends.after + const Duration(milliseconds: 10));
      expect(find.text('you · sending …'), findsOneWidget);
      await tester.tap(find.text('Ship it.'));
      await tester.pump();
      expect(find.text('Send again'), findsNothing, reason: 'a tap before 5 s opens nothing');

      await tester.pump(SlowSends.stuckAfter - SlowSends.after);
      expect(find.text('you · still sending · tap for options'), findsOneWidget);
      expect(find.text('you · sending …'), findsNothing);

      await tester.tap(find.text('Ship it.'));
      await tester.pumpAndSettle();
      expect(find.text('Send again'), findsOneWidget);
      expect(find.text('Delete'), findsOneWidget);

      await tester.tap(find.text('Send again'));
      await tester.pumpAndSettle();
      expect(retried?.request, 41);
      expect(find.text('Send again'), findsNothing);

      await tester.tap(find.text('Ship it.'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Delete'));
      await tester.pumpAndSettle();
      expect(deleted?.request, 41);
      expect(find.text('Delete'), findsNothing);
    });

    testWidgets('the upload percent wins while media goes up', (tester) async {
      _phone(tester, height: 3000);
      final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      final photo = Attachment(
        id: 'a1',
        ext: 'jpg',
        kind: MediaKind.photo,
        size: 10,
        read: () async => Uint8List(10),
        preview: MediaPreview(bytes: Uint8List(8), width: 160, height: 120),
      );
      final post = PendingPost(request: 41, channel: 'nails', text: 'Ship it.', at: now, media: [photo]).withUploaded(0.4);
      await tester.pumpWidget(_screen(_state().copyWith(mutations: Mutations.empty.add(post))));
      await tester.pump(SlowSends.stuckAfter + const Duration(milliseconds: 10));

      expect(find.text('you · sending 40%'), findsOneWidget);
      expect(find.text('you · still sending · tap for options'), findsNothing);
    });

    testWidgets('an unconfirmed one keeps its tap to resend, and holding it opens the sheet', (tester) async {
      _phone(tester, height: 3000);
      PendingPost? retried;
      PendingPost? deleted;
      final state = _state().copyWith(
        mutations: Mutations.empty.add(const PendingPost(
          request: 43,
          channel: 'nails',
          text: 'Cut the release.',
          delivery: Delivery.unconfirmed,
        )),
      );
      await tester.pumpWidget(_screen(state, onRetryPost: (p) => retried = p, onDeletePost: (p) => deleted = p));

      await tester.tap(find.text('Cut the release.'));
      await tester.pumpAndSettle();
      expect(retried?.request, 43);
      expect(find.text('Send again'), findsNothing);

      retried = null;
      await tester.longPress(find.text('Cut the release.'));
      await tester.pumpAndSettle();
      expect(find.text('Send again'), findsOneWidget);
      await tester.tap(find.text('Delete'));
      await tester.pumpAndSettle();
      expect(deleted?.request, 43);
      expect(retried, isNull, reason: 'the long press did not also resend');
    });

    testWidgets('a screen reader gets the same two actions', (tester) async {
      _phone(tester, height: 3000);
      final semantics = tester.ensureSemantics();
      final state = _state().copyWith(
        mutations: Mutations.empty.add(const PendingPost(
          request: 44,
          channel: 'nails',
          text: 'Pushed and released.',
          delivery: Delivery.failed,
          reason: 'board unavailable',
        )),
      );
      await tester.pumpWidget(_screen(state));

      final node = tester.getSemantics(find.text('you · not sent · board unavailable · tap to resend'));
      final actions = node.getSemanticsData().customSemanticsActionIds ?? const [];
      expect(
        [for (final id in actions) CustomSemanticsAction.getAction(id)?.label],
        containsAll(['Send again', 'Delete']),
      );
      semantics.dispose();
    });
  });

  testWidgets('an author the fleet does not hold keeps the resting gutter tile and the board\'s name',
      (tester) async {
    _phone(tester, height: 3000);
    final semantics = tester.ensureSemantics();
    await tester.pumpWidget(_screen(_state(strangers: true)));

    // The board's own names, with a time, in the mono label of a run.
    final agentLabel = find.textContaining('codex-2 · ');
    final someoneLabel = find.textContaining('ada · ');
    expect(agentLabel, findsOneWidget);
    expect(someoneLabel, findsOneWidget);
    expect(find.textContaining('Ran the suite on the board'), findsOneWidget);
    expect(find.textContaining('Reviewed the template this morning'), findsOneWidget);

    // Both keep the 32px gutter, so their words start on the log's text column.
    final agentX = tester.getTopLeft(agentLabel).dx;
    expect(tester.getTopLeft(someoneLabel).dx, agentX);
    expect(tester.getTopLeft(find.textContaining('Ran the suite on the board')).dx, agentX);

    // The name starts with a harness the app knows, so its logo is drawn, muted
    // at 18 — the resting look, with no live state on the tile.
    final logo = find.byWidgetPredicate(
        (w) => w is AgentLogo && w.harness == 'codex' && w.size == 18 && w.color == AtColors.mu);
    expect(logo, findsOneWidget);
    expect(tester.getTopLeft(logo).dx, lessThan(agentX), reason: 'the tile sits in the gutter');
    expect(
      find.descendant(
        of: find.ancestor(of: agentLabel, matching: find.byType(Row)).first,
        matching: find.byType(AgentTile),
      ),
      findsNothing,
      reason: 'an author the fleet does not hold draws no agent tile',
    );

    // A name no harness claims is an empty hairline square, never a guess.
    final empty = find.byWidgetPredicate((w) =>
        w is DecoratedBox &&
        w.child == null &&
        w.decoration is BoxDecoration &&
        (w.decoration as BoxDecoration).border != null);
    expect(empty, findsOneWidget);
    expect(tester.getTopLeft(empty).dx, lessThan(tester.getTopLeft(someoneLabel).dx));
    semantics.dispose();
  });

  testWidgets('a board that did not answer keeps the log and the draft, and says so above the box',
      (tester) async {
    _phone(tester);
    final semantics = tester.ensureSemantics();
    var watches = 0;
    await tester.pumpWidget(_screen(_unavailable(_state()), onWatch: () => watches++));
    expect(watches, 1, reason: 'WatchChannel goes out when it opens');

    // The log keeps what it last showed.
    expect(find.textContaining('Planned four tasks'), findsOneWidget);
    expect(find.text('needs you · codex 01'), findsOneWidget);

    // One mono line above the box, holding the host's reason as it sent it.
    final line = find.text('board unavailable · connection refused');
    expect(line, findsOneWidget);
    expect(find.text('connection refused'), findsNothing, reason: 'the reason rides the one line');
    expect(tester.renderObject<RenderParagraph>(line).didExceedMaxLines, isFalse,
        reason: 'the whole line reads at 412; Retry now does not take half the row');
    expect(tester.getTopLeft(line).dy, lessThan(tester.getTopLeft(find.byType(TextField)).dy),
        reason: 'it sits above the box, where zen draws its reconnecting line');
    expect(find.descendant(of: find.byType(CustomScrollView), matching: find.text('board unavailable · connection refused')),
        findsNothing,
        reason: 'the line is not part of the log');

    // The rail's dot goes hollow: the board's state is only last known.
    expect(tester.widget<StatusDot>(find.byType(StatusDot).first).hollow, isTrue);

    // The box keeps its draft, stays editable, and ↵ stays grey.
    await tester.enterText(find.byType(TextField), 'Committed as a1c9e3.');
    await tester.pump();
    expect(tester.widget<TextField>(find.byType(TextField)).controller?.text, 'Committed as a1c9e3.');
    expect(tester.widget<AtButton>(find.widgetWithText(AtButton, '↵')).onPressed, isNull);

    // Retry now asks the host to watch the channel again.
    await tester.tap(find.widgetWithText(AtButton, 'Retry'));
    await tester.pumpAndSettle();
    expect(watches, 2);
    semantics.dispose();
  });

  testWidgets('a board that never spoke leaves the log empty, with no line of its own', (tester) async {
    _phone(tester);
    final semantics = tester.ensureSemantics();
    await tester.pumpWidget(_screen(_unavailable(_state(log: false))));

    expect(find.text('board unavailable · connection refused'), findsOneWidget);
    expect(
      find.descendant(of: find.byType(CustomScrollView), matching: find.byType(Text)),
      findsNothing,
      reason: 'nothing ever arrived, so the log says nothing — no line, no spinner',
    );
    semantics.dispose();
  });


  group('the channel behaves as zen does (decision BI)', () {
    testWidgets('a log that arrives after the screen opened lands at its end', (tester) async {
      _phone(tester);
      await tester.pumpWidget(_screen(_state(log: false)));
      await tester.pumpWidget(_screen(_chatty(_state())));
      await tester.pumpAndSettle();
      final newest = tester.getTopLeft(find.textContaining('queued the template run 39')).dy;
      expect(newest, greaterThan(0));
      expect(newest, lessThan(tester.getTopLeft(find.byType(TextField)).dy), reason: 'the newest message is in view');
    });

    testWidgets('at the end a new message is followed; scrolled up it waits under new below', (tester) async {
      _phone(tester);
      var state = _chatty(_state());
      await tester.pumpWidget(_screen(state));
      await tester.pumpAndSettle();
      await _atEnd(tester);
      final box = tester.getTopLeft(find.byType(TextField)).dy;

      state = _more(state, _said('c40', 'first new line'));
      await tester.pumpWidget(_screen(state));
      await tester.pumpAndSettle();
      expect(tester.getTopLeft(find.text('first new line')).dy, lessThan(box), reason: 'zen follows at the end');
      expect(find.text('new below ↓'), findsNothing);

      await tester.fling(find.textContaining('queued the template run 38'), const Offset(0, 600), 2000);
      await tester.pumpAndSettle();
      state = _more(state, _said('c41', 'second new line', at: 1795341001));
      await tester.pumpWidget(_screen(state));
      await tester.pumpAndSettle();
      expect(find.text('new below ↓'), findsOneWidget, reason: 'scrolled up, the log stays put and says so');
      expect(tester.getTopLeft(find.text('second new line')).dy, greaterThan(box));

      await tester.tap(find.text('new below ↓'));
      await tester.pumpAndSettle();
      expect(tester.getTopLeft(find.text('second new line')).dy, lessThan(box));
      expect(find.text('new below ↓'), findsNothing);
    });

    testWidgets('a post reads as sent at once, says sending only after 2 s, and does not ink again (decision 75)',
        (tester) async {
      _phone(tester);
      var state = _state();
      await tester.pumpWidget(_screen(state));
      await tester.pumpAndSettle();
      final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      state = state.copyWith(mutations: Mutations.empty.add(PendingPost(request: 41, channel: 'nails', text: 'Ship it.', at: now)));
      await tester.pumpWidget(_screen(state));
      await tester.pump(AtMotion.tEnter * 0.2);
      final wipe = find.byWidgetPredicate((w) => w is ClipRect && w.clipper is InkWipe);
      expect(wipe, findsOneWidget, reason: 'ink sweeps at tap');
      await tester.pumpAndSettle();
      final block = find.widgetWithText(YouBlock, 'Ship it.');
      expect(tester.widget<YouBlock>(block).outlined, isFalse);
      expect(find.text('you · sending …'), findsNothing);

      await tester.pump(SlowSends.after + const Duration(milliseconds: 10));
      expect(find.text('you · sending …'), findsOneWidget, reason: 'the host has not shown it after 2 s');
      expect(tester.widget<YouBlock>(block).outlined, isFalse);

      // The host's order: Posted names the board's id, then the log brings it.
      state = reduce(state, ServerEvent(ServerMsg.fromJson(jsonObject('{"type":"posted","request":41,"id":"50"}'))));
      await tester.pumpWidget(_screen(state));
      await tester.pumpAndSettle();
      expect(find.text('you · sending …'), findsOneWidget, reason: 'it waits until the log has it');

      state = _more(state, '{"kind":"message","id":"50","by":{"kind":"you"},"at":1795341000,"text":"Ship it."}');
      await tester.pumpWidget(_screen(state));
      await tester.pump();
      expect(wipe, findsNothing, reason: 'it already reads as sent');
      await tester.pumpAndSettle();
      expect(find.text('you · sending …'), findsNothing);
      expect(tester.widget<YouBlock>(block).outlined, isFalse);
    });

    testWidgets('a failed post is outlined with its retry, as before (decision 75)', (tester) async {
      _phone(tester);
      final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      final state = _state().copyWith(
          mutations: Mutations.empty.add(PendingPost(request: 41, channel: 'nails', text: 'Ship it.', at: now).failed('no link')));
      await tester.pumpWidget(_screen(state));
      await tester.pumpAndSettle();
      expect(tester.widget<YouBlock>(find.widgetWithText(YouBlock, 'you · not sent · no link · tap to resend')).outlined, isTrue);
    });

    testWidgets('a thread does not inherit the channel\'s new below, and Back finds the channel where it was',
        (tester) async {
      _phone(tester);
      var state = _chatty(_state());
      for (var i = 0; i < 30; i++) {
        state = _more(state,
            '{"kind":"message","id":"t$i","by":{"kind":"agent","pane":"w17:pZ2","profile":"claude"},"at":${1795341100 + i},"thread":"8","text":"thread line $i"}');
      }
      await tester.pumpWidget(_screen(state));
      await tester.pumpAndSettle();

      // The thread, left scrolled up.
      await _reveal(tester, find.text('Send the reminder 24 h before'));
      await tester.tap(find.text('Send the reminder 24 h before'));
      await tester.pumpAndSettle();
      await _atEnd(tester);
      await tester.fling(find.text('thread line 28'), const Offset(0, 500), 2000);
      await tester.pumpAndSettle();
      await tester.tap(find.bySemanticsLabel('Back to the channel'));
      await tester.pumpAndSettle();

      // The channel, scrolled up when a message lands.
      await _atEnd(tester);
      await tester.fling(find.text('thread line 28'), const Offset(0, 600), 2000);
      await tester.pumpAndSettle();
      state = _more(state, _said('c40', 'one more line'));
      await tester.pumpWidget(_screen(state));
      await tester.pumpAndSettle();
      expect(find.text('new below ↓'), findsOneWidget);
      await _reveal(tester, find.text('Send the reminder 24 h before'));
      expect(find.text('new below ↓'), findsOneWidget);
      final at = _offset(tester);

      await tester.tap(find.text('Send the reminder 24 h before'));
      await tester.pumpAndSettle();
      expect(find.text('nails › #8'), findsOneWidget);
      expect(find.text('new below ↓'), findsNothing, reason: 'the thread has nothing unseen below');

      await tester.tap(find.bySemanticsLabel('Back to the channel'));
      await tester.pumpAndSettle();
      expect(_offset(tester), closeTo(at, 1), reason: 'the channel reopens where it was left');
    });

    testWidgets('a line coming above the box keeps the box itself, and what you were typing', (tester) async {
      _phone(tester);
      await tester.pumpWidget(_screen(_state()));
      await tester.enterText(find.byType(TextField), 'half a thought');
      final box = tester.element(find.byType(TextField));

      await tester.pumpWidget(_screen(_state(connection: Connection.reconnecting)));
      expect(find.text('reconnecting …'), findsOneWidget);
      expect(tester.element(find.byType(TextField)), same(box), reason: 'the same box, so the keyboard keeps its word');
      expect(tester.widget<TextField>(find.byType(TextField)).controller?.text, 'half a thought');
    });

    testWidgets('a post with a file shows it in its outlined block, and how much has gone', (tester) async {
      _phone(tester, height: 3000);
      final file = fileAttachment(name: 'crash.log', bytes: Uint8List.fromList(utf8.encode('boom\n')));
      await tester.pumpWidget(_screen(_state().copyWith(mutations: Mutations.empty.add(PendingPost(request: 41, channel: 'nails', text: '', media: [file], uploaded: 0.5)))));
      expect(find.text('you · sending 50%'), findsOneWidget);
      expect(find.descendant(of: find.byType(YouBlock), matching: find.byType(MessageMedia)), findsOneWidget);
    });

    testWidgets('Back in a thread goes to the channel, as the rail does', (tester) async {
      _phone(tester);
      await tester.pumpWidget(_screen(_state()));
      await tester.tap(find.text('Send the reminder 24 h before'));
      await tester.pumpAndSettle();
      expect(find.text('nails › #8'), findsOneWidget);

      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(find.text('nails › channel'), findsOneWidget);
    });

    testWidgets('while devbox is away the connection line sits above the box', (tester) async {
      _phone(tester);
      await tester.pumpWidget(_screen(_state(connection: Connection.reconnecting)));
      final line = find.text('reconnecting …');
      expect(line, findsOneWidget);
      expect(tester.getTopLeft(line).dy, lessThan(tester.getTopLeft(find.byType(TextField)).dy));

      await tester.pumpWidget(_screen(_state()));
      expect(find.text('connected'), findsOneWidget, reason: 'decision AN: connected stays a moment');
      await tester.pump(const Duration(seconds: 2));
      expect(find.text('connected'), findsNothing);
    });

    testWidgets('an agent\'s markdown is drawn, not its marks, and its text can be selected', (tester) async {
      _phone(tester);
      await tester.pumpWidget(_screen(_more(_state(), _said('c1', 'Merged **#134** as `63e4577`.'))));
      await tester.pumpAndSettle();
      expect(find.textContaining('**'), findsNothing);
      expect(find.textContaining('`'), findsNothing);
      expect(find.byType(SelectionArea), findsOneWidget);
    });

    testWidgets('the channel reopens where it was left', (tester) async {
      _phone(tester);
      final state = _chatty(_state());
      await tester.pumpWidget(_screen(state));
      await tester.pumpAndSettle();
      await _atEnd(tester);
      final end = _offset(tester);
      await tester.fling(find.textContaining('queued the template run 38'), const Offset(0, 500), 2000);
      await tester.pumpAndSettle();
      final at = _offset(tester);
      expect(at, lessThan(end - 100), reason: 'scrolled well up from the end');

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpWidget(_screen(state));
      await tester.pumpAndSettle();
      expect(_offset(tester), closeTo(at, 1));
    });
  });

  group('motion for what you did (decision BS)', () {
    double heightOf(WidgetTester tester, String key) => tester.getSize(find.byKey(ValueKey(key))).height;

    testWidgets('answering the hold folds Resume and Reply shut over --t-close, the words first', (tester) async {
      _phone(tester);
      await tester.pumpWidget(_screen(_state()));
      await tester.pumpAndSettle();
      final open = heightOf(tester, 'hold-acts-6');
      expect(open, greaterThan(40));

      await tester.pumpWidget(_screen(_state(answered: true, onHold: 0)));
      await tester.pump();
      await tester.pump(AtMotion.tClose ~/ 2);
      final half = heightOf(tester, 'hold-acts-6');
      expect(find.text('Reply'), findsOneWidget, reason: 'still folding');
      expect(half, lessThan(open));
      expect(half, greaterThan(0));
      await tester.pumpAndSettle();
      expect(find.text('Reply'), findsNothing);
      expect(find.text('Resume'), findsNothing);
      expect(find.text('codex 01 needs you'), findsOneWidget, reason: 'the question stays as the record');
    });

    testWidgets('reduced motion answers the hold at once', (tester) async {
      _phone(tester);
      tester.platformDispatcher.accessibilityFeaturesTestValue = const FakeAccessibilityFeatures(disableAnimations: true);
      addTearDown(tester.platformDispatcher.clearAccessibilityFeaturesTestValue);
      await tester.pumpWidget(_screen(_state()));
      await tester.pumpAndSettle();
      await tester.pumpWidget(_screen(_state(answered: true, onHold: 0)));
      await tester.pump();
      expect(find.text('Reply'), findsNothing);
    });

    testWidgets('a hold the board brings lands without motion', (tester) async {
      _phone(tester);
      await tester.pumpWidget(_screen(_state(answered: true, onHold: 0)));
      await tester.pumpAndSettle();
      await tester.pumpWidget(_screen(_state()));
      await tester.pump();
      expect(find.text('Reply'), findsOneWidget);
      expect(heightOf(tester, 'hold-acts-6'), greaterThan(40), reason: 'already open on the first frame');
    });

    testWidgets('the reply line grows in, and folds shut on ×', (tester) async {
      _phone(tester);
      await tester.pumpWidget(_screen(_state()));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Reply'));
      await tester.pump();
      await tester.pump(AtMotion.tEnter ~/ 2);
      final grown = heightOf(tester, 'reply');
      expect(grown, greaterThan(0));
      expect(grown, lessThan(AtSizes.hit));
      await tester.pumpAndSettle();
      expect(heightOf(tester, 'reply'), AtSizes.hit);

      await tester.tap(find.bySemanticsLabel('Close the reply context'));
      await tester.pump();
      await tester.pump(AtMotion.tClose ~/ 2);
      final folding = heightOf(tester, 'reply');
      expect(folding, lessThan(AtSizes.hit));
      expect(folding, greaterThan(0));
      await tester.pumpAndSettle();
      expect(find.textContaining('reply · '), findsNothing);
      expect(heightOf(tester, 'reply'), 0);
    });

    testWidgets('board unavailable folds shut once the board answers, and lands without growing', (tester) async {
      _phone(tester);
      await tester.pumpWidget(_screen(_state()));
      await tester.pumpAndSettle();
      await tester.pumpWidget(_screen(_unavailable(_state())));
      await tester.pump();
      expect(heightOf(tester, 'board'), greaterThan(40), reason: 'drawn whole at once');

      await tester.pumpWidget(_screen(_state()));
      await tester.pump();
      await tester.pump(AtMotion.tClose ~/ 2);
      final folding = heightOf(tester, 'board');
      expect(folding, greaterThan(0));
      expect(folding, lessThan(AtSizes.hit + 6));
      await tester.pumpAndSettle();
      expect(find.textContaining('board unavailable'), findsNothing);
    });

    testWidgets('the @ list rises 4px over --t-fade as it opens and goes at once', (tester) async {
      _phone(tester);
      await tester.pumpWidget(_screen(_state()));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), '@');
      await tester.pump();
      final panel = find.byType(MentionList);
      await tester.pumpAndSettle();
      final rest = tester.getTopLeft(panel).dy;

      await tester.enterText(find.byType(TextField), '');
      await tester.pump();
      expect(find.byType(MentionList), findsNothing, reason: 'it closes with what you typed');

      await tester.enterText(find.byType(TextField), '@');
      await tester.pump();
      expect(tester.getTopLeft(panel).dy - rest, closeTo(4, 0.01));
      final opacity = tester.widget<Opacity>(find.ancestor(of: panel, matching: find.byType(Opacity)).first);
      expect(opacity.opacity, 0);
      await tester.pump(AtMotion.tFade ~/ 2);
      expect(tester.getTopLeft(panel).dy - rest, inExclusiveRange(0, 4));
      await tester.pumpAndSettle();
      expect(tester.getTopLeft(panel).dy, rest);
    });

    testWidgets('new below ↓ rises 8px in and goes back down the way it came', (tester) async {
      _phone(tester);
      var state = _chatty(_state());
      await tester.pumpWidget(_screen(state));
      await tester.pumpAndSettle();
      await _atEnd(tester);
      await tester.fling(find.textContaining('queued the template run 38'), const Offset(0, 600), 2000);
      await tester.pumpAndSettle();
      state = _more(state, _said('c41', 'second new line', at: 1795341001));
      await tester.pumpWidget(_screen(state));
      await tester.pump();
      await tester.pump();
      final pill = find.text('new below ↓');
      expect(pill, findsOneWidget);
      final shown = tester.widgetList<Transform>(find.ancestor(of: pill, matching: find.byType(Transform)));
      await tester.pump(AtMotion.tEnter ~/ 4);
      final rising = tester.getTopLeft(pill).dy;
      await tester.pumpAndSettle();
      final rest = tester.getTopLeft(pill).dy;
      expect(rising, greaterThan(rest), reason: 'still below its place on the way up');
      expect(rising - rest, lessThan(8));
      expect(shown, isNotEmpty);

      await tester.tap(pill);
      await tester.pump();
      await tester.pump(AtMotion.tExit ~/ 2);
      expect(find.text('new below ↓'), findsOneWidget, reason: 'it leaves the way it came');
      expect(tester.getTopLeft(find.text('new below ↓')).dy, greaterThan(rest));
      await tester.pumpAndSettle();
      expect(find.text('new below ↓'), findsNothing);
    });
  });
}

/// A phone that cannot dictate: the tray's mic is there, the note says why.
final class VoiceInputFake implements VoiceInput {
  @override
  Future<VoiceRefusal?> start() async => VoiceRefusal.noModel;

  @override
  double get level => 0;

  @override
  Future<String> finish() async => '';

  @override
  Future<void> cancel() async {}
}
