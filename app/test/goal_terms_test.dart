import 'package:agent_terminal/design/tokens.dart';
import 'package:agent_terminal/proto/json.dart';
import 'package:agent_terminal/proto/messages.dart';
import 'package:agent_terminal/screens/channel.dart';
import 'package:agent_terminal/screens/terms_line.dart';
import 'package:agent_terminal/state/app_state.dart';
import 'package:agent_terminal/state/goal_terms.dart';
import 'package:agent_terminal/state/settings.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

const _welcome =
    r'{"type":"welcome","proto":1,"host":"devbox","session":"pi","mirror_argv":["redil","mirror","{pane}"]}';

const _fleet = '{"type":"fleet","revision":3,"workspaces":[{"id":"w17","label":"nails","repo":"nails",'
    '"linked_worktree":false,"path":"/home/aguxez/workspace/nails-development","panes":['
    '{"id":"w17:p3G","tab":1,"kind":{"kind":"agent","harness":{"name":"hermes"},"status":"working",'
    '"completion_seq":1,"state_change_seq":1},"title":"","size":{"cols":120,"rows":40},"seen":false,"member":{"lead":true}}'
    '],"channel":{"id":"nails","on_hold":0,"in_play":1}}]}';

String _goal(String id, String text, {String? terms}) =>
    '{"kind":"goal","id":"$id","by":{"kind":"you"},"at":1795340120,"text":"$text","state":"working",'
    '"lead":{"kind":"agent","pane":"w17:p3G","profile":"hermes-2"},"tasks":0${terms == null ? '' : ',"terms":$terms'}}';

AppState _state(List<String> entries) {
  var state = reduce(const AppState(), ServerEvent(ServerMsg.fromJson(jsonObject(_welcome))));
  state = reduce(state, ServerEvent(ServerMsg.fromJson(jsonObject(_fleet))));
  state = reduce(state, ServerEvent(ServerMsg.fromJson(jsonObject(
      '{"type":"channel","channel":"nails","from":0,"entries":[${entries.join(',')}]}'))));
  return reduce(state, const ConnectionEvent(Connection.live));
}

void _phone(WidgetTester tester) {
  tester.view.physicalSize = const Size(412, 915);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
}

Widget _screen(
  AppState state, {
  ChannelPost? onPost,
  TermsChoice terms = const TermsChoice(),
  ValueChanged<TermsChoice>? onTerms,
}) =>
    MaterialApp(
      theme: ThemeData(useMaterial3: false, fontFamily: AtFonts.sans),
      home: Material(
        color: AtColors.bg,
        child: ChannelScreen(
          state: state,
          workspaceId: 'w17',
          onBack: () {},
          onOpenAgent: (_) {},
          onWatch: () {},
          onUnwatch: () {},
          onPost: onPost ?? (_, {thread, mentions = const [], media = const [], resume = false, terms, agrees}) => true,
          onResume: (_) => true,
          onRetryPost: (_) {},
          onDeletePost: (_) {},
          onRetry: () {},
          pickFiles: () async => null,
          pickMedia: (_, _) async => null,
          terms: terms,
          onTerms: onTerms,
        ),
      ),
    );

Widget _line(TermsChoice choice, ValueChanged<TermsChoice> onChanged) => MaterialApp(
      home: Material(
        child: Align(
          alignment: Alignment.bottomCenter,
          child: TermsLine(choice: choice, onChanged: onChanged, now: DateTime(2026, 11, 26, 10, 12)),
        ),
      ),
    );

