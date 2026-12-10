import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:redil/design/tokens.dart';
import 'package:redil/proto/messages.dart';
import 'package:redil/screens/desktop/desk_kbd.dart';
import 'package:redil/screens/desktop/desk_keys.dart';
import 'package:redil/screens/desktop/desk_menu.dart';
import 'package:redil/screens/desktop/desk_model.dart';
import 'package:redil/screens/desktop/desk_palette.dart';
import 'package:redil/screens/desktop/desk_tooltip.dart';
import 'package:redil/state/app_state.dart';

Widget _app(Widget child, {bool still = false}) => MaterialApp(
      builder: (context, app) => MediaQuery(
        data: MediaQuery.of(context).copyWith(disableAnimations: still),
        child: app ?? const SizedBox.shrink(),
      ),
      home: Material(color: AtColors.bg, child: child),
    );

void _size(WidgetTester tester, [Size size = const Size(1280, 800)]) {
  tester.view
    ..physicalSize = size
    ..devicePixelRatio = 1;
  addTearDown(tester.view.reset);
}

Future<TestGesture> _mouse(WidgetTester tester) async {
  final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
  await mouse.addPointer(location: const Offset(1, 1));
  addTearDown(mouse.removePointer);
  return mouse;
}

/// The context of the app's only page, to open overlays from.
Future<BuildContext> _page(WidgetTester tester, {bool still = false}) async {
  _size(tester);
  await tester.pumpWidget(_app(const SizedBox.expand(key: ValueKey('page')), still: still));
  return tester.element(find.byKey(const ValueKey('page')));
}

double _opacityOver(WidgetTester tester, Finder of) =>
    tester.widget<Opacity>(find.ancestor(of: of, matching: find.byType(Opacity)).first).opacity;

Finder get _tipScale => find.byKey(const ValueKey('desk-tip-scale'));
Finder get _menuScale => find.byKey(const ValueKey('desk-menu-scale'));

