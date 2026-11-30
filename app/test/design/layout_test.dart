import 'package:flutter_test/flutter_test.dart';

import 'package:agent_terminal/design/layout.dart';
import 'package:agent_terminal/design/tokens.dart';

void main() {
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
}
