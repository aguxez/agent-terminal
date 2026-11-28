import 'dart:convert';

import 'package:agent_terminal/design/style.dart';
import 'package:agent_terminal/design/tokens.dart';
import 'package:agent_terminal/proto/json.dart';
import 'package:agent_terminal/proto/messages.dart';
import 'package:agent_terminal/screens/channel.dart';
import 'package:agent_terminal/state/app_state.dart';
import 'package:agent_terminal/state/derive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

const _welcome =
    r'{"type":"welcome","proto":1,"host":"devbox","session":"pi","mirror_argv":["redil","mirror","{pane}"]}';
const _fleet =
    '{"type":"fleet","revision":3,"workspaces":[{"id":"w17","label":"nails","repo":"nails",'
    '"linked_worktree":false,"path":"/home/aguxez/workspace/nails","panes":[],'
    '"channel":{"id":"nails","on_hold":0,"in_play":0}}]}';

const _first =
    'Move the booking reminders from the nightly job to a queue so that a late run never sends one twice to the same client of ours.';
const _rest =
    'The queue must keep the order of bookings, retry a failed send three times with a growing pause, and write each '
    'attempt to the audit table. Add a dashboard tile for the backlog. Keep the old job behind a flag until the queue has '
    'run clean for a week, then delete it together with its cron entry and its alerts.';
const _spec = '$_first $_rest';

AppState _state(String text) {
  var state = reduce(
    const AppState(),
    ServerEvent(ServerMsg.fromJson(jsonObject(_welcome))),
  );
  state = reduce(state, ServerEvent(ServerMsg.fromJson(jsonObject(_fleet))));
  final entry = jsonEncode({
    'type': 'channel',
    'channel': 'nails',
    'from': 0,
    'entries': [
      {
        'kind': 'goal',
        'id': '30',
        'by': {'kind': 'you'},
        'at': 1795340000,
        'text': text,
        'state': 'working',
        'tasks': 0,
      },
    ],
  });
  state = reduce(state, ServerEvent(ServerMsg.fromJson(jsonObject(entry))));
  return reduce(state, const ConnectionEvent(Connection.live));
}

void main() {
  group('titleAndDetail mirrors the host (decision 57)', () {
    test('a spec on one line takes its first sentence as the title', () {
      const spec =
          "Goal #452 step 2/2: make one edit of our source clip, following the spec posted in the "
          "research task's thread (read it first). Source: board attachment NI58EK20, already at "
          "/tmp/g452/source.mp4. Draw an iOS-style switch, e.g. grey to green.";
      final (title, detail) = titleAndDetail(spec);
      expect(
        title,
        "Goal #452 step 2/2: make one edit of our source clip, following the spec posted in the research "
        "task's thread (read it first).",
      );
      expect(detail, startsWith('Source: board attachment NI58EK20'));
      expect(detail, endsWith('grey to green.'));
    });

    test('a following line joins after the rest of the first', () {
      final (title, detail) = titleAndDetail('$_spec\nRules: no push.');
      expect(title, _first);
      expect(detail, endsWith('its alerts.\nRules: no push.'));
    });

    test('a short line stays whole, with its further lines as the detail', () {
      expect(titleAndDetail('Fix the head. It overlaps.'), (
        'Fix the head. It overlaps.',
        '',
      ));
      expect(titleAndDetail('Reminders\nSend them early.'), (
        'Reminders',
        'Send them early.',
      ));
    });

    test('a stop before a lowercase word is no sentence end', () {
      const line =
          "Draw an iOS-style switch in the media sheet's controls row, e.g. grey to green, with the "
          'thumb sliding across. Then wire it to the setting.';
      final (title, detail) = titleAndDetail(line);
      expect(title, endsWith('with the thumb sliding across.'));
      expect(detail, 'Then wire it to the setting.');
    });

    test('a long line with no sentence end stays the title', () {
      final unbroken = 'word ' * 40;
      expect(titleAndDetail(unbroken), (unbroken.trim(), ''));
    });
  });

  testWidgets(
    'a goal dictated as one long line heads its thread in body type, its detail folded',
    (tester) async {
      tester.view.physicalSize = const Size(412, 915);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final state = _state(_spec);
      await tester.pumpWidget(
        MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: ThemeData(fontFamily: AtFonts.sans, useMaterial3: false),
          home: Material(
            color: AtColors.bg,
            child: ChannelScreen(
              state: state,
              workspaceId: 'w17',
              onBack: () {},
              onOpenAgent: (_) {},
              onWatch: () {},
              onUnwatch: () {},
              onPost: (
                _, {
                thread,
                mentions = const [],
                media = const [],
                resume = false,
                terms,
                agrees,
              }) => true,
              onResume: (_) => true,
              onRetryPost: (_) {},
              onDeletePost: (_) {},
              onRetry: () {},
              pickFiles: () async => null,
              pickMedia: (_, _) async => null,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.bySemanticsLabel(RegExp('^goal 30')));
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      // Decision CC: the head rests folded to one line in body type; tap unfolds full detail.
      final title = tester.widget<Text>(find.text(_first));
      expect(title.style?.fontSize, AtText.body.fontSize);
      expect(title.style?.fontSize, isNot(AtText.title.fontSize));
      expect(title.maxLines, 1);
      expect(find.text(_rest), findsNothing);

      await tester.tap(find.text(_first));
      await tester.pumpAndSettle();
      final openTitle = tester.widget<Text>(find.text(_first));
      expect(openTitle.style?.fontSize, AtText.body.fontSize);
      expect(openTitle.maxLines, isNull);
      expect(find.text(_rest), findsOneWidget);
      expect(find.textContaining(RegExp(r'^\+ \d+ more lines$')), findsNothing);
    },
  );
}
