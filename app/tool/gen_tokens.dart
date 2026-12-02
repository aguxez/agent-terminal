// Generates lib/design/tokens.dart from the Open Design project's tokens.css, so
// the app never retypes a colour or a type size.
//
//   dart run tool/gen_tokens.dart <tokens.css> <out.dart>
import 'dart:io';

/// CSS custom properties the app reads, grouped by the Dart class they land in.
const _groups = <String, String>{
  'bg': 'colors', 'tile': 'colors', 'paper': 'colors', 'line': 'colors',
  'ink': 'colors', 'ink-2': 'colors', 'ink-soft': 'colors', 'ink-hover': 'colors',
  'mu': 'colors', 'mu-inv': 'colors', 'dim': 'colors',
  'acc': 'colors', 'acc-hover': 'colors', 'acc-ink': 'colors', 'acc-text': 'colors',
  'need': 'colors', 'need-ink': 'colors',
  'st-working': 'colors', 'st-done': 'colors', 'st-idle': 'colors', 'st-failed': 'colors',
  'scrim': 'colors',
  'text-micro': 'type', 'text-label': 'type', 'text-mono-sm': 'type', 'text-mono': 'type',
  'text-sm': 'type', 'text-ui': 'type', 'text-body': 'type', 'text-lg': 'type',
  'text-xl': 'type', 'text-2xl': 'type',
  'weight-light': 'type', 'weight-regular': 'type', 'weight-medium': 'type',
  'leading-tight': 'type', 'leading-ui': 'type', 'leading-body': 'type', 'leading-mono': 'type',
  'tracking-display': 'type', 'tracking-title': 'type', 'tracking-ui': 'type',
  'tracking-label': 'type', 'tracking-caps': 'type',
  'space-1': 'space', 'space-2': 'space', 'space-3': 'space', 'space-4': 'space',
  'space-5': 'space', 'space-6': 'space', 'space-half': 'space',
  'edge-home': 'space', 'edge-sheet': 'space', 'edge-input': 'space',
  // window sizes (decision BD): the seam beside a pane, the medium column, the
  // docked pane's bounds and the cap on your own message.
  'edge-seam': 'space',
  'col-max': 'sizes', 'pane-w': 'sizes', 'pane-w-min': 'sizes', 'pane-frac': 'sizes',
  'msg-you-max': 'sizes',
  'hit': 'sizes', 'tile-size': 'sizes', 'glyph-size': 'sizes', 'row-min': 'sizes',
  'btn-h': 'sizes', 'opt-h': 'sizes', 'pane-row-h': 'sizes', 'key-h': 'sizes',
  'mark': 'sizes', 'dot': 'sizes',
  't-press': 'motion', 't-enter': 'motion', 't-exit': 'motion',
  't-fade': 'motion', 't-close': 'motion', 't-flip': 'motion', 't-hold': 'motion', 't-stagger': 'motion',
  't-state-in': 'motion', 't-state-out': 'motion',
  't-voice-on': 'motion', 't-voice-step': 'motion', 't-voice-fall': 'motion', 't-voice-crest': 'motion',
  'ease-out': 'motion', 'ease-drawer': 'motion', 'ease-in-out': 'motion', 'ease-in': 'motion',
};

final _decl = RegExp(r'^\s*--([a-z0-9-]+)\s*:\s*([^;]+);');

String camel(String token) {
  final parts = token.split('-');
  final head = parts.removeAt(0);
  return head + parts.map((p) => p[0].toUpperCase() + p.substring(1)).join();
}

