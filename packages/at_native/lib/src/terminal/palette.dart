/// The app's palette: xterm's 256 colours with the first 16 tuned for the
/// design system's warm off-white ground, so palette-indexed output stays
/// readable instead of assuming a dark terminal. In dark (Open Design decision
/// BZ) the default colours are the dark theme's `--ink-2` on `--tile`.
library;

/// The raw terminal's colours for one app theme, as 0xAARRGGBB.
final class TerminalPalette {
  const TerminalPalette({
    required this.background,
    required this.foreground,
    required this.line,
    required this.base16,
    required this.isDark,
  });

  final int background;
  final int foreground;
  final int line;

  /// ANSI colours 0-15; 16-255 are xterm's cube and greys in either theme.
  final List<int> base16;

  /// What osewa tells the host's programs the scheme is.
  final bool isDark;

  static const light = TerminalPalette(
    background: 0xFFF7F6F3, // --tile
    foreground: 0xFF2A2A28, // --ink-2
    line: 0xFFDAD9D4, // --line
    base16: _base16,
    isDark: false,
  );

  static const dark = TerminalPalette(
    background: 0xFF1B1B19, // dark --tile
    foreground: 0xFFD4D3CE, // dark --ink-2
    line: 0xFF33332F, // dark --line
    base16: _base16,
    isDark: true,
  );
}

TerminalPalette _current = TerminalPalette.light;
int _generation = 0;

/// The palette in force; the app sets it from its theme.
TerminalPalette get terminalPalette => _current;

/// Bumped on every change, so a terminal can tell its cached rows are stale.
int get terminalPaletteGeneration => _generation;

void useTerminalPalette(TerminalPalette next) {
  if (identical(next, _current)) return;
  _current = next;
  _generation++;
  _paletteCache = null;
}

int get terminalBackground => _current.background;
int get terminalForeground => _current.foreground;
int get terminalLine => _current.line;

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
  out.setRange(0, 16, _current.base16);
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
