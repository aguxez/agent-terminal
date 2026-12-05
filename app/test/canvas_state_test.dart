import 'dart:ui';

import 'package:redil/state/canvas_camera.dart';
import 'package:redil/state/canvas_layout.dart';
import 'package:redil/state/canvas_model.dart';
import 'package:flutter_test/flutter_test.dart';

const _phone = Size(412, 700);

void main() {
  group('the zoom handover', () {
    test('is read off the scale between 0.85 and 0.6', () {
      expect(Handover.at(1).far, 0);
      expect(Handover.at(0.85).far, 0);
      expect(Handover.at(0.725).far, closeTo(0.5, 1e-9));
      expect(Handover.at(0.6).far, closeTo(1, 1e-9));
      expect(Handover.at(0.4).far, 1);
    });

    test('the inside is gone halfway while the head grows to readable, never past 1.9', () {
      expect(Handover.at(1).headScale, 1);
      expect(Handover.at(0.8).inside, closeTo(0.6, 1e-9));
      expect(Handover.at(0.725).inside, closeTo(0, 1e-9));
      expect(Handover.at(0.55).headScale, closeTo(1 / 0.55, 1e-9));
      expect(Handover.at(0.35).headScale, closeTo(1.9, 1e-9));
    });

    test("a head never outgrows its goal's box", () {
      const far = Handover(far: 1, headScale: 1.9);
      expect(far.headScaleIn(1000, 100), 1.9);
      expect(far.headScaleIn(128, 100), closeTo(1.2, 1e-9));
      expect(far.headScaleIn(50, 100), 1);
    });
  });

  group('the camera', () {
    test('a pinch keeps what is under the fingers under them', () {
      const from = Camera(offset: Offset(20, 30), scale: 0.5);
      final to = pinched(from, fromFocal: const Offset(200, 300), focal: const Offset(220, 280), spread: 2);

      expect(to.scale, 1);
      expect(to.toScreen(from.toWorld(const Offset(200, 300))), const Offset(220, 280));
    });

    test('past a zoom limit it resists, and settles back about the fingers', () {
      final over = pinched(const Camera(), fromFocal: Offset.zero, focal: Offset.zero, spread: 4);
      expect(over.scale, inExclusiveRange(maxScale, 4));

      const at = Offset(100, 100);
      final held = clampScale(over, at);
      expect(held.scale, maxScale);
      expect(held.toScreen(over.toWorld(at)).dx, closeTo(at.dx, 1e-6));
    });

    test('fit frames the workspace, never closer than 1', () {
      const small = Rect.fromLTWH(40, 56, 340, 200);
      final one = fitCamera(small, _phone);
      expect(one.scale, 1);
      expect(one.rectToScreen(small).center, const Offset(206, 350));

      const wide = Rect.fromLTWH(40, 56, 720, 400);
      final two = fitCamera(wide, _phone);
      expect(two.scale, closeTo(380 / 720, 1e-9));
      expect(two.rectToScreen(wide).left, closeTo(16, 1e-9));
    });

    test('fit starts at the beginning of what cannot fit', () {
      const huge = Rect.fromLTWH(40, 56, 720, 9000);
      final fitted = fitCamera(huge, _phone);

      expect(fitted.scale, minFitScale);
      expect(fitted.rectToScreen(huge).top, closeTo(16, 1e-9));
    });

    test('a short gap resumes where you were, a long one does not', () {
      final left = DateTime(2026, 12, 2, 9);
      final memory = CanvasMemory()
        ..camera = const Camera(scale: 0.7)
        ..leftAt = left;

      expect(memory.resume(left.add(const Duration(minutes: 9))), const Camera(scale: 0.7));
      expect(memory.resume(left.add(CanvasMemory.away)), isNull);
    });
  });

  group('the edge of a pan', () {
    const content = Rect.fromLTWH(0, 0, 760, 2000);

    test('keeps a third of the view on the workspace, whichever way it is thrown', () {
      const away = Camera(offset: Offset(-5000, 5000));
      final kept = keptInView(away, content, _phone);
      final on = kept.rectToScreen(content);

      expect(on.right, closeTo(_phone.width / 3, 1e-9));
      expect(on.top, closeTo(_phone.height * 2 / 3, 1e-9));
      expect(keptInView(const Camera(offset: Offset(-100, -900)), content, _phone), const Camera(offset: Offset(-100, -900)));
    });

    test('a workspace smaller than that stays whole', () {
      final kept = keptInView(const Camera(offset: Offset(-900, 0)), const Rect.fromLTWH(0, 0, 80, 80), _phone);

      expect(kept.offset, Offset.zero);
    });

    test('past it a drag resists, and a catch there carries on from what is drawn', () {
      const raw = Camera(offset: Offset(0, 900));
      final drawn = rubbered(raw, content, _phone);
      final edge = keptInView(raw, content, _phone).offset.dy;

      expect(drawn.offset.dy, closeTo(edge + (900 - edge) * panGive, 1e-9));
      expect(unrubbered(drawn, content, _phone).offset.dy, closeTo(900, 1e-9));
    });
  });

  group('the layout', () {
    test('goals fill the shorter of two columns, and loose agents go under them', () {
      final layout = layoutCanvas(goals: [(id: '1', rows: 4), (id: '2', rows: 0), (id: '3', rows: 1)], agents: ['p']);

      expect(layout.columns, [
        ['1'],
        ['2', '3'],
      ]);
      expect(layout.regions['3']!.top, greaterThan(layout.regions['2']!.bottom));
      expect(layout.agents['p']!.top, greaterThan(layout.regions['1']!.bottom));
    });

    test('a goal stays where it was put when others come, grow and go', () {
      final first = layoutCanvas(goals: [(id: '1', rows: 0), (id: '2', rows: 0), (id: '3', rows: 0)]);
      final next = layoutCanvas(
        goals: [(id: '9', rows: 0), (id: '2', rows: 5), (id: '3', rows: 0)],
        kept: first.columns,
      );

      expect(next.regions['2']!.left, first.regions['2']!.left);
      expect(next.regions['3']!.left, first.regions['3']!.left);
      expect(next.regions['9'], isNotNull);
      expect(next.regions.containsKey('1'), isFalse);
    });

    test('the pile of loose notes never lies on a goal', () {
      // One note under the short column, the rest in rows under everything: the
      // corner of them all is inside the tall column.
      final layout = layoutCanvas(
        goals: [(id: '1', rows: 6), (id: '2', rows: 0)],
        loose: [(id: 'a', width: 168, height: 60), (id: 'b', width: 168, height: 60)],
        places: {'b': const Offset(420, 80)},
      );

      expect(layout.looseAt!.dy, layout.notes['b']!.top);
      expect(layout.looseAt!.dx, layout.notes['a']!.left);
      expect(layout.regions.values.where(layout.pileRect!.overlaps), isEmpty);
    });

    test('notes a goal grows over step down below it without lying on each other', () {
      final layout = layoutCanvas(
        goals: [(id: '1', rows: 5)],
        loose: [(id: 'a', width: 168, height: 60), (id: 'b', width: 168, height: 60)],
        places: {'a': const Offset(40, 200), 'b': const Offset(40, 300)},
      );

      final region = layout.regions['1']!;
      expect(layout.notes['a']!.top, greaterThan(region.bottom));
      expect(layout.notes['a']!.overlaps(layout.notes['b']!), isFalse);
      expect(layout.notes['b']!.top, greaterThan(region.bottom));
    });

    test('a thought is seated with room for the answer it still waits on', () {
      final layout = layoutCanvas(
        goals: const [],
        loose: [(id: 'a', width: 168, height: 60), (id: 'b', width: 168, height: 60)],
        places: {'a': const Offset(40, 80), 'b': const Offset(232, 300)},
        thoughts: [(id: 't', about: ['a'], seated: false, failed: false, cards: [(id: 't.wait', width: 200, height: 60)])],
      );

      final seat = layout.thoughts['t']!.topLeft;
      final room = seat & Size(layout.metrics.agentNoteWidth, layout.metrics.thoughtRoom);
      expect(room.overlaps(layout.notes['a']!) || room.overlaps(layout.notes['b']!), isFalse);
    });

    test('a region grows with the rows it holds and the size of the text', () {
      const metrics = CanvasMetrics();
      expect(metrics.regionHeight(2) - metrics.regionHeight(1), metrics.rowPitch);
      expect(const CanvasMetrics(textScale: 1.5).rowHeight, metrics.rowHeight * 1.5);
      expect(metrics.row(0).bottom, lessThan(metrics.regionHeight(1)));
    });

    test('placed loose agents stand where put, stepping below any goal they would cover', () {
      final layout = layoutCanvas(
        goals: [(id: '1', rows: 2)],
        agents: ['p1', 'p2'],
        places: {
          agentPlace('p1'): const Offset(500, 120),
          agentPlace('p2'): const Offset(60, 80),
        },
      );

      expect(layout.agents['p1']!.topLeft, const Offset(500, 120));
      expect(layout.agents['p2']!.top, greaterThan(layout.regions['1']!.bottom));
    });

    test('an individually placed thought card stands at its own spot while siblings stay stacked', () {
      final layout = layoutCanvas(
        goals: const [],
        thoughts: [
          (
            id: 't1',
            about: const [],
            seated: true,
            failed: false,
            cards: [
              (id: 't1.0', width: 200, height: 60),
              (id: 't1.1', width: 200, height: 60),
            ],
          ),
        ],
        places: {
          thoughtPlace('t1'): const Offset(100, 100),
          't1.0': const Offset(420, 260),
        },
      );

      expect(layout.thoughts['t1']!.topLeft, const Offset(100, 100));
      expect(layout.notes['t1.0']!.topLeft, const Offset(420, 260));
      expect(layout.notes['t1.1']!.topLeft, Offset(100, 100 + layout.metrics.thoughtHead));
    });

    test('large goals fold quiet done and waiting groups while keeping active tasks inline', () {
      CanvasTask task(String id, CanvasTaskState state, {CanvasQuestion? question}) =>
          CanvasTask(id: id, title: 'Task $id', state: state, question: question);

      final small = [
        task('1', CanvasTaskState.done),
        task('2', CanvasTaskState.done),
        task('3', CanvasTaskState.working),
        task('4', CanvasTaskState.waiting),
        task('5', CanvasTaskState.waiting),
      ];
      expect(canvasRegionRows(small).every((r) => r is CanvasTaskRow), isTrue);

      final large = [
        task('1', CanvasTaskState.done),
        task('2', CanvasTaskState.cut),
        task('3', CanvasTaskState.done),
        task('4', CanvasTaskState.waiting, question: (by: 'codex 01', words: 'Ship it?')),
        task('5', CanvasTaskState.working),
        task('6', CanvasTaskState.failed),
        task('7', CanvasTaskState.waiting),
        task('8', CanvasTaskState.waiting),
      ];
      final displayed = canvasRegionRows(large);
      expect(displayed, hasLength(5));
      expect((displayed[0] as CanvasFoldRow).kind, CanvasTaskFoldKind.done);
      expect((displayed[0] as CanvasFoldRow).tasks.map((t) => t.id), ['1', '2', '3']);
      expect((displayed[1] as CanvasTaskRow).task.id, '4');
      expect((displayed[2] as CanvasTaskRow).task.id, '5');
      expect((displayed[3] as CanvasTaskRow).task.id, '6');
      expect((displayed[4] as CanvasFoldRow).kind, CanvasTaskFoldKind.waiting);
      expect((displayed[4] as CanvasFoldRow).tasks.map((t) => t.id), ['7', '8']);

      final counts = canvasRegionCounts(displayed);
      expect(counts, (rows: 3, folds: 2));

      final layout = layoutCanvas(
        goals: [(id: '1', rows: counts.rows)],
        folds: {'1': counts.folds},
      );
      expect(layout.regions['1']!.height, layout.metrics.regionHeight(3, folds: 2));
      expect(layout.regions['1']!.height, lessThan(layout.metrics.regionHeight(large.length)));
    });
  });
}
