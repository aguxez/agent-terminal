import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

/// Every haptic the app asks the platform for from here to the end of the test.
List<Object?> recordHaptics(WidgetTester tester) {
  final haptics = <Object?>[];
  final messenger = tester.binding.defaultBinaryMessenger;
  messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
    if (call.method == 'HapticFeedback.vibrate') haptics.add(call.arguments);
    return null;
  });
  addTearDown(() => messenger.setMockMethodCallHandler(SystemChannels.platform, null));
  return haptics;
}

const tick = 'HapticFeedbackType.selectionClick';
const impact = 'HapticFeedbackType.mediumImpact';
