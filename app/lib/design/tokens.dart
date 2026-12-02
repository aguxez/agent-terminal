// GENERATED from the Open Design project tokens.css by tool/gen_tokens.dart.
// Do not edit by hand: change tokens.css and regenerate.
//
// ignore_for_file: constant_identifier_names

import "dart:ui" show Color;
import "package:flutter/animation.dart" show Cubic, FlippedCurve;

/// One theme's colours (decision BZ): light, and dark from tokens.css's
/// `:root[data-theme="dark"]` block.
final class AtPalette {
  const AtPalette({
    required this.bg,
    required this.tile,
    required this.paper,
    required this.line,
    required this.ink,
    required this.ink2,
    required this.inkSoft,
    required this.inkHover,
    required this.mu,
    required this.muInv,
    required this.dim,
    required this.acc,
    required this.accHover,
    required this.accInk,
    required this.accText,
    required this.need,
    required this.needInk,
    required this.stWorking,
    required this.stDone,
    required this.stIdle,
    required this.stFailed,
    required this.scrim,
  });

  final Color bg;
  final Color tile;
  final Color paper;
  final Color line;
  final Color ink;
  final Color ink2;
  final Color inkSoft;
  final Color inkHover;
  final Color mu;
  final Color muInv;
  final Color dim;
  final Color acc;
  final Color accHover;
  final Color accInk;
  final Color accText;
  final Color need;
  final Color needInk;
  final Color stWorking;
  final Color stDone;
  final Color stIdle;
  final Color stFailed;
  final Color scrim;

  static const light = AtPalette(
    bg: Color(0xFFECEBE8),
    tile: Color(0xFFF7F6F3),
    paper: Color(0xFFFBFAF8),
    line: Color(0xFFDAD9D4),
    ink: Color(0xFF141414),
    ink2: Color(0xFF2A2A28),
    inkSoft: Color(0xFF3A3A37),
    inkHover: Color(0xFF000000),
    mu: Color(0xFF64635E),
    muInv: Color(0xFFA9A8A3),
    dim: Color(0xFFB4B3AE),
    acc: Color(0xFFFF4A1C),
    accHover: Color(0xFFFF6236),
    accInk: Color(0xFF141414),
    accText: Color(0xFFB93000),
    need: Color(0xFFFFD400),
    needInk: Color(0xFF141414),
    stWorking: Color(0xFF2F5FB8),
    stDone: Color(0xFF1F7543),
    stIdle: Color(0xFF64635E),
    stFailed: Color(0xFFB3123A),
    scrim: Color(0x2E141414),
  );

  static const dark = AtPalette(
    bg: Color(0xFF121211),
    tile: Color(0xFF1B1B19),
    paper: Color(0xFF20201E),
    line: Color(0xFF33332F),
    ink: Color(0xFFECEBE8),
    ink2: Color(0xFFD4D3CE),
    inkSoft: Color(0xFFBDBCB6),
    inkHover: Color(0xFFFFFFFF),
    mu: Color(0xFF94938D),
    muInv: Color(0xFF64635E),
    dim: Color(0xFF55544F),
    acc: Color(0xFFFF4A1C),
    accHover: Color(0xFFFF6236),
    accInk: Color(0xFF141414),
    accText: Color(0xFFFF7A52),
    need: Color(0xFFFFD400),
    needInk: Color(0xFF141414),
    stWorking: Color(0xFF6E9CF0),
    stDone: Color(0xFF4CB87A),
    stIdle: Color(0xFF94938D),
    stFailed: Color(0xFFF2607F),
    scrim: Color(0x80000000),
  );
}

/// The palette in force. `AtTheme` (design/theme.dart) sets it and rebuilds
/// the tree when it changes, so a read in `build` or `paint` is current.
abstract final class AtColors {
  static AtPalette current = AtPalette.light;

