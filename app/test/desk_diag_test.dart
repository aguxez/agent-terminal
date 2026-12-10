import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:redil/diag/desk_diag.dart';
import 'package:redil/diag/diag_file.dart';
import 'package:redil/diag/frame_watch.dart';
import 'package:redil/state/app_state.dart';

final class _Asked extends Mutation {
  const _Asked({required super.id, super.delivery, this.done = false});

  final bool done;

  @override
  bool settledBy(AppState server) => done;

  @override
  Mutation? dropped() => null;

  @override
  Mutation withDelivery(Delivery delivery, {String? reason}) => _Asked(id: id, delivery: delivery, done: done);
}

DateTime _at(int ms) => DateTime(2026).add(Duration(milliseconds: ms));

void main() {
  test('a change with no frame built stalls, and the next frame ends it', () {
    final watch = FrameWatch()
      ..built(_at(0))
      ..changed(_at(10));

    expect(watch.check(_at(200)), isNull);
    expect(watch.check(_at(510)), Verdict.noFrame);
    expect(watch.built(_at(4010)), const Duration(seconds: 4));
    expect(watch.built(_at(4020)), isNull);
  });

  test('a built frame waits the longer time for its raster', () {
    final watch = FrameWatch()
      ..changed(_at(0))
      ..built(_at(16));

    expect(watch.check(_at(600)), isNull);
    expect(watch.check(_at(2000)), Verdict.notRastered);
    expect(watch.rastered(_at(3000)), const Duration(seconds: 3));
  });

  test('a rasterized change is drawn, and one that came after its frame is checked again', () {
    final watch = FrameWatch()
      ..changed(_at(0))
      ..built(_at(16))
      ..rastered(_at(20))
      ..changed(_at(100));

    expect(watch.check(_at(500)), Verdict.drawn);
    expect(watch.waiting, isTrue);
    expect(watch.check(_at(700)), Verdict.noFrame);
  });

  test('the log turns over at its cap and keeps one file before', () async {
    final folder = Directory.systemTemp.createTempSync('desk-diag-');
    addTearDown(() => folder.deleteSync(recursive: true));
    final file = File('${folder.path}/diag/desk-diag.log');
    final log = DiagFile(file, cap: 12)..add('first line');
    await log.close();
    log.add('second line');
    await log.close();
    log.add('third line');
    await log.close();

    expect(file.readAsStringSync(), 'third line\n');
    expect(File('${file.path}.1').readAsStringSync(), 'second line\n');
  });

  test('mutations read as added, marked, settled or dropped', () {
    final before = Mutations.empty.add(const _Asked(id: 1)).add(const _Asked(id: 2, done: true)).add(const _Asked(id: 3));
    final after = AppState(
      mutations: Mutations.empty.add(const _Asked(id: 1, delivery: Delivery.failed)).add(const _Asked(id: 4)),
    );

    expect(mutationLines(before, after), [
      'mutation _Asked#1 now failed',
      'mutation _Asked#4 added sending',
      'mutation _Asked#2 settled',
      'mutation _Asked#3 dropped',
    ]);
  });

  testWidgets('a change with no frame says so and names the terminal, then says when frames came back', (tester) async {
    final lines = _Lines();
    final diag = DeskDiag(lines, now: tester.binding.clock.now)
      ..terminal = (() => (pane: 'p1', view: 'zen', turns: 1, pending: 0, scroll: 'unscrolled'))
      ..inState = (_) => (turns: 2, pending: 0);
    await tester.pump();

    diag.changed('probe');
    await tester.binding.delayed(buildWithin);

    expect(lines.all, contains(contains('STALL no frame built; pending: probe')));
    expect(lines.all, contains(contains('drawn turns=1 pending=0 state turns=2 pending=0')));

    tester.binding.scheduleFrame();
    await tester.pump();
    expect(lines.all.last, contains('frames built again after'));
    await diag.close();
  });
}

final class _Lines implements DiagSink {
  final all = <String>[];

  @override
  void add(String line) => all.add(line);

  @override
  Future<void> close() async {}
}
