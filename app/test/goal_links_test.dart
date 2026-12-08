import 'package:redil/design/theme.dart';
import 'package:redil/proto/messages.dart';
import 'package:redil/screens/canvas/canvas_controller.dart';
import 'package:redil/screens/canvas/canvas_desk.dart';
import 'package:redil/screens/canvas/canvas_foot.dart';
import 'package:redil/screens/canvas/goal_links_painter.dart';
import 'package:redil/state/app_state.dart';
import 'package:redil/state/canvas_acts.dart';
import 'package:redil/state/canvas_model.dart';
import 'package:redil/state/media.dart';
import 'package:redil/state/settings.dart';
import 'package:redil/state/workspace_goals.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

GoalStanding _standing(String id, {List<String> links = const []}) => GoalStanding(
      id: id,
      title: 'Goal $id',
      state: TaskState.working,
      at: 100,
      movedAt: 100,
      links: links,
    );

AppState _stateWith(List<GoalStanding> goals, {Mutations mutations = Mutations.empty}) => AppState(
      canvases: {'ch': WorkspaceCanvas(goals: goals)},
      mutations: mutations,
    );

CanvasGoal _goal(String id, {List<String> links = const []}) => CanvasGoal(
      source: WorkspaceGoal(
        row: GoalRowData(
          id: id,
          title: 'Goal $id',
          state: GoalRowState.working,
        ),
        open: true,
      ),
      state: CanvasGoalState.working,
      tasks: const [],
      line: '',
      standing: _standing(id, links: links),
    );

final class _FakeAsks implements CanvasAsks {
  final linked = <({String a, String b, bool unlink})>[];

  @override
  String? addNote(String text, {List<Attachment> media = const [], BroughtIn? brought, String? fileInto}) => null;

  @override
  String? editNote(String note, String text, {List<Media> keep = const [], List<Attachment> media = const []}) => null;

  @override
  void noteAct(List<String> notes, NoteAct act, {List<CanvasNote> kept = const []}) {}

  @override
  void forgetNote(String note) {}

  @override
  void retryNote(String note, {String? text, List<Attachment> more = const [], Set<int> without = const {}}) {}

  @override
  String? think(ThinkKind kind, List<String> notes) => null;

  @override
  String? retryThought(String thought, ThinkKind kind, List<String> notes) => null;

  @override
  void replyThought(String thought, String text) {}

  @override
  void goalAct(String goal, GoalAct act) {}

  @override
  void linkGoals(String a, String b, {bool unlink = false}) => linked.add((a: a, b: b, unlink: unlink));

  @override
  void dismissRefusal(int request) {}
}

