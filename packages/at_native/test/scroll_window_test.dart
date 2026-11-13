import 'package:at_native/src/terminal/scroll_window.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('planRowWindow', () {
    test('a screenful on a terminal with no scrollback is one capture', () {
      final plan = planRowWindow(
        firstRow: 0,
        rowCount: 40,
        screenRows: 40,
        maxFirstRow: 0,
      );
      expect(plan.topRow, 0);
      expect(plan.count, 40);
      expect(plan.captures, <int>[0]);
    });

    test('a view taller than the screen is captured in steps of a screen', () {
      final plan = planRowWindow(
        firstRow: 100,
        rowCount: 90,
        screenRows: 40,
        maxFirstRow: 500,
      );
      expect(plan.topRow, 100);
      expect(plan.captures, <int>[100, 140, 180]);
    });

    test('a window reaching the live screen ends with a capture of the whole '
        'screen; none starts past the scrollback', () {
      final plan = planRowWindow(
        firstRow: 480,
        rowCount: 90,
        screenRows: 40,
        maxFirstRow: 500,
      );
      expect(plan.topRow, 450);
      expect(plan.captures, <int>[450, 490, 500]);
    });

    test('a view shorter than the screen, at the bottom, keeps the screen\'s '
        'last rows', () {
      final plan = planRowWindow(
        firstRow: 406,
        rowCount: 36,
        screenRows: 40,
        maxFirstRow: 400,
      );
      expect(plan.topRow, 404);
      expect(plan.captures, <int>[400]);
    });

    test('a request past the scrollback is pulled back to the live screen', () {
      final plan = planRowWindow(
        firstRow: 9_999,
        rowCount: 40,
        screenRows: 40,
        maxFirstRow: 20,
      );
      expect(plan.topRow, 20);
      expect(plan.captures, <int>[20]);
    });

    test('nothing asked for plans no captures', () {
      expect(
        planRowWindow(firstRow: 5, rowCount: 0, screenRows: 40, maxFirstRow: 9)
            .isEmpty,
        isTrue,
      );
    });

    test('an empty or unsized terminal still plans one capture', () {
      final plan = planRowWindow(
        firstRow: 0,
        rowCount: 10,
        screenRows: 10,
        maxFirstRow: -3,
      );
      expect(plan.captures, <int>[0]);
    });
  });
}