  static Color get bg => current.bg;
  static Color get tile => current.tile;
  static Color get paper => current.paper;
  static Color get line => current.line;
  static Color get ink => current.ink;
  static Color get ink2 => current.ink2;
  static Color get inkSoft => current.inkSoft;
  static Color get inkHover => current.inkHover;
  static Color get mu => current.mu;
  static Color get muInv => current.muInv;
  static Color get dim => current.dim;
  static Color get acc => current.acc;
  static Color get accHover => current.accHover;
  static Color get accInk => current.accInk;
  static Color get accText => current.accText;
  static Color get need => current.need;
  static Color get needInk => current.needInk;
  static Color get stWorking => current.stWorking;
  static Color get stDone => current.stDone;
  static Color get stIdle => current.stIdle;
  static Color get stFailed => current.stFailed;
  static Color get scrim => current.scrim;
}

abstract final class AtType {
  static const textMicro = 9.5;
  static const textLabel = 10.5;
  static const textMonoSm = 11.5;
  static const textMono = 12.5;
  static const textSm = 14.0;
  static const textUi = 15.0;
  static const textBody = 16.0;
  static const textLg = 18.0;
  static const textXl = 22.0;
  static const text2xl = 26.0;
  static const weightLight = 300;
  static const weightRegular = 400;
  static const weightMedium = 500;
  static const leadingTight = 1.15;
  static const leadingUi = 1.3;
  static const leadingBody = 1.55;
  static const leadingMono = 1.5;
  static const trackingDisplay = -0.025;
  static const trackingTitle = -0.02;
  static const trackingUi = -0.01;
  static const trackingLabel = 0.02;
  static const trackingCaps = 0.04;
}

abstract final class AtSpace {
  static const space1 = 4.0;
  static const space2 = 8.0;
  static const space3 = 12.0;
  static const space4 = 16.0;
  static const space5 = 20.0;
  static const space6 = 24.0;
  static const spaceHalf = 2.0;
  static const edgeHome = 18.0;
  static const edgeSheet = 20.0;
  static const edgeInput = 12.0;
  static const edgeSeam = 12.0;
}

abstract final class AtSizes {
  static const colMax = 720.0;
  static const paneW = 480.0;
  static const paneWMin = 320.0;
  static const paneFrac = 0.4;
  static const msgYouMax = 480.0;
  static const hit = 44.0;
  static const tileSize = 50.0;
  static const glyphSize = 24.0;
  static const rowMin = 64.0;
  static const btnH = 48.0;
  static const optH = 52.0;
  static const paneRowH = 56.0;
  static const keyH = 44.0;
  static const mark = 6.0;
  static const dot = 8.0;
}

abstract final class AtMotion {
  static const tPress = Duration(milliseconds: 120);
  static const tEnter = Duration(milliseconds: 260);
  static const tExit = Duration(milliseconds: 180);
  static const tFade = Duration(milliseconds: 200);
  static const tClose = Duration(milliseconds: 220);
  static const tFlip = Duration(milliseconds: 240);
  static const tHold = Duration(milliseconds: 450);
  static const tStateIn = Duration(milliseconds: 900);
  static const tStateOut = Duration(milliseconds: 600);
  static const tStagger = Duration(milliseconds: 30);
  static const tVoiceOn = Duration(milliseconds: 460);
  static const tVoiceStep = Duration(milliseconds: 8);
  static const tVoiceFall = Duration(milliseconds: 140);
  static const tVoiceCrest = Duration(milliseconds: 1100);
  static const easeOut = Cubic(0.23, 1.0, 0.32, 1.0);
  static const easeDrawer = Cubic(0.32, 0.72, 0.0, 1.0);
  static const easeInOut = Cubic(0.77, 0.0, 0.175, 1.0);
  static const easeIn = Cubic(0.68, 0.0, 0.77, 0.0);

  /// For a `reverseCurve`: Flutter runs it from 1 back to 0, so an unflipped
  /// ease-out would leave an exit standing still for its first half.
  static const reverseEaseOut = FlippedCurve(easeOut);
  static const reverseDrawer = FlippedCurve(easeDrawer);
}

abstract final class AtFonts {
  static const sans = "Geist";
  static const mono = "GeistMono";
}