void main() {
  group('GoalLinking optimistic mutation', () {
    test('apply draws symmetric link, settles on host confirmation, and rolls back on failure', () {
      final server = _stateWith([_standing('10'), _standing('20')]);
      final mut = GoalLinking(id: 1, channel: 'ch', a: '10', b: '20');

      final drawn = mut.apply(server);
      final goals = drawn.canvases['ch']!.goals;
      expect(goals[0].links, ['20']);
      expect(goals[1].links, ['10']);
      expect(mut.settledBy(server), isFalse);

      final confirmed = _stateWith([
        _standing('10', links: ['20']),
        _standing('20', links: ['10']),
      ]);
      expect(mut.settledBy(confirmed), isTrue);

      final failed = mut.withDelivery(Delivery.failed, reason: 'goal #20 is already finished');
      final withFailure = _stateWith([_standing('10'), _standing('20')], mutations: Mutations.empty.add(failed));
      final refusals = withFailure.canvasRefusals('ch');
      expect(refusals, hasLength(1));
      expect(refusals.first.line, "// #10 and #20 weren't linked");
      expect(refusals.first.reason, 'goal #20 is already finished');
    });

    test('unlink removes link symmetrically and settles once host clears both sides', () {
      final linked = _stateWith([
        _standing('10', links: ['20']),
        _standing('20', links: ['10']),
      ]);
      final mut = GoalLinking(id: 2, channel: 'ch', a: '10', b: '20', unlink: true);

      final drawn = mut.apply(linked);
      expect(drawn.canvases['ch']!.goals[0].links, isEmpty);
      expect(drawn.canvases['ch']!.goals[1].links, isEmpty);
      expect(mut.settledBy(linked), isFalse);

      final unlinked = _stateWith([_standing('10'), _standing('20')]);
      expect(mut.settledBy(unlinked), isTrue);
    });
  });

  group('CanvasModel.links and linkCurve', () {
    test('deduplicates symmetric pairs and ignores off-canvas goals', () {
      final model = CanvasModel(goals: [
        _goal('10', links: ['20', '999']),
        _goal('20', links: ['10']),
      ]);
      expect(model.links, [(a: '10', b: '20')]);
      expect(model.areLinked('10', '20'), isTrue);
      expect(model.areLinked('20', '10'), isTrue);
    });

    test('linkCurve connects facing horizontal edges for side-by-side goals', () {
      const left = Rect.fromLTWH(0, 0, 200, 120);
      const right = Rect.fromLTWH(280, 0, 200, 120);
      final curve = linkCurve(left, right);
      expect(curve.start, const Offset(200, 60));
      expect(curve.end, const Offset(280, 60));
    });

    test('linkCurve connects facing vertical edges for stacked goals', () {
      const top = Rect.fromLTWH(0, 0, 200, 120);
      const bottom = Rect.fromLTWH(0, 200, 200, 120);
      final curve = linkCurve(top, bottom);
      expect(curve.start, const Offset(100, 120));
      expect(curve.end, const Offset(100, 200));
    });
  });

  testWidgets('GoalSelectFoot offers Link goals when 2 unlinked goals are selected and Unlink goals when linked',
      (tester) async {
    final asks = _FakeAsks();
    final controller = CanvasController(tester);
    addTearDown(controller.dispose);
    final desk = CanvasDesk(
      vsync: tester,
      controller: controller,
      places: {},
      asks: () => asks,
      voice: () => null,
      reduceMotion: () => true,
      onStall: (_) {},
      onMakeGoal: (_) {},
      pick: (_) async => null,
      front: () => true,
    );
    addTearDown(desk.dispose);

    final unlinkedModel = CanvasModel(goals: [_goal('10'), _goal('20')]);
    desk.toggleGoal('10');

    await tester.pumpWidget(
      Directionality(
        textDirection: TextDirection.ltr,
        child: AtTheme(
          choice: ThemeChoice.light,
          builder: (_) => ListenableBuilder(
            listenable: desk,
            builder: (_, _) => GoalSelectFoot(desk: desk, model: unlinkedModel),
          ),
        ),
      ),
    );
    expect(find.text('1 goal selected'), findsOneWidget);
    expect(find.text('select another goal to link'), findsOneWidget);

    desk.toggleGoal('20');
    await tester.pump();
    expect(find.text('2 goals selected'), findsOneWidget);
    expect(find.text('Link goals'), findsOneWidget);

    await tester.tap(find.text('Link goals'));
    await tester.pump();
    expect(asks.linked, [(a: '10', b: '20', unlink: false)]);
    expect(desk.selectedGoals, isEmpty);

    // When already linked, offers Unlink goals.
    final linkedModel = CanvasModel(goals: [
      _goal('10', links: ['20']),
      _goal('20', links: ['10']),
    ]);
    desk
      ..toggleGoal('10')
      ..toggleGoal('20');
    await tester.pumpWidget(
      Directionality(
        textDirection: TextDirection.ltr,
        child: AtTheme(
          choice: ThemeChoice.light,
          builder: (_) => ListenableBuilder(
            listenable: desk,
            builder: (_, _) => GoalSelectFoot(desk: desk, model: linkedModel),
          ),
        ),
      ),
    );
    expect(find.text('Unlink goals'), findsOneWidget);
    await tester.tap(find.text('Unlink goals'));
    await tester.pump();
    expect(asks.linked.last, (a: '10', b: '20', unlink: true));
  });
}
