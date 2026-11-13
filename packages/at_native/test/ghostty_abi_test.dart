import 'dart:ffi';

import 'package:at_native/src/ffi/ghostty_bindings.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('the scroll viewport struct has the header layout', () {
    // terminal.h: an int tag, then a union padded to two uint64s. A smaller
    // struct is passed in registers and libghostty reads garbage for the tag.
    expect(sizeOf<GhosttyScrollViewportValue>(), 16);
    expect(sizeOf<GhosttyTerminalScrollViewport>(), 24);
  });
}
