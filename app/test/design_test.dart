import 'package:flutter/foundation.dart'
    show TargetPlatform, debugDefaultTargetPlatformOverride;
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' show MaterialApp;
import 'package:redil/design/native_overlay.dart';
import 'package:redil/design/style.dart';
import 'package:redil/design/tokens.dart';

Widget _app(Widget child, {bool highContrast = false}) => MediaQuery(
      data: MediaQueryData(highContrast: highContrast),
      child: MaterialApp(
        debugShowCheckedModeBanner: false,
        home: Directionality(textDirection: TextDirection.ltr, child: child),
      ),
    );

void _expectNoBorderRadius(Finder root) {
  for (final element in find.descendant(of: root, matching: find.byType(Container)).evaluate()) {
    final widget = element.widget as Container;
    if (widget.decoration case final BoxDecoration dec) {
      expect(dec.borderRadius, isNull);
    }
    if (widget.foregroundDecoration case final BoxDecoration dec) {
      expect(dec.borderRadius, isNull);
    }
  }
  for (final element in find.descendant(of: root, matching: find.byType(DecoratedBox)).evaluate()) {
    final widget = element.widget as DecoratedBox;
    if (widget.decoration case final BoxDecoration dec) {
      expect(dec.borderRadius, isNull);
    }
  }
}

void main() {
  tearDown(() {
    AtColors.current = AtPalette.light;
    debugDefaultTargetPlatformOverride = null;
  });

  testWidgets('AtButton is square with exact AtColors', (tester) async {
    await tester.pumpWidget(
      _app(
        Column(
          children: [
            AtButton(label: 'Go', onPressed: () {}),
            AtButton(label: 'Ghost', look: ButtonLook.ghost, onPressed: () {}),
            const AtButton(label: 'Disabled'),
          ],
        ),
      ),
    );

    final primary = find.widgetWithText(AtButton, 'Go');
    _expectNoBorderRadius(primary);
    final primaryBox = tester.widget<Container>(
      find.descendant(of: primary, matching: find.byType(Container)),
    );
    expect(primaryBox.color ?? (primaryBox.decoration as BoxDecoration?)?.color, AtColors.acc);

    final ghost = find.widgetWithText(AtButton, 'Ghost');
    _expectNoBorderRadius(ghost);
    final ghostBox = tester.widget<Container>(
      find.descendant(of: ghost, matching: find.byType(Container)),
    );
    final ghostDec = (ghostBox.decoration ?? ghostBox.foregroundDecoration) as BoxDecoration?;
    expect(ghostDec?.border, isNotNull);
  });

  testWidgets('CodeTile is square with exact AtColors.tile', (tester) async {
    await tester.pumpWidget(_app(const CodeTile('echo hi', label: 'cmd')));
    final tile = find.byType(CodeTile);
    _expectNoBorderRadius(tile);
    final box = tester.widget<Container>(
      find.descendant(of: tile, matching: find.byType(Container)).first,
    );
    expect(box.color ?? (box.decoration as BoxDecoration?)?.color, AtColors.tile);
  });

  testWidgets('AtSwitch is square with exact AtColors', (tester) async {
    await tester.pumpWidget(_app(AtSwitch(label: 'Toggle', value: true, onChanged: (_) {})));
    final sw = find.byType(AtSwitch);
    _expectNoBorderRadius(sw);
    final track = tester.widget<AnimatedContainer>(
      find.descendant(of: sw, matching: find.byType(AnimatedContainer)),
    );
    final dec = track.decoration as BoxDecoration?;
    expect(dec?.borderRadius, isNull);
    expect(dec?.color, AtColors.acc);
  });

  testWidgets('StatusDot preserves yellow #ffd400 with dark ink for blocked', (tester) async {
    await tester.pumpWidget(_app(const StatusDot(blocked: true)));
    final dot = tester.widget<Container>(
      find.descendant(of: find.byType(StatusDot), matching: find.byType(Container)),
    );
    final dec = dot.decoration! as BoxDecoration;
    expect(dec.color, const Color(0xFFFFD400));
    expect(dec.border, isNotNull);
  });

  for (final platform in const [TargetPlatform.macOS, TargetPlatform.iOS]) {
    testWidgets('Native overlays render LiquidGlassSurface on $platform and disable blur in highContrast', (tester) async {
      debugDefaultTargetPlatformOverride = platform;
      try {
        for (final overlay in <Widget>[
          const NativeOverlaySurface(child: Text('overlay')),
          const NativeSheetSurface(child: Text('sheet')),
          const NativeMenuSurface(child: Text('menu')),
        ]) {
          await tester.pumpWidget(_app(overlay));
          expect(find.byType(LiquidGlassSurface), findsOneWidget);
          expect(find.byType(M3ExpressiveSurface), findsNothing);
          expect(find.byType(BackdropFilter), findsOneWidget);
          expect(
            find.descendant(of: find.byType(LiquidGlassSurface), matching: find.byType(RepaintBoundary)),
            findsWidgets,
          );

          await tester.pumpWidget(_app(overlay, highContrast: true));
          expect(find.byType(LiquidGlassSurface), findsOneWidget);
          expect(find.byType(BackdropFilter), findsNothing);
        }
      } finally {
        debugDefaultTargetPlatformOverride = null;
      }
    });
  }

  testWidgets('Native overlays render M3ExpressiveSurface with zero BackdropFilter on Android', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    try {
      for (final overlay in <Widget>[
        const NativeOverlaySurface(child: Text('overlay')),
        const NativeSheetSurface(child: Text('sheet')),
        const NativeMenuSurface(child: Text('menu')),
      ]) {
        await tester.pumpWidget(_app(overlay));
        expect(find.byType(M3ExpressiveSurface), findsOneWidget);
        expect(find.byType(LiquidGlassSurface), findsNothing);
        expect(find.byType(BackdropFilter), findsNothing);
        final surfaceBox = tester.widget<Container>(
          find.descendant(of: find.byType(M3ExpressiveSurface), matching: find.byType(Container)).first,
        );
        final dec = surfaceBox.decoration! as BoxDecoration;
        expect(dec.color, AtColors.paper);
      }
    } finally {
      debugDefaultTargetPlatformOverride = null;
    }
  });
}