void main() {
  group('DeskKbd', () {
    test('names mod for the platform', () {
      expect(deskKeyLabels('mod K', platform: TargetPlatform.macOS), ['⌘', 'K']);
      expect(deskKeyLabels('mod K', platform: TargetPlatform.linux), ['Ctrl', 'K']);
      expect(deskKeyLabels('['), ['[']);
    });

    testWidgets('draws one cap a key, inverted without a ground', (tester) async {
      await tester.pumpWidget(_app(const Column(children: [DeskKbd('mod K'), DeskKbd('Esc', inverted: true)])));
      expect(find.text('Ctrl'), findsOneWidget);
      expect(find.text('K'), findsOneWidget);
      expect(tester.widget<Text>(find.text('K')).style?.color, AtColors.mu);
      expect(tester.widget<Text>(find.text('Esc')).style?.color, AtColors.muInv);
    });
  });

  group('DeskTooltip', () {
    Future<void> pumpTips(WidgetTester tester, {bool still = false}) async {
      _size(tester);
      await tester.pumpWidget(_app(
        const DeskTooltipGroup(
          child: Center(
            child: Row(
              mainAxisSize: MainAxisSize.min,
              spacing: 40,
              children: [
                DeskTooltip(message: 'First tip', keys: 'N', child: SizedBox.square(dimension: 40, key: ValueKey('a'))),
                DeskTooltip(message: 'Second tip', detail: 'more', child: SizedBox.square(dimension: 40, key: ValueKey('b'))),
              ],
            ),
          ),
        ),
        still: still,
      ));
    }

    final a = find.byKey(const ValueKey('a'));
    final b = find.byKey(const ValueKey('b'));

    testWidgets('waits for the first and opens the next at once while warm', (tester) async {
      await pumpTips(tester);
      final mouse = await _mouse(tester);
      await mouse.moveTo(tester.getCenter(a));
      await tester.pump(const Duration(milliseconds: 479));
      expect(find.text('First tip'), findsNothing);
      await tester.pump(const Duration(milliseconds: 1));
      await tester.pump();
      expect(_opacityOver(tester, find.text('First tip')), lessThan(1));
      await tester.pump(const Duration(milliseconds: 60));
      expect(_tipScale, findsOneWidget);
      expect(tester.widget<Transform>(_tipScale).alignment, Alignment.topCenter);
      await tester.pumpAndSettle();
      expect(_opacityOver(tester, find.text('First tip')), 1);

      await mouse.moveTo(tester.getCenter(b));
      await tester.pump();
      expect(find.text('First tip'), findsNothing);
      expect(_opacityOver(tester, find.text('Second tip')), 1);

      await mouse.moveTo(const Offset(1, 1));
      await tester.pump(const Duration(milliseconds: 401));
      await mouse.moveTo(tester.getCenter(a));
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.text('First tip'), findsNothing);
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pumpAndSettle();
      expect(find.text('First tip'), findsOneWidget);
    });

    testWidgets('only fades with reduced motion', (tester) async {
      await pumpTips(tester, still: true);
      final mouse = await _mouse(tester);
      await mouse.moveTo(tester.getCenter(a));
      await tester.pump(deskTipDelay);
      await tester.pump(const Duration(milliseconds: 40));
      expect(_opacityOver(tester, find.text('First tip')), inExclusiveRange(0, 1));
      expect(_tipScale, findsNothing);
      await tester.pumpAndSettle();
    });

    testWidgets('a press hides it, and a finger never opens it', (tester) async {
      await pumpTips(tester);
      final finger = await tester.startGesture(tester.getCenter(a));
      await tester.pump(const Duration(seconds: 1));
      expect(find.text('First tip'), findsNothing);
      await finger.up();

      final mouse = await _mouse(tester);
      await mouse.moveTo(tester.getCenter(a));
      await tester.pump(deskTipDelay);
      await tester.pumpAndSettle();
      expect(find.text('First tip'), findsOneWidget);
      await mouse.down(tester.getCenter(a));
      await tester.pump();
      expect(find.text('First tip'), findsNothing);
      await mouse.up();
      await tester.pump(deskTipWarm);
    });
  });

  group('showDeskMenu', () {
    final chosen = <String>[];
    setUp(chosen.clear);

    List<DeskMenuItem> items() => [
          const DeskMenuHeader('redil'),
          DeskMenuAction('Open', onSelected: () => chosen.add('open')),
          DeskMenuAction('Locked', disabled: true, onSelected: () => chosen.add('locked')),
          const DeskMenuSeparator(),
          DeskMenuAction('Copy path', note: '~/src/redil', onSelected: () => chosen.add('copy')),
        ];

    testWidgets('grows from the cursor, and from the far corner at an edge', (tester) async {
      final context = await _page(tester);
      for (final (at, origin) in [
        (const Offset(100, 100), Alignment.topLeft),
        (const Offset(1270, 100), Alignment.topRight),
        (const Offset(100, 790), Alignment.bottomLeft),
        (const Offset(1270, 790), Alignment.bottomRight),
      ]) {
        showDeskMenu(context, position: at, items: items()).ignore();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 60));
        expect(_opacityOver(tester, find.text('Open')), inExclusiveRange(0, 1));
        expect(tester.widget<Transform>(_menuScale).alignment, origin);
        await tester.pumpAndSettle();
        final box = tester.getRect(find.ancestor(of: find.text('Open'), matching: find.byType(IntrinsicWidth)));
        expect(box.right, lessThanOrEqualTo(1272));
        expect(box.bottom, lessThanOrEqualTo(792));
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await tester.pumpAndSettle();
        expect(find.text('Open'), findsNothing);
      }
    });

    testWidgets('is there at once from the keyboard, which skips the disabled item and wraps', (tester) async {
      final context = await _page(tester);
      showDeskMenu(context, position: const Offset(50, 50), items: items(), fromKeyboard: true).ignore();
      await tester.pump();
      expect(_opacityOver(tester, find.text('Open')), 1);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(chosen, ['copy']);
    });

    testWidgets('ignores a disabled item and closes on a tap outside or Tab', (tester) async {
      final context = await _page(tester);
      showDeskMenu(context, position: const Offset(50, 50), items: items()).ignore();
      await tester.pumpAndSettle();
      await tester.tap(find.text('Locked'));
      await tester.pumpAndSettle();
      expect(find.text('Locked'), findsOneWidget);
      await tester.tapAt(const Offset(900, 700));
      await tester.pumpAndSettle();
      expect(find.text('Locked'), findsNothing);

      showDeskMenu(context, position: const Offset(50, 50), items: items()).ignore();
      await tester.pumpAndSettle();
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pumpAndSettle();
      expect(find.text('Locked'), findsNothing);
      expect(chosen, isEmpty);
    });
  });

  group('DeskPalette', () {
    final state = const AppState(
      host: 'devbox',
      workspaces: [
        Workspace(id: 'w1', label: 'redil', repo: null, linkedWorktree: false, path: '/home/a/src/redil', panes: []),
        Workspace(id: 'w2', label: 'osewa', repo: null, linkedWorktree: false, path: '/home/a/src/osewa', panes: []),
      ],
    );

    Future<List<String?>> open(WidgetTester tester) async {
      final context = await _page(tester);
      final result = <String?>[];
      showDeskPalette(context, state: state, railCollapsed: false, askCount: 0).then(result.add).ignore();
      await tester.pump();
      return result;
    }

    testWidgets('is there and gone with no animation', (tester) async {
      await open(tester);
      expect(find.text('// workspaces'), findsOneWidget);
      expect(tester.hasRunningAnimations, isFalse);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump();
      await tester.pump();
      expect(find.byType(DeskPalette), findsNothing);
    });

    testWidgets('filters, and says when nothing matches', (tester) async {
      await open(tester);
      await tester.enterText(find.byType(TextField), 'osewa');
      await tester.pump();
      expect(find.text('osewa'), findsNWidgets(2));
      expect(find.text('redil'), findsNothing);
      await tester.enterText(find.byType(TextField), 'zzz');
      await tester.pump();
      expect(find.text('// nothing matches “zzz” · try a workspace, a goal number or an agent'), findsOneWidget);
    });

    testWidgets('arrows and Control N and P move, Enter runs', (tester) async {
      final result = await open(tester);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyN);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyN);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyP);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(result, [
        deskBuildSearchEntries(state, railCollapsed: false, askCount: 0)[2].actionId,
      ]);
    });

    testWidgets('hover moves the selection', (tester) async {
      final result = await open(tester);
      final mouse = await _mouse(tester);
      await mouse.moveTo(tester.getCenter(find.text('Settings')));
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(result, ['settings']);
    });
  });

  group('DeskKeysDialog', () {
    testWidgets('lists every shortcut and closes on Esc and on its button', (tester) async {
      final context = await _page(tester);
      showDeskKeys(context).ignore();
      await tester.pump();
      for (final shortcut in deskShortcuts) {
        expect(find.text(shortcut.label), findsOneWidget);
      }
      expect(deskShortcuts, hasLength(9));
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(find.byType(DeskKeysDialog), findsNothing);

      showDeskKeys(context).ignore();
      await tester.pump();
      await tester.tap(find.bySemanticsLabel('Close'));
      await tester.pumpAndSettle();
      expect(find.byType(DeskKeysDialog), findsNothing);
    });
  });
}
