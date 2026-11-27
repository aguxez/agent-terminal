import 'dart:convert';

import 'package:at_native/src/ffi/raw_session_impl.dart';
import 'package:at_native/src/terminal/palette.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  tearDown(() => useTerminalPalette(TerminalPalette.light));

  Map<String, Object?> appearance() => jsonDecode(appearanceJson()) as Map<String, Object?>;

  test('the host is told light and the light colours by default', () {
    expect(appearance()['color_scheme'], 'light');
    expect(appearance()['bg'], '#f7f6f3');
    expect(appearance()['fg'], '#2a2a28');
  });

  test('in dark the host is told dark, so programs that ask pick their dark colours', () {
    useTerminalPalette(TerminalPalette.dark);
    expect(appearance()['color_scheme'], 'dark');
    expect(appearance()['bg'], '#1b1b19');
    expect(appearance()['fg'], '#d4d3ce');
  });
}
