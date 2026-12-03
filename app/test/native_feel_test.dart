// How the app behaves as a phone app: the system's insets and bars, touch, text
// fields (docs/UI_AUDIT.md section 3).
import 'package:agent_terminal/app.dart';
import 'package:agent_terminal/design/layout.dart';
import 'package:agent_terminal/design/style.dart';
import 'package:agent_terminal/design/theme.dart';
import 'package:agent_terminal/design/tokens.dart';
import 'package:agent_terminal/native/fake_at_native.dart';
import 'package:agent_terminal/pairing/pair_store.dart';
import 'package:agent_terminal/pairing/pairing_service.dart';
import 'package:agent_terminal/screens/attach_menu.dart';
import 'package:agent_terminal/screens/camera_view.dart';
import 'package:agent_terminal/screens/composer.dart';
import 'package:agent_terminal/screens/connect.dart';
import 'package:agent_terminal/screens/home.dart';
import 'package:agent_terminal/screens/media_sheet.dart';
import 'package:agent_terminal/screens/photo_viewer.dart';
import 'package:agent_terminal/screens/question_controls.dart';
import 'package:agent_terminal/state/app_state.dart';
import 'package:agent_terminal/state/settings.dart';
import 'package:flutter/services.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'support/app_harness.dart';
import 'support/fake_gateway.dart';
import 'support/screen_helpers.dart';
import 'support/worst_case.dart';

/// A phone whose navigation bar is three buttons, 48dp tall.
void _threeButtons(WidgetTester tester) {
  phone(tester);
  tester.view.padding = const FakeViewPadding(top: 40, bottom: 48);
  tester.view.viewPadding = const FakeViewPadding(top: 40, bottom: 48);
}

Widget _app(Widget home) => MaterialApp(debugShowCheckedModeBanner: false, home: Material(child: home));

Finder _button(String label) => find.ancestor(of: find.text(label), matching: find.byType(AtButton));

Widget _homeOf(AppState state, {VoidCallback? onHomeMenu}) => HomeScreen(
      state: state,
      onOpenWorkspace: (_) {},
      onWorkspaceMenu: (_) {},
      onOpenQuestion: (_, _) {},
      onOpenAgent: (_) {},
      onHomeMenu: onHomeMenu ?? () {},
      onSettings: () {},
      onRetry: () {},
      onPairAgain: () {},
    );