void main() {
  final now = DateTime(2026, 11, 26, 10, 12);

  group('the terms as words', () {
    test('the default reads as the design says it', () {
      const choice = TermsChoice();
      expect([for (final group in TermGroup.values) termOption(choice, group, now).phrase],
          ['open a PR for me to review', 'stay on the branch', "I'll look at 11:12", 'and ask me at 11:12']);
    });

    test('no rush makes the hard line ask only once it is stuck', () {
      final choice = const TermsChoice().withValue(TermGroup.back, '');
      expect(choice.backMinutes, isNull);
      expect(termOption(choice, TermGroup.ask, now).phrase, "and ask me only when it's stuck");
      expect(choice.at(now).back, isNull);
    });

    test('the check-back is sent as a time, remembered as how far ahead', () {
      final choice = const TermsChoice().withValue(TermGroup.back, '30');
      final terms = choice.at(now);
      expect(terms.back, now.add(const Duration(minutes: 30)).millisecondsSinceEpoch ~/ 1000);
      expect(TermsChoice.fromJson(choice.toJson()), choice);
      expect(TermsChoice.fromJson(const TermsChoice().withValue(TermGroup.back, '').toJson()).backMinutes, isNull);
      expect(TermsChoice.fromJson(const {}), const TermsChoice(), reason: 'nothing kept is the default');
    });

    test('the caption is the short words, the time as a clock', () {
      final terms = const TermsChoice().at(now);
      expect(termsCaption(terms), 'PR for my review · on the branch · back 11:12 · asks at 11:12');
      expect(termsCaption(const GoalTerms(done: DoneMeans.merge, access: Access.full, ask: AskWhen.rightAway)),
          'merge when green · full, hard lines · no rush · asks right away');
    });

    test('stay on the branch also stops off its branch', () {
      expect(hardLinesFor(Access.branch).first, 'anything off its branch');
      expect(hardLinesFor(Access.full), hardLines);
    });

    test('each workspace remembers its own', () {
      const report = TermsChoice(done: DoneMeans.report);
      final settings = const Settings().copyWith(goalTerms: {'nails': report});
      final read = Settings.fromJson(settings.toJson());
      expect(read.termsFor('nails'), report);
      expect(read.termsFor('acme'), const TermsChoice());
    });
  });

  group('the sentence above the box', () {
    testWidgets('shows with a draft at the top level, and goes when it is cleared', (tester) async {
      _phone(tester);
      await tester.pumpWidget(_screen(_state([_goal('23', 'Ship it.')])));
      await tester.pumpAndSettle();
      expect(find.byType(TermsLine), findsNothing);
      await tester.enterText(find.byType(TextField), 'Let customers cancel a booking.');
      await tester.pumpAndSettle();
      expect(find.byType(TermsLine), findsOneWidget);
      expect(find.text('open a PR for me to review'), findsOneWidget);
      await tester.enterText(find.byType(TextField), '');
      await tester.pumpAndSettle();
      expect(find.byType(TermsLine), findsNothing);
    });

    testWidgets("a goal's thread has none: a reply is not a goal", (tester) async {
      _phone(tester);
      final semantics = tester.ensureSemantics();
      await tester.pumpWidget(_screen(_state([_goal('23', 'Ship it.')])));
      await tester.pumpAndSettle();
      await tester.tap(find.bySemanticsLabel(RegExp(r'^goal 23,')));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), 'and the tests');
      await tester.pumpAndSettle();
      expect(find.byType(TermsLine), findsNothing);
      semantics.dispose();
    });

    testWidgets('a phrase changes in place from its card', (tester) async {
      var choice = const TermsChoice();
      await tester.pumpWidget(_line(choice, (next) => choice = next));
      await tester.tap(find.text('open a PR for me to review'));
      await tester.pumpAndSettle();
      expect(find.text('// done means'), findsOneWidget);
      expect(find.text('nothing merges until you do'), findsOneWidget);
      await tester.tap(find.text('just report back'));
      await tester.pumpAndSettle();
      expect(choice.done, DoneMeans.report);
      expect(find.text('// done means'), findsNothing);
    });

    testWidgets('a tap outside the card leaves the terms as they were', (tester) async {
      var changed = false;
      await tester.pumpWidget(_line(const TermsChoice(), (_) => changed = true));
      await tester.tap(find.text('stay on the branch'));
      await tester.pumpAndSettle();
      expect(find.textContaining('always a stop: anything off its branch'), findsOneWidget);
      await tester.tapAt(const Offset(5, 5));
      await tester.pumpAndSettle();
      expect(find.text('// access · the agents ask only past it'), findsNothing);
      expect(changed, isFalse);
    });

    testWidgets('the check-back moves the hard line\'s time with it', (tester) async {
      var choice = const TermsChoice();
      await tester.pumpWidget(_line(choice, (next) => choice = next));
      await tester.tap(find.text("I'll look at 11:12"));
      await tester.pumpAndSettle();
      await tester.tap(find.text("I'll look at 12:12"));
      await tester.pumpAndSettle();
      expect(choice.backMinutes, 120);
      await tester.pumpWidget(_line(choice, (next) => choice = next));
      await tester.pumpAndSettle();
      expect(find.text('and ask me at 12:12'), findsOneWidget);
    });

    testWidgets('holding the access phrase shows what always stops, until the finger lifts', (tester) async {
      var opened = false;
      await tester.pumpWidget(_line(const TermsChoice(), (_) => opened = true));
      final hold = await tester.startGesture(tester.getCenter(find.text('stay on the branch')));
      await tester.pump(AtMotion.tHold + const Duration(milliseconds: 20));
      expect(find.text('// always a stop'), findsOneWidget);
      expect(find.textContaining('production or secrets', findRichText: true), findsOneWidget);
      await hold.up();
      await tester.pumpAndSettle();
      expect(find.text('// always a stop'), findsNothing);
      expect(find.text('// access · the agents ask only past it'), findsNothing, reason: 'a hold is not a tap');
      expect(opened, isFalse);
    });

    testWidgets('a goal is sent with its terms, a reply without', (tester) async {
      _phone(tester);
      GoalTerms? sent;
      String? replied;
      await tester.pumpWidget(_screen(
        _state([_goal('23', 'Ship it.')]),
        terms: const TermsChoice(done: DoneMeans.draft),
        onPost: (_, {thread, mentions = const [], media = const [], resume = false, terms, agrees}) {
          sent = terms;
          replied = thread;
          return true;
        },
      ));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), 'Let customers cancel a booking.');
      await tester.pumpAndSettle();
      await tester.tap(find.text('↵'));
      await tester.pumpAndSettle();
      expect(replied, isNull);
      expect(sent?.done, DoneMeans.draft);
      expect(sent?.access, Access.branch);
      expect(sent?.back, isNotNull);
    });
  });

  group('the caption', () {
    testWidgets("under a goal's message, from the terms it was sent with", (tester) async {
      _phone(tester);
      const terms = '{"done":"pr","access":"branch","ask":"at_back"}';
      await tester.pumpWidget(_screen(_state([_goal('23', 'Ship it.', terms: terms), _goal('24', 'Old one.')])));
      await tester.pumpAndSettle();
      expect(find.text('PR for my review · on the branch · no rush · asks when stuck'), findsOneWidget);
      expect(find.byType(TermsCaption), findsOneWidget, reason: 'a goal sent before terms has none');
    });

    testWidgets('under a goal still on its way', (tester) async {
      _phone(tester);
      final terms = const TermsChoice(access: Access.full).at(now);
      final state = postSent(
        _state([_goal('23', 'Ship it.')]),
        PendingPost(request: 9, channel: 'nails', text: 'Let customers cancel.', terms: terms),
      );
      await tester.pumpWidget(_screen(state));
      await tester.pumpAndSettle();
      expect(find.text(termsCaption(terms)), findsOneWidget);
    });

    testWidgets("once the goal lands, the app follows it into its thread", (tester) async {
      _phone(tester);
      final terms = const TermsChoice().at(now);
      var state = postSent(
        _state([_goal('23', 'Ship it.')]),
        PendingPost(request: 9, channel: 'nails', text: 'Let customers cancel.', terms: terms),
      );
      state = reduce(state, ServerEvent(ServerMsg.fromJson(jsonObject('{"type":"posted","request":9,"id":"40"}'))));
      await tester.pumpWidget(_screen(state));
      await tester.pumpAndSettle();
      state = reduce(state, ServerEvent(ServerMsg.fromJson(jsonObject(
          '{"type":"channel","channel":"nails","from":1,"entries":[${_goal('40', 'Let customers cancel.', terms: '{"done":"pr","access":"branch","ask":"at_back"}')}]}'))));
      await tester.pumpWidget(_screen(state));
      await tester.pumpAndSettle();
      expect(find.text('nails › #40'), findsOneWidget);
    });
  });
}
