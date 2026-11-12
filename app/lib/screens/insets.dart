/// Space under the controls at the bottom of a screen.
library;

import 'dart:math' as math;

import 'package:flutter/widgets.dart';

/// Keeps a bottom control at least 28px off the screen's edge, above any
/// system inset, so a tap on it is not read as the system's home/back swipe.
/// With the keyboard up the control sits on the keyboard and keeps [base].
double bottomGap(BuildContext context, {double base = 12}) {
  if (MediaQuery.viewInsetsOf(context).bottom > 0) return base;
  return math.max(base + MediaQuery.viewPaddingOf(context).bottom, 28);
}