void main(List<String> args) {
  if (args.length != 2) {
    stderr.writeln('usage: gen_tokens.dart <tokens.css> <out.dart>');
    exit(64);
  }
  final css = File(args[0]).readAsLinesSync();
  final values = <String, String>{};
  // The dark block (decision BZ) overrides colours only; it opens with this
  // selector and closes at the next `}` on a line of its own.
  final dark = <String, String>{};
  var inDark = false;
  for (final line in css) {
    if (line.startsWith(':root[data-theme="dark"]')) {
      inDark = true;
      continue;
    }
    if (inDark && line.trim() == '}') {
      inDark = false;
      continue;
    }
    final m = _decl.firstMatch(line);
    if (m == null) continue;
    final token = m.group(1)!;
    if (!_groups.containsKey(token)) continue;
    (inDark ? dark : values)[token] = m.group(2)!.trim();
  }
  final missing = values.keys
      .where((k) => _groups[k] == 'colors' && !dark.containsKey(k))
      .toList();
  if (missing.isNotEmpty) {
    stderr.writeln('the dark block lacks: ${missing.join(', ')}');
    exit(65);
  }

  String hexDart(String hex) {
    if (hex.startsWith('rgba(')) {
      final p = hex.substring(5, hex.length - 1).split(',').map((s) => s.trim()).toList();
      final a = (double.parse(p[3]) * 255).round();
      final rgb = p.take(3).map((s) => int.parse(s).toRadixString(16).padLeft(2, '0')).join();
      return 'Color(0x${a.toRadixString(16).padLeft(2, '0').toUpperCase()}${rgb.toUpperCase()})';
    }
    final rgb = hex.replaceFirst('#', '');
    final argb = rgb.length == 6 ? 'FF${rgb.toUpperCase()}' : rgb.toUpperCase();
    return 'Color(0x$argb)';
  }

  /// px values are Flutter logical pixels and em values (tracking) are
  /// fractions of the font size, so both become doubles; weights stay ints.
  /// A percentage (the pane's share of the window) becomes a bare fraction.
  String number(String raw) {
    final t = raw.trim();
    if (t.endsWith('%')) return (double.parse(t.substring(0, t.length - 1)) / 100).toString();
    final v = double.parse(t.replaceAll('px', '').replaceAll('em', '').replaceAll('ms', '').trim());
    return v == v.roundToDouble() ? v.toStringAsFixed(1) : v.toString();
  }

  double bareValue(String raw) => double.parse(
      raw.replaceAll('px', '').replaceAll('em', '').replaceAll('ms', '').trim());

  String weight(String raw) => bareValue(raw).round().toString();

  String cssEase(String raw) {
    final m = RegExp(r'cubic-bezier\(([^)]+)\)').firstMatch(raw);
    if (m == null) throw StateError('unsupported curve: $raw');
    final p = m.group(1)!.split(',').map((s) => s.trim()).toList();
    String d(String v) => v.contains('.') ? v : '$v.0';
    return 'Cubic(${d(p[0])}, ${d(p[1])}, ${d(p[2])}, ${d(p[3])})';
  }

  final colors = <String>[];
  final lightColors = <String>[];
  final darkColors = <String>[];
  final types = <String>[];
  final space = <String>[];
  final sizes = <String>[];
  final motion = <String>[];
  final curves = <String>[];

  for (final entry in values.entries) {
    final name = camel(entry.key);
    final raw = entry.value;
    switch (_groups[entry.key]!) {
      case 'colors':
        colors.add(name);
        lightColors.add('    $name: ${hexDart(raw)},');
        darkColors.add('    $name: ${hexDart(dark[entry.key]!)},');
      case 'type':
        if (raw.startsWith('cubic')) continue;
        if (entry.key.startsWith('weight-')) {
          types.add('  static const $name = ${weight(raw)};');
        } else {
          types.add('  static const $name = ${number(raw)};');
        }
      case 'space':
        space.add('  static const $name = ${number(raw)};');
      case 'sizes':
        sizes.add('  static const $name = ${number(raw)};');
      case 'motion':
        if (raw.startsWith('cubic')) {
          curves.add('  static const $name = ${cssEase(raw)};');
        } else {
          motion.add('  static const $name = Duration(milliseconds: ${weight(raw)});');
        }
    }
  }

  final out = StringBuffer()
    ..writeln('// GENERATED from the Open Design project tokens.css by tool/gen_tokens.dart.')
    ..writeln('// Do not edit by hand: change tokens.css and regenerate.')
    ..writeln('//')
    ..writeln('// ignore_for_file: constant_identifier_names')
    ..writeln()
    ..writeln('import "dart:ui" show Color;')
    ..writeln('import "package:flutter/animation.dart" show Cubic, FlippedCurve;')
    ..writeln()
    ..writeln('/// One theme\'s colours (decision BZ): light, and dark from tokens.css\'s')
    ..writeln('/// `:root[data-theme="dark"]` block.')
    ..writeln('final class AtPalette {')
    ..writeln('  const AtPalette({')
    ..writeln(colors.map((c) => '    required this.$c,').join('\n'))
    ..writeln('  });')
    ..writeln()
    ..writeln(colors.map((c) => '  final Color $c;').join('\n'))
    ..writeln()
    ..writeln('  static const light = AtPalette(')
    ..writeln(lightColors.join('\n'))
    ..writeln('  );')
    ..writeln()
    ..writeln('  static const dark = AtPalette(')
    ..writeln(darkColors.join('\n'))
    ..writeln('  );')
    ..writeln('}')
    ..writeln()
    ..writeln('/// The palette in force. `AtTheme` (design/theme.dart) sets it and rebuilds')
    ..writeln('/// the tree when it changes, so a read in `build` or `paint` is current.')
    ..writeln('abstract final class AtColors {')
    ..writeln('  static AtPalette current = AtPalette.light;')
    ..writeln()
    ..writeln(colors.map((c) => '  static Color get $c => current.$c;').join('\n'))
    ..writeln('}')
    ..writeln()
    ..writeln('abstract final class AtType {')
    ..writeln(types.join('\n'))
    ..writeln('}')
    ..writeln()
    ..writeln('abstract final class AtSpace {')
    ..writeln(space.join('\n'))
    ..writeln('}')
    ..writeln()
    ..writeln('abstract final class AtSizes {')
    ..writeln(sizes.join('\n'))
    ..writeln('}')
    ..writeln()
    ..writeln('abstract final class AtMotion {')
    ..writeln(motion.join('\n'))
    ..writeln(curves.join('\n'))
    ..writeln()
    ..writeln('  /// For a `reverseCurve`: Flutter runs it from 1 back to 0, so an unflipped')
    ..writeln('  /// ease-out would leave an exit standing still for its first half.')
    ..writeln('  static const reverseEaseOut = FlippedCurve(easeOut);')
    ..writeln('  static const reverseDrawer = FlippedCurve(easeDrawer);')
    ..writeln('}')
    ..writeln()
    ..writeln('abstract final class AtFonts {')
    ..writeln('  static const sans = "Geist";')
    ..writeln('  static const mono = "GeistMono";')
    ..writeln('}');

  File(args[1]).writeAsStringSync(out.toString());
  stdout.writeln('wrote ${args[1]} (${values.length} tokens)');
}
