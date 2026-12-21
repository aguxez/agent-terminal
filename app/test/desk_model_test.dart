import 'package:flutter_test/flutter_test.dart';
import 'package:redil/design/layout.dart';
import 'package:redil/proto/messages.dart';
import 'package:redil/screens/desktop/desk_model.dart';
import 'package:redil/state/app_state.dart';
import 'package:redil/state/settings.dart';
import 'package:redil/state/workspace_goals.dart';

WorkspaceGoal goal(String id, {GoalRowState state = GoalRowState.finished, bool asks = false}) => WorkspaceGoal(
      open: state != GoalRowState.finished,
      questions: asks ? [(task: id, by: const YouAuthor(), text: 'q', at: null)] : const [],
      row: GoalRowData(id: id, title: 'goal $id', state: state),
    );

Workspace workspace(String id, List<GoalSummary> goals) => Workspace(
      id: id,
      label: 'ws $id',
      repo: null,
      linkedWorktree: false,
      path: '/home/x/$id',
      panes: const [],
      channel: ChannelSummary(id: 'c$id', onHold: 0, inPlay: goals.length, goals: goals),
    );

GoalSummary summary(String id, List<int?> asked) => GoalSummary(
      id: id,
      title: 'goal $id',
      state: asked.isEmpty ? TaskState.working : TaskState.blocked,
      done: 0,
      tasks: 0,
      questions: [
        for (final (i, at) in asked.indexed) GoalQuestion(task: '$id.$i', by: const YouAuthor(), text: 'why $id.$i', at: at),
      ],
    );

DeskSearchEntry entry(DeskSearchGroup group, String title, [String subtitle = '']) =>
    DeskSearchEntry(group: group, title: title, subtitle: subtitle, actionId: title);

void main() {
  test('the desk needs a window both wide and tall enough', () {
    expect(atIsDesktop(1023, 600), isFalse);
    expect(atIsDesktop(1024, 599), isFalse);
    expect(atIsDesktop(1024, 600), isTrue);
    expect(atIsDesktopRoomy(1279), isFalse);
    expect(atIsDesktopRoomy(1280), isTrue);
    expect(atDeskDefaultPaneWidth(1024), 400);
    expect(atDeskDefaultPaneWidth(1440), closeTo(489.6, 0.001));
    expect(atDeskDefaultPaneWidth(2560), 560);
  });

  test('desk settings survive a round trip and can be cleared', () {
    const set = Settings(deskRail: DeskRailMode.min, deskPaneWidth: 512, deskWorkspace: 'w1');
    final back = Settings.fromJson(set.toJson());
    expect((back.deskRail, back.deskPaneWidth, back.deskWorkspace), (DeskRailMode.min, 512.0, 'w1'));
    final none = Settings.fromJson(const {});
    expect((none.deskRail, none.deskPaneWidth, none.deskWorkspace), (DeskRailMode.auto, null, null));
    final unset = Settings.fromJson(const Settings().toJson());
    expect((unset.deskPaneWidth, unset.deskWorkspace), (null, null));
    expect(set.copyWith().deskPaneWidth, 512);
    final cleared = set.copyWith(deskPaneWidth: () => null, deskWorkspace: () => null);
    expect((cleared.deskPaneWidth, cleared.deskWorkspace), (null, null));
  });

  test('a mark is the first two letters a person sees', () {
    expect(deskMark2('redil'), 're');
    expect(deskMark2('👩‍💻ops'), '👩‍💻o');
    expect(deskMark2('   '), '·');
    expect(deskMark2(''), '·');
  });

  test('counts are capped and long paths keep both ends', () {
    expect(deskCapCount(9, 9), '9');
    expect(deskCapCount(10, 9), '9+');
    expect(deskMidTruncate('short'), 'short');
    final cut = deskMidTruncate('abcdefghijklmnopqrstuvwxyz', max: 10);
    expect(cut, 'abcd…vwxyz');
    expect(cut.length, 10);
  });

  test('listed goals are ranked, capped and keep the open one', () {
    final goals = [
      goal('1'),
      goal('2', state: GoalRowState.working),
      goal('3', state: GoalRowState.needsYou, asks: true),
      goal('4'),
    ];
    List<String> ids(List<WorkspaceGoal> list) => [for (final g in list) g.id];
    expect(ids(deskShownGoals(goals)), ['3', '2', '1', '4']);
    expect(ids(deskShownGoals(goals, limit: 3)), ['3', '2', '1']);
    expect(ids(deskShownGoals(goals, openGoalId: '4', limit: 3)), ['3', '2', '4']);
    expect(ids(deskShownGoals(goals, openGoalId: 'gone', limit: 2)), ['3', '2']);
  });

  test('asks come oldest first across workspaces, untimed last', () {
    final state = AppState(workspaces: [
      workspace('a', [summary('1', [null, 30])]),
      workspace('b', [summary('2', [10])]),
    ]);
    expect([for (final ask in deskAllAsks(state)) ask.task], ['2.0', '1.1', '1.0']);
    expect(deskAllAsks(state).first.workspace.id, 'b');
  });

  test('search entries list workspaces, goals, then actions', () {
    final state = AppState(workspaces: [
      workspace('a', [summary('1', [5])]),
    ]);
    final entries = deskBuildSearchEntries(state, railCollapsed: true, askCount: 1);
    expect(
      [for (final e in entries) e.actionId],
      ['workspace:a', 'goal:a:1', 'next', 'terminal', 'new-workspace', 'rail', 'settings', 'keys'],
    );
    expect(entries.first.status, DeskSearchStatus.needsYou);
    expect(entries[5].title, 'Expand the rail');
    expect(deskBuildSearchEntries(state, railCollapsed: false, askCount: 0).map((e) => e.actionId), isNot(contains('next')));
  });

  test('search matches every word and caps each group', () {
    final entries = [
      for (var i = 0; i < 25; i++) entry(DeskSearchGroup.goals, 'goal $i', 'redil · working'),
      entry(DeskSearchGroup.actions, 'Settings'),
    ];
    final idle = deskFilterSearch(entries, '  ');
    expect(idle.shown.length, 7);
    expect(idle.more, {DeskSearchGroup.goals: 19});
    final typed = deskFilterSearch(entries, 'REDIL goals');
    expect(typed.shown.length, 20);
    expect(typed.more, {DeskSearchGroup.goals: 5});
    expect(deskFilterSearch(entries, 'goal 24 working').shown.single.title, 'goal 24');
    expect(deskFilterSearch(entries, 'redil settings').shown, isEmpty);
  });
}
