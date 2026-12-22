import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' show MaterialApp;
import 'package:redil/design/glass.dart';
import 'package:redil/design/style.dart';
import 'package:redil/design/tokens.dart';

Widget _app(Widget child, {bool highContrast = false}) => MediaQuery(
      data: MediaQueryData(highContrast: highContrast),
      child: MaterialApp(
        debugShowCheckedModeBanner: false,
        home: Directionality(textDirection: TextDirection.ltr, child: child),
      ),
    );

void main() {
  tearDown(() => AtColors.current = AtPalette.light);

  test('AtGlassRadii defines the locked Refraction radii', () {
    expect(AtGlassRadii.pill, 999.0);
    expect(AtGlassRadii.sheet, 28.0);
    expect(AtGlassRadii.chrome, 24.0);
    expect(AtGlassRadii.region, 22.0);
    expect(AtGlassRadii.menu, 24.0);
    expect(AtGlassRadii.card, 18.0);
    expect(AtGlassRadii.control, 14.0);
    expect(AtGlassRadii.chip, 999.0);
  });

  test('AtGlassTokens adapts to AtColors.current light and dark palettes', () {
    AtColors.current = AtPalette.light;
    expect(AtGlassTokens.isDark, isFalse);
    final lightFill = AtGlassTokens.glassFill();
    expect(lightFill.a, closeTo(0.68, 0.02));
    expect(AtGlassTokens.glassFill(highContrast: true), AtPalette.light.paper);
    expect(AtGlassTokens.ambientShadow().length, 2);

    AtColors.current = AtPalette.dark;
    expect(AtGlassTokens.isDark, isTrue);
    final darkFill = AtGlassTokens.glassFill();
    expect(darkFill.a, closeTo(0.66, 0.02));
    expect(AtGlassTokens.glassFill(highContrast: true), AtPalette.dark.paper);
    expect(AtGlassTokens.specularRim(), const Color.fromRGBO(255, 255, 255, 0.12));
  });

  testWidgets('AtGlass uses BackdropFilter normally and disables blur in highContrast', (tester) async {
    await tester.pumpWidget(_app(const AtGlass(child: Text('glass'))));
    expect(find.byType(RepaintBoundary), findsWidgets);
    expect(find.byType(ClipRRect), findsOneWidget);
    expect(find.byType(BackdropFilter), findsOneWidget);

    await tester.pumpWidget(_app(const AtGlass(child: Text('glass')), highContrast: true));
    expect(find.byType(BackdropFilter), findsNothing);
    expect(find.byType(ClipRRect), findsOneWidget);
  });

  testWidgets('AtM3eSurface renders optional grab handle pill', (tester) async {
    await tester.pumpWidget(_app(const AtM3eSurface(grabHandle: true, child: Text('sheet'))));
    expect(find.byType(ClipRRect), findsOneWidget);
    expect(find.text('sheet'), findsOneWidget);
    expect(
      find.byWidgetPredicate((w) => w is SizedBox && w.width == 36 && w.height == 4),
      findsOneWidget,
    );

    await tester.pumpWidget(_app(const AtM3eSurface(grabHandle: false, child: Text('menu'))));
    expect(
      find.byWidgetPredicate((w) => w is SizedBox && w.width == 36 && w.height == 4),
      findsNothing,
    );
  });

  testWidgets('AtButton uses M3E pill radius and preserves brand orange/dark ink', (tester) async {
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

    final primaryBox = tester.widget<Container>(
      find.descendant(of: find.widgetWithText(AtButton, 'Go'), matching: find.byType(Container)),
    );
    final primaryDec = primaryBox.decoration! as BoxDecoration;
    expect(primaryDec.color, AtColors.acc);
    expect(primaryDec.borderRadius, BorderRadius.circular(AtGlassRadii.pill));

    final ghostBox = tester.widget<Container>(
      find.descendant(of: find.widgetWithText(AtButton, 'Ghost'), matching: find.byType(Container)),
    );
    final ghostDec = ghostBox.decoration! as BoxDecoration;
    expect(ghostDec.borderRadius, BorderRadius.circular(AtGlassRadii.pill));
    expect(ghostDec.border, isNotNull);
  });

  testWidgets('CodeTile uses 16px rounded corners', (tester) async {
    await tester.pumpWidget(_app(const CodeTile('echo hi', label: 'cmd')));
    final box = tester.widget<Container>(
      find.descendant(of: find.byType(CodeTile), matching: find.byType(Container)),
    );
    final dec = box.decoration! as BoxDecoration;
    expect(dec.borderRadius, BorderRadius.circular(16));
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
}
