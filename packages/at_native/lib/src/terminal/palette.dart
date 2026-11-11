/// The app's palette: xterm's 256 colours with the first 16 tuned for the
/// design system's warm off-white ground, so palette-indexed output stays
/// readable instead of assuming a dark terminal.
library;

const int terminalBackground = 0xFFF7F6F3; // --tile
const int terminalForeground = 0xFF2A2A28; // --ink-2
const int terminalLine = 0xFFDAD9D4; // --line

const List<int> _base16 = <int>[
  0xFF1A1A1A, 0xFFB3261E, 0xFF1F7543, 0xFF8A6200,
  0xFF2F5FB8, 0xFF8A3FA8, 0xFF0F6B6B, 0xFFB4B3AE,
  0xFF64635E, 0xFFD13B2B, 0xFF2A8F57, 0xFFB07A00,
  0xFF3F74D1, 0xFFA455C0, 0xFF1A8585, 0xFFFBFAF8,
];

const List<int> _cubeLevels = <int>[0, 95, 135, 175, 215, 255];

List<int>? _paletteCache;

/// The 256 palette entries as 0xAARRGGBB.
List<int> get palette => _paletteCache ??= _buildPalette();

List<int> _buildPalette() {
  final out = List<int>.filled(256, 0);
  out.setRange(0, 16, _base16);
  var i = 16;
  for (final r in _cubeLevels) {
    for (final g in _cubeLevels) {
      for (final b in _cubeLevels) {
        out[i++] = 0xFF000000 | (r << 16) | (g << 8) | b;
      }
    }
  }
  for (var v = 0; v < 24; v++) {
    final level = 8 + v * 10;
    out[i++] = 0xFF000000 | (level << 16) | (level << 8) | level;
  }
  return out;
}

/// Resolves a style colour into 0xAARRGGBB.
///
/// [tag] is a `GhosttyStyleColorTag`: 0 none (use [fallback]), 1 palette index,
/// 2 direct RGB packed as 0xRRGGBB in [rgb].
int resolveStyleColor(int tag, int paletteIndex, int rgb, int fallback) {
  switch (tag) {
    case 1:
      return palette[paletteIndex & 0xFF];
    case 2:
      return 0xFF000000 | (rgb & 0xFFFFFF);
    default:
      return fallback;
  }
}
