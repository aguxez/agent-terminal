import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:agent_terminal/design/layout.dart';
import 'package:agent_terminal/design/tokens.dart';

void main() {
  test('the window classes are the Material bands', () {
    expect(atWindowOf(360), AtWindow.compact);
    expect(atWindowOf(411.5), AtWindow.compact);
    expect(atWindowOf(599), AtWindow.compact);
    expect(atWindowOf(600), AtWindow.medium);
    expect(atWindowOf(627), AtWindow.medium);
    expect(atWindowOf(820), AtWindow.medium);
    expect(atWindowOf(839), AtWindow.medium);
    expect(atWindowOf(840), AtWindow.expanded);
    expect(atWindowOf(1003), AtWindow.expanded);
    expect(atWindowOf(1203), AtWindow.expanded);
  });

  test('a docked pane follows the window between its bounds', () {
    expect(atPaneWidth(627), AtSizes.paneWMin);
    expect(atPaneWidth(800), AtSizes.paneWMin);
    expect(atPaneWidth(1003), moreOrLessEquals(401.2));
    expect(atPaneWidth(1146), moreOrLessEquals(458.4));
    expect(atPaneWidth(1203), AtSizes.paneW);
    expect(atPaneWidth(1600), AtSizes.paneW);
  });

  test('the log keeps its side of the Pad Mini in landscape', () {
    // the tightest real case: 1003 wide leaves the content 601.8
    expect(1003 - atPaneWidth(1003), moreOrLessEquals(601.8));
  });

  test('one column never grows past the cap', () {
    expect(atColumnMax(412), 412);
    expect(atColumnMax(719), 719);
    expect(atColumnMax(720), AtSizes.colMax);
    expect(atColumnMax(820), AtSizes.colMax);
  });

  testWidgets('a context reads the window it is drawn in', (tester) async {
    late AtWindow seen;
    for (final width in [412.0, 752.0, 1203.0]) {
      await tester.pumpWidget(MediaQuery(
        data: MediaQueryData(size: Size(width, 800)),
        child: Builder(builder: (context) {
          seen = context.atWindow;
          return const SizedBox();
        }),
      ));
      expect(seen, atWindowOf(width), reason: 'width $width');
    }
  });
}
