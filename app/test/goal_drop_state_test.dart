import 'package:agent_terminal/state/goal_drop.dart';
import 'package:agent_terminal/proto/messages.dart';
import 'package:flutter_test/flutter_test.dart';

DropRow _row(String id, TaskState state, {int fresh = 0}) =>
    DropRow(id: id, title: 't$id', state: state, holder: '', age: '', line: '', goal: true, fresh: fresh);

void main() {
  test('a working row with replies you have not read is a new reply; a failed one stays failed', () {
    expect(dropGroup(TaskState.working, 0), DropGroup.working);
    expect(dropGroup(TaskState.working, 2), DropGroup.newReplies);
    expect(dropGroup(TaskState.failed, 2), DropGroup.failed);
    expect(dropGroup(TaskState.blocked, 2), DropGroup.needsYou);
    expect(dropGroup(TaskState.canceled, 0), DropGroup.done);
  });

  test('only what asks something of you can go later', () {
    expect([for (final g in DropGroup.values) if (g.later) g], [
      DropGroup.needsYou,
      DropGroup.failed,
      DropGroup.newReplies,
    ]);
  });

  test('sections come in the drop\'s order and leave out the empty ones', () {
    final sections = dropSections([
      _row('1', TaskState.done),
      _row('2', TaskState.waiting),
      _row('3', TaskState.blocked),
      _row('4', TaskState.working),
    ], const []);
    expect([for (final s in sections) s.group], [
      DropGroup.needsYou,
      DropGroup.working,
      DropGroup.waiting,
      DropGroup.done,
    ]);
  });

  test('a row sent later goes behind the rest of its group, in the order it was sent', () {
    final rows = [for (final id in ['1', '2', '3', '4']) _row(id, TaskState.failed)];
    List<String> ids(List<String> later) => [for (final r in dropSections(rows, later).single.rows) r.id];
    expect(ids(const []), ['1', '2', '3', '4']);
    expect(ids(['1']), ['2', '3', '4', '1']);
    expect(ids(['1', '3']), ['2', '4', '1', '3']);
    expect(ids(['3', '1']), ['2', '4', '3', '1']);
  });

  test('the strip counts goals and tasks, one and many', () {
    expect(dropCount(1, goals: true), '1 goal');
    expect(dropCount(7, goals: true), '7 goals');
    expect(dropCount(1, goals: false), '1 task');
    expect(dropCount(4, goals: false), '4 tasks');
  });

  test('only waiting, ready, working and blocked states are open', () {
    expect([for (final s in TaskState.values) if (s.open) s], [
      TaskState.waiting,
      TaskState.ready,
      TaskState.working,
      TaskState.blocked,
    ]);
  });

  test('a row says its state, who holds it, how many replies are new and how long', () {
    const row = DropRow(
      id: '6',
      title: 'Add reminder_at',
      state: TaskState.blocked,
      holder: 'codex 01',
      age: '14 min',
      line: 'Resume?',
      goal: false,
      fresh: 2,
    );
    expect(row.meta, 'needs you · codex 01 · 2 new · 14 min');
    expect(row.label, '#6 Add reminder_at, needs you · codex 01 · 2 new · 14 min, Resume?');
    expect(_row('9', TaskState.done).meta, 'done');
  });
}
