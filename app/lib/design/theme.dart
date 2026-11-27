/// Appearance (decision BZ): resolves the setting against the phone's own
/// brightness into the palette in force, and redraws the app when it changes.
library;

import 'package:at_native/at_native.dart' show TerminalPalette, useTerminalPalette;
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../state/settings.dart';
import 'tokens.dart';

/// The palette [choice] means while the phone is [platform].
AtPalette paletteFor(ThemeChoice choice, Brightness platform) => switch (choice) {
      ThemeChoice.light => AtPalette.light,
      ThemeChoice.dark => AtPalette.dark,
      ThemeChoice.system => platform == Brightness.dark ? AtPalette.dark : AtPalette.light,
    };

/// Puts the palette in force into [AtColors], then builds [builder] under it,
/// so even the app's root reads the new colours.
///
/// Colours are read straight from `AtColors` in a few hundred places, so a
/// change marks every element to rebuild and every render object to repaint,
/// as a hot reload does: state, scroll positions and open sheets stay, and
/// painters that read a colour in `paint` pick up the new one.
///
/// The status and navigation bars are declared as an [AnnotatedRegion] rather
/// than set once: `MaterialApp` sets them on every build from its own
/// `ThemeData` (always light here), which put dark icons on the dark palette.
/// The region is applied after each frame's build, so it has the last word.
class AtTheme extends StatefulWidget {
  const AtTheme({required this.choice, required this.builder, super.key});

  final ThemeChoice choice;
  final WidgetBuilder builder;

  @override
  State<AtTheme> createState() => _AtThemeState();
}

class _AtThemeState extends State<AtTheme> with WidgetsBindingObserver {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _apply(redraw: false);
  }

  @override
  void didUpdateWidget(AtTheme old) {
    super.didUpdateWidget(old);
    if (old.choice != widget.choice) _apply(redraw: true);
  }

  @override
  void didChangePlatformBrightness() => _apply(redraw: true);

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  void _apply({required bool redraw}) {
    final platform = WidgetsBinding.instance.platformDispatcher.platformBrightness;
    final palette = paletteFor(widget.choice, platform);
    if (identical(palette, AtColors.current) && redraw) return;
    AtColors.current = palette;
    final dark = identical(palette, AtPalette.dark);
    useTerminalPalette(dark ? TerminalPalette.dark : TerminalPalette.light);
    if (!redraw || !mounted) return;
    // The bars' region is built here, and a phone brightness change reaches
    // this state without a new widget.
    setState(() {});
    void rebuild(Element e) {
      e.markNeedsBuild();
      e.visitChildren(rebuild);
    }
    (context as Element).visitChildren(rebuild);
    void repaint(RenderObject r) {
      r.markNeedsPaint();
      r.visitChildren(repaint);
    }
    for (final view in RendererBinding.instance.renderViews) {
      repaint(view);
    }
  }

  @override
  Widget build(BuildContext context) => AnnotatedRegion<SystemUiOverlayStyle>(
        value: systemBarsFor(AtColors.current),
        child: widget.builder(context),
      );
}

/// The status and navigation bars over [palette]: transparent status bar, and
/// icons that read on the palette's background.
SystemUiOverlayStyle systemBarsFor(AtPalette palette) {
  final dark = identical(palette, AtPalette.dark);
  return SystemUiOverlayStyle(
    statusBarColor: const Color(0x00000000),
    statusBarIconBrightness: dark ? Brightness.light : Brightness.dark,
    statusBarBrightness: dark ? Brightness.dark : Brightness.light,
    systemNavigationBarColor: palette.bg,
    systemNavigationBarIconBrightness: dark ? Brightness.light : Brightness.dark,
  );
}
