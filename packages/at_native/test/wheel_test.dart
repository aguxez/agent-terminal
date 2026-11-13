import 'dart:convert';

import 'package:at_native/src/terminal/wheel.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('WheelDrag', () {
    test('a notch per row of finger travel, the remainder carried', () {
      final wheel = WheelDrag();
      // The finger moving down is wheel up (64).
      expect(wheel.travel(20, 20), <int>[1]);
      expect(wheel.travel(10, 20), <int>[]);
      expect(wheel.travel(10, 20), <int>[1]);
      expect(wheel.travel(39, 20), <int>[1]);
      expect(wheel.travel(1, 20), <int>[1]);
    });

    test('the other way is wheel down', () {
      final wheel = WheelDrag();
      expect(wheel.travel(-20, 20), <int>[-1]);
      expect(wheel.travel(-60, 20), <int>[-1, -1, -1]);
    });

    test('a reversal undoes the travel already carried', () {
      final wheel = WheelDrag();
      expect(wheel.travel(10, 20), <int>[]);
      expect(wheel.travel(-10, 20), <int>[]);
      expect(wheel.travel(-20, 20), <int>[-1]);
    });

    test('reset forgets the carry', () {
      final wheel = WheelDrag();
      wheel.travel(10, 20);
      wheel.reset();
      expect(wheel.travel(10, 20), <int>[]);
      expect(wheel.travel(10, 20), <int>[1]);
    });

    test('a long move sends several notches at once', () {
      final wheel = WheelDrag();
      expect(wheel.travel(200, 20), <int>[1, 1, 1, 1, 1, 1, 1, 1, 1, 1]);
    });

    test('a coarser notch is a knob to tune on a phone', () {
      final wheel = WheelDrag(rowsPerNotch: 3);
      expect(wheel.travel(20, 20), <int>[]);
      expect(wheel.travel(40, 20), <int>[1]);
    });

    test('a cell of no height cannot be measured, so nothing scrolls', () {
      expect(WheelDrag().travel(100, 0), <int>[]);
    });
  });

  group('sgrWheel', () {
    test('wheel up and down at a 1-based cell', () {
      expect(utf8.decode(sgrWheel(up: true, col: 0, row: 0, cols: 80, rows: 24)),
          '\x1b[<64;1;1M');
      expect(utf8.decode(sgrWheel(up: false, col: 4, row: 6, cols: 80, rows: 24)),
          '\x1b[<65;5;7M');
    });

    test('a cell outside the grid is clamped into it', () {
      expect(utf8.decode(sgrWheel(up: true, col: 200, row: 200, cols: 80, rows: 24)),
          '\x1b[<64;80;24M');
      expect(utf8.decode(sgrWheel(up: true, col: -3, row: -3, cols: 80, rows: 24)),
          '\x1b[<64;1;1M');
    });
  });
}
