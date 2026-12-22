import 'dart:async';

import 'package:redil/design/glass.dart';
import 'package:redil/design/pane.dart';
import 'package:redil/design/style.dart';
import 'package:redil/design/tokens.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

Widget _app(Widget child) => MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: ThemeData(fontFamily: AtFonts.sans, useMaterial3: false),
      home: child,
    );

void _window(WidgetTester tester, Size size) {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  addTearDown(() => atPaneDocked.value = false);
}

void main() {
  setUp(() => TestWidgetsFlutterBinding.ensureInitialized());

  testWidgets('a sheet becomes a 480 pane on the right of an expanded window', (tester) async {
    _window(tester, const Size(1203, 752));
    late BuildContext ctx;
    await tester.pumpWidget(_app(Builder(builder: (c) {
      ctx = c;
      return const SizedBox.expand();
    })));
    unawaited(atSheet<void>(context: ctx, builder: (_) => const SheetSurface(child: Text('pane'))));
    await tester.pumpAndSettle();

    final label = tester.widget<RichText>(
      find.descendant(of: find.byType(SheetSurface), matching: find.byType(RichText)),
    );
    expect(label.text.style?.decoration, anyOf(isNull, TextDecoration.none));

    final pane = tester.getRect(find.byType(SheetSurface));
    expect(pane.width, AtSizes.paneW, reason: 'the pane is 480 wide');
    expect(pane.right, 1203 - 12, reason: 'it floats 12px from the window edge');
    expect(pane.left, 1203 - 12 - AtSizes.paneW);
    expect(pane.height, 752 - 24, reason: 'a floating pane keeps a 12px vertical margin');
    expect(find.byType(AtGlass), findsOneWidget, reason: 'docked pane is framed in floating Liquid Glass');
    expect(atPaneDocked.value, isTrue, reason: 'the screen gives up the column');

    Navigator.of(ctx).pop();
    await tester.pumpAndSettle();
    expect(atPaneDocked.value, isFalse, reason: 'and takes it back');
  });

  testWidgets('the same call is a bottom sheet on a phone', (tester) async {
    _window(tester, const Size(412, 915));
    late BuildContext ctx;
    await tester.pumpWidget(_app(Builder(builder: (c) {
      ctx = c;
      return const SizedBox.expand();
    })));
    unawaited(atSheet<void>(context: ctx, builder: (_) => const SheetSurface(child: Text('sheet'))));
    await tester.pumpAndSettle();

    final sheet = tester.getRect(find.byType(SheetSurface));
    expect(sheet.width, 412);
    expect(sheet.bottom, 915);
    expect(sheet.height, lessThan(915), reason: 'it grows from the foot');
    expect(atPaneDocked.value, isFalse, reason: 'a sheet covers; it does not take a column');
  });

  testWidgets('a docked surface drops the grab bar and the top edge', (tester) async {
    Widget surface({required bool docked}) => Directionality(
          textDirection: TextDirection.ltr,
          child: AtPaneScope(docked: docked, child: const SheetSurface(child: Text('x'))),
        );

    await tester.pumpWidget(surface(docked: true));
    expect(find.descendant(of: find.byType(SheetSurface), matching: find.byType(AtM3eSurface)), findsNothing,
        reason: 'the pane owns the glass frame and the edge');

    await tester.pumpWidget(surface(docked: false));
    expect(find.descendant(of: find.byType(SheetSurface), matching: find.byType(AtM3eSurface)), findsOneWidget,
        reason: 'a sheet keeps its detached M3E surface and grab bar');
    expect(tester.widget<AtM3eSurface>(find.byType(AtM3eSurface)).grabHandle, isTrue);
  });

  testWidgets('a screen beside a docked pane keeps the rest of the window', (tester) async {
    _window(tester, const Size(1203, 752));
    atPaneDocked.value = true;
    await tester.pumpWidget(_app(const AtPaneSeat(key: Key('seat'), child: SizedBox.expand(key: Key('content')))));
    await tester.pumpAndSettle();
    expect(tester.getSize(find.byKey(const Key('seat'))), const Size(1203, 752));
    expect(tester.getSize(find.byKey(const Key('content'))).width, 1203 - AtSizes.paneW,
        reason: 'the content keeps what the pane does not take');
  });

  testWidgets('a medium window is one column, so nothing is given up there', (tester) async {
    _window(tester, const Size(820, 1180));
    atPaneDocked.value = true;
    await tester.pumpWidget(_app(const AtPaneSeat(child: SizedBox.expand(key: Key('content')))));
    await tester.pumpAndSettle();
    expect(tester.getSize(find.byKey(const Key('content'))).width, 820);
  });

  testWidgets('a wide but short window keeps the bottom sheet', (tester) async {
    _window(tester, const Size(1040, 480));
    late BuildContext ctx;
    await tester.pumpWidget(_app(Builder(builder: (c) {
      ctx = c;
      return const SizedBox.expand();
    })));
    unawaited(atSheet<void>(context: ctx, builder: (_) => const SheetSurface(child: Text('sheet'))));
    await tester.pumpAndSettle();

    final sheet = tester.getRect(find.byType(SheetSurface));
    expect(sheet.bottom, 480, reason: 'it comes up from the foot');
    expect(sheet.width, AtSizes.colMax, reason: 'on the one column a short window keeps');
    expect(atPaneDocked.value, isFalse, reason: 'no column is given up');
  });
}
