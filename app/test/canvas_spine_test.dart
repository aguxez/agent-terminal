import 'package:agent_terminal/state/canvas_layout.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('a hairline with no step tiles runs whole', () {
    expect(spineRuns(176, 400, const [], tall: 44), [(176.0, 400.0)]);
  });

  test("the hairline breaks around each step's agent tile", () {
    const metrics = CanvasMetrics();
    final from = metrics.headHeight + metrics.leadHeight;
    final tiles = [metrics.row(0).center.dy - 22, metrics.row(1).center.dy - 22];
    final runs = spineRuns(from, 500, tiles, tall: 44);
    for (final top in tiles) {
      for (final (a, b) in runs) {
        expect(b <= top || a >= top + 44, isTrue, reason: 'run $a–$b crosses the tile at $top');
      }
    }
    expect(runs.first.$1, from);
    expect(runs.last.$2, 500);
  });

  test('tiles out of order, overlapping, or past the end are handled', () {
    expect(spineRuns(0, 100, const [60, 10, 30, 200], tall: 20, air: 0), [(0.0, 10.0), (50.0, 60.0), (80.0, 100.0)]);
  });

  test('a tile reaching past the end leaves no run below it', () {
    expect(spineRuns(0, 100, const [90], tall: 20, air: 0), [(0.0, 90.0)]);
  });
}