void main() {
  setUp(() => FlutterLocalNotificationsPlatform.instance = NoShade());

  testWidgets("a sheet's last row stays above the navigation bar", (tester) async {
    _threeButtons(tester);
    await tester.pumpWidget(_app(Builder(
      builder: (context) => TextButton(onPressed: () => showAttachMenu(context), child: const Text('open')),
    )));
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    expect(tester.getRect(find.byType(SheetSurface)).bottom, 915);
    expect(tester.getRect(find.text('Files')).bottom, lessThanOrEqualTo(915 - 48));
  });

  testWidgets("Home's offline buttons stay above the navigation bar", (tester) async {
    _threeButtons(tester);
    await tester.pumpWidget(_app(_homeOf(worstState(connection: Connection.offline))));
    await tester.pump(const Duration(seconds: 1));
    for (final label in ['Pair again', 'Retry']) {
      expect(tester.getRect(_button(label)).bottom, lessThanOrEqualTo(915 - 48), reason: label);
    }
  });

  testWidgets('past the end a list stretches, with no glow', (tester) async {
    phone(tester);
    await tester.pumpWidget(MaterialApp(
      theme: atThemeData(AtPalette.light),
      scrollBehavior: const AtScrollBehavior(),
      home: Material(child: ListView(children: const [SizedBox(height: 2000)])),
    ));
    final gesture = await tester.startGesture(const Offset(200, 300));
    await gesture.moveBy(const Offset(0, 200));
    await tester.pump();
    expect(find.byType(StretchingOverscrollIndicator), findsOneWidget);
    expect(find.byType(GlowingOverscrollIndicator), findsNothing);
    await gesture.up();
    await tester.pumpAndSettle();
  });

  testWidgets("the app's lists stretch, and Material's own widgets take the dark palette", (tester) async {
    phone(tester);
    stubPlugins(tester);
    addTearDown(() => AtColors.current = AtPalette.light);
    final gateway = await tester.runAsync(FakeGateway.start);
    final native = FakeAtNative(forwardTarget: ('127.0.0.1', gateway!.port));
    addTearDown(() async {
      native.dispose();
      await gateway.stop();
    });
    await tester.pumpWidget(AgentTerminalApp(
      native: native,
      pairStore: MemoryPairStore(pairing(gateway.port)),
      settingsStore: MemorySettingsStore(const Settings(theme: ThemeChoice.dark)),
      screenLight: TestLight(),
    ));
    for (var i = 0; i < 100 && find.byType(HomeScreen).evaluate().isEmpty; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
      await tester.pump();
    }
    final home = tester.element(find.byType(HomeScreen));
    expect(ScrollConfiguration.of(home), isA<AtScrollBehavior>());
    expect(Theme.of(home).colorScheme.brightness, Brightness.dark);
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 30));
  });

  for (final screen in <(String, Future<void> Function(BuildContext), Brightness)>[
    ('the photo viewer', (c) => showPhotoViewer(c, [null], 0), Brightness.light),
    ('the camera', openCamera, Brightness.light),
  ]) {
    testWidgets('over ${screen.$1}, black or ink, the status bar icons are light', (tester) async {
      _threeButtons(tester);
      await tester.pumpWidget(MaterialApp(
        home: AnnotatedRegion<SystemUiOverlayStyle>(
          value: systemBarsFor(AtPalette.light),
          child: Material(
            child: Builder(builder: (context) => TextButton(onPressed: () => screen.$2(context), child: const Text('open'))),
          ),
        ),
      ));
      await tester.pump();
      expect(SystemChrome.latestStyle?.statusBarIconBrightness, Brightness.dark);
      expect(SystemChrome.latestStyle?.systemNavigationBarContrastEnforced, isFalse);
      await tester.tap(find.text('open'));
      for (var i = 0; i < 5; i++) {
        await tester.pump(const Duration(milliseconds: 200));
      }
      expect(SystemChrome.latestStyle?.statusBarIconBrightness, screen.$3);
      expect(SystemChrome.latestStyle?.systemNavigationBarContrastEnforced, isFalse);
    });
  }

  testWidgets('a quick tap in a list still presses the control all the way in', (tester) async {
    phone(tester);
    var taps = 0;
    await tester.pumpWidget(_app(ListView(children: [
      Pressable(onTap: () => taps++, child: const SizedBox(height: 64)),
    ])));
    double scale() => tester
        .widget<ScaleTransition>(find.descendant(of: find.byType(Pressable), matching: find.byType(ScaleTransition)))
        .scale
        .value;

    for (var tap = 1; tap <= 2; tap++) {
      await tester.tap(find.byType(Pressable));
      await tester.pump();
      expect(taps, tap);
      await tester.pump(const Duration(milliseconds: 60));
      expect(scale(), lessThan(0.99));
      await tester.pumpAndSettle();
      expect(scale(), 1);
    }
  });

  testWidgets('a press a scroll takes over lets go at once', (tester) async {
    phone(tester);
    await tester.pumpWidget(_app(ListView(children: [
      Pressable(onTap: () {}, child: const SizedBox(height: 64)),
      const SizedBox(height: 2000),
    ])));
    final gesture = await tester.startGesture(tester.getCenter(find.byType(Pressable)));
    await tester.pump(const Duration(milliseconds: 150));
    await tester.pump(const Duration(milliseconds: 150));
    await gesture.moveBy(const Offset(0, -80));
    await tester.pumpAndSettle();
    final scale = tester.widget<ScaleTransition>(
        find.descendant(of: find.byType(Pressable), matching: find.byType(ScaleTransition), skipOffstage: false));
    expect(scale.scale.value, 1);
    await gesture.up();
  });

  testWidgets("holding a button inside selectable text selects nothing", (tester) async {
    phone(tester);
    String? selected;
    await tester.pumpWidget(_app(SelectionArea(
      onSelectionChanged: (content) => selected = content?.plainText,
      child: Column(children: [AtButton(label: 'retry', onPressed: () {})]),
    )));
    await tester.longPress(find.text('retry'));
    await tester.pumpAndSettle();
    expect(selected ?? '', isEmpty);
  });

  testWidgets("Home's start command is held to be copied, not to open its menu", (tester) async {
    phone(tester);
    var menus = 0;
    await tester.pumpWidget(_app(_homeOf(
      reduce(worstState(more: 0), worstEvent({'type': 'fleet', 'revision': 99, 'workspaces': <Object?>[]})),
      onHomeMenu: () => menus++,
    )));
    await tester.pump(const Duration(seconds: 1));
    await tester.longPress(find.textContaining('workspace create'));
    await tester.pumpAndSettle();
    expect(find.byType(AdaptiveTextSelectionToolbar), findsOneWidget);
    expect(menus, 0);
  });

  testWidgets('prose fields start sentences with a capital, and the pairing link gets a link keyboard', (tester) async {
    phone(tester);
    await tester.pumpWidget(_app(Column(children: [
      ReplyField(live: true, onSend: (_) {}),
      ComposerRow(controller: TextEditingController(), focus: FocusNode(), enter: const SizedBox(), hint: 'Reply to the goal'),
    ])));
    final fields = tester.widgetList<TextField>(find.byType(TextField)).toList();
    expect(fields, hasLength(2));
    for (final field in fields) {
      expect(field.textCapitalization, TextCapitalization.sentences);
    }
    await tester.pumpWidget(_app(ConnectScreen(
      pair: (_) async => const PairFailed(PairProblemKind.notACode),
      initial: ConnectState.notcode,
    )));
    await tester.pump(const Duration(seconds: 1));
    expect(tester.widget<TextField>(find.byType(TextField)).keyboardType, TextInputType.url);
  });

  testWidgets("a landscape phone keeps the + menu and the picker on the screen's column", (tester) async {
    tester.view.physicalSize = const Size(915, 412);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    stubPlugins(tester);
    await tester.pumpWidget(_app(Builder(
      builder: (context) => Column(children: [
        TextButton(onPressed: () => showAttachMenu(context), child: const Text('menu')),
        TextButton(onPressed: () => openMediaSheet(context, attached: const []), child: const Text('media')),
      ]),
    )));
    await tester.tap(find.text('menu'));
    await tester.pumpAndSettle();
    expect(tester.getSize(find.byType(SheetSurface)).width, AtSizes.colMax);
    await tester.tapAt(const Offset(10, 10));
    await tester.pumpAndSettle();
    await tester.tap(find.text('media'));
    await tester.pump(const Duration(seconds: 1));
    await tester.pump(const Duration(seconds: 1));
    expect(tester.getSize(find.byType(MediaSheet)).width, AtSizes.colMax);
  });

  testWidgets('an expanded window docks the + menu on the right', (tester) async {
    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(_app(Builder(
      builder: (context) => TextButton(onPressed: () => showAttachMenu(context), child: const Text('menu')),
    )));
    await tester.tap(find.text('menu'));
    await tester.pumpAndSettle();
    final menu = tester.getRect(find.text('Files'));
    expect(menu.left, greaterThan(1280 - atPaneWidth(1280)));
  });
}
