import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:redil/design/native_overlay.dart';
import 'package:redil/design/style.dart';
import 'package:redil/design/theme.dart';
import 'package:redil/proto/messages.dart';
import 'package:redil/screens/zen_status_accessory.dart';
import 'package:redil/screens/zen_status_model.dart';
import 'package:redil/state/app_state.dart';
import 'package:redil/state/settings.dart';

Widget _harness({
  required ZenStatusData data,
  required ValueChanged<Answer> onAnswer,
  PlatformOverlayStyle style = PlatformOverlayStyle.ios,
  bool disableAnimations = false,
}) {
  return MediaQuery(
    data: MediaQueryData(
      size: const Size(412, 915),
      disableAnimations: disableAnimations,
    ),
    child: Directionality(
      textDirection: TextDirection.ltr,
      child: AtTheme(
        choice: ThemeChoice.light,
        builder: (context) => SizedBox(
          width: 412,
          height: 600,
          child: Stack(
            fit: StackFit.expand,
            children: [
              const SizedBox.expand(),
              ZenStatusAccessory(
                data: data,
                onAnswer: onAnswer,
                styleOverride: style,
              ),
            ],
          ),
        ),
      ),
    ),
  );
}

ZenStatusData _workingData({
  String verb = 'Thinking',
  int elapsed = 14,
  List<String> extras = const ['Claude Sonnet 4', '31% context', '1,284k tokens'],
  Subagents? subagents,
  Processes? processes,
}) {
  return ZenStatusData.from(
    agentName: 'hermes 01',
    agentStatus: AgentStatus.working,
    connection: Connection.live,
    hasTurns: true,
    working: Working(
      busy: Busy(verb: verb, elapsed: elapsed, extras: extras),
      readAt: DateTime.now(),
    ),
    subagents: subagents,
    processes: processes,
  );
}

void main() {
  testWidgets('working pop-in, phase swap, and done beat exit', (tester) async {
    final idle = ZenStatusData.from(
      agentName: 'hermes 01',
      agentStatus: AgentStatus.idle,
      connection: Connection.live,
      hasTurns: true,
    );

    await tester.pumpWidget(_harness(data: idle, onAnswer: (_) {}));
    expect(find.byType(NativeOverlaySurface), findsNothing);

    await tester.pumpWidget(
      _harness(data: _workingData(verb: 'Thinking', elapsed: 14), onAnswer: (_) {}),
    );
    await tester.pumpAndSettle();
    expect(find.text('Thinking'), findsOneWidget);
    expect(find.text('14s'), findsOneWidget);

    await tester.pumpWidget(
      _harness(
        data: _workingData(verb: 'Reading mutations.dart', elapsed: 18),
        onAnswer: (_) {},
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Reading mutations.dart'), findsOneWidget);
    expect(find.text('18s'), findsOneWidget);

    await tester.pumpWidget(_harness(data: idle, onAnswer: (_) {}));
    await tester.pump();
    expect(find.text('Done'), findsOneWidget);

    await tester.pump(const Duration(milliseconds: 1450));
    await tester.pumpAndSettle();
    expect(find.text('Done'), findsNothing);
    expect(find.byType(NativeOverlaySurface), findsNothing);
  });

  testWidgets('subagents popover opens, dismisses on scrim, and unfolds model & context', (tester) async {
    const subagents = Subagents(
      live: 1,
      shown: [Subagent(goal: 'Scan optimistic queue', elapsed: 11, activity: 'reading mutations.dart')],
    );
    const processes = Processes(
      live: 1,
      shown: [BackgroundProcess(command: 'flutter test', elapsed: 5, activity: 'running unit suite')],
    );

    await tester.pumpWidget(
      _harness(
        data: _workingData(subagents: subagents, processes: processes),
        onAnswer: (_) {},
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('2'), findsOneWidget);
    expect(find.text('Scan optimistic queue'), findsNothing);

    await tester.tap(find.bySemanticsLabel('1 subagent and 1 process running'));
    await tester.pumpAndSettle();

    expect(find.text('Scan optimistic queue'), findsOneWidget);
    expect(find.text('↳ reading mutations.dart'), findsOneWidget);
    expect(find.text('flutter test'), findsOneWidget);
    expect(find.text('· 31%'), findsOneWidget);
    expect(find.text('Claude Sonnet 4'), findsNothing);

    await tester.tap(find.text('Model & context'));
    await tester.pumpAndSettle();
    expect(find.text('Claude Sonnet 4'), findsOneWidget);
    expect(find.text('31% context'), findsOneWidget);
    expect(find.text('1,284k tokens'), findsOneWidget);

    // Tap outside scrim at the top of the overlay to dismiss.
    await tester.tapAt(const Offset(20, 20));
    await tester.pumpAndSettle();
    expect(find.text('Scan optimistic queue'), findsNothing);
  });

  testWidgets('needs-you overlay wires Allow and Deny to onAnswer', (tester) async {
    final answers = <Answer>[];
    final needsData = ZenStatusData.from(
      agentName: 'hermes 01',
      agentStatus: AgentStatus.blocked,
      connection: Connection.live,
      hasTurns: true,
      working: Working(busy: const Busy(verb: 'Thinking', elapsed: 13), readAt: DateTime.now()),
      subagents: const Subagents(live: 2, shown: []),
      question: const Question(
        pane: 'w1:p1',
        episode: 1,
        text: 'Run unit tests?',
        kind: ApproveQuestion('flutter test test/mutations_test.dart'),
      ),
    );

    await tester.pumpWidget(_harness(data: needsData, onAnswer: answers.add));
    await tester.pumpAndSettle();

    expect(find.text('NEEDS YOU'), findsOneWidget);
    expect(find.text('Run unit tests?'), findsOneWidget);
    expect(find.text('flutter test test/mutations_test.dart'), findsOneWidget);
    expect(find.text('2 subagents running'), findsOneWidget);

    await tester.tap(find.text('Allow'));
    await tester.pump();
    expect(answers.single, isA<AllowAnswer>());

    await tester.tap(find.text('Deny'));
    await tester.pump();
    expect(answers.last, isA<DenyAnswer>());
  });

  testWidgets('reconnecting renders hollow ring and label', (tester) async {
    final data = ZenStatusData.from(
      agentName: 'hermes 01',
      agentStatus: AgentStatus.working,
      connection: Connection.reconnecting,
      hasTurns: true,
    );

    await tester.pumpWidget(_harness(data: data, onAnswer: (_) {}));
    await tester.pumpAndSettle();

    expect(find.text('Reconnecting…'), findsOneWidget);
    final dot = tester.widget<StatusDot>(find.byType(StatusDot));
    expect(dot.hollow, isTrue);
  });

  testWidgets('iOS uses Liquid Glass while Android uses M3 Expressive segmented cards', (tester) async {
    await tester.pumpWidget(
      _harness(data: _workingData(), style: PlatformOverlayStyle.ios, onAnswer: (_) {}),
    );
    await tester.pumpAndSettle();
    expect(find.byType(LiquidGlassSurface), findsOneWidget);
    expect(find.byType(BackdropFilter), findsOneWidget);
    expect(find.byType(NativeScrollEdge), findsOneWidget);

    await tester.pumpWidget(
      _harness(data: _workingData(), style: PlatformOverlayStyle.android, onAnswer: (_) {}),
    );
    await tester.pumpAndSettle();
    expect(find.byType(M3ExpressiveSurface), findsOneWidget);
    expect(find.byType(BackdropFilter), findsNothing);
    expect(find.byType(NativeScrollEdge), findsNothing);

    await tester.tap(find.bySemanticsLabel('hermes 01 is working'));
    await tester.pumpAndSettle();
    // Pill + 2 segmented menu cards on Android.
    expect(find.byType(M3ExpressiveSurface), findsNWidgets(3));
    expect(find.byType(BackdropFilter), findsNothing);
  });

  testWidgets('reduced motion completes transitions immediately', (tester) async {
    await tester.pumpWidget(
      _harness(data: _workingData(), disableAnimations: true, onAnswer: (_) {}),
    );
    await tester.pump();
    expect(find.text('Thinking'), findsOneWidget);

    await tester.tap(find.bySemanticsLabel('hermes 01 is working'));
    await tester.pump();
    expect(find.text('Model & context'), findsOneWidget);
  });

  testWidgets('verb transition animates blur mid-flight and clears it when settled', (tester) async {
    await tester.pumpWidget(
      _harness(data: _workingData(verb: 'Thinking'), onAnswer: (_) {}),
    );
    await tester.pumpAndSettle();

    // Initial verb is settled with blur disabled.
    final initialFilters = tester.widgetList<ImageFiltered>(find.byType(ImageFiltered));
    expect(initialFilters.where((f) => f.enabled), isEmpty);

    // Swap verb and advance to mid-transition (90ms of 180ms).
    await tester.pumpWidget(
      _harness(data: _workingData(verb: 'Loading…'), onAnswer: (_) {}),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 90));

    final midFilters = tester.widgetList<ImageFiltered>(find.byType(ImageFiltered)).toList();
    expect(midFilters.any((f) => f.enabled), isTrue);

    // After settling, no ImageFiltered remains enabled.
    await tester.pumpAndSettle();
    expect(find.text('Loading…'), findsOneWidget);
    final settledFilters = tester.widgetList<ImageFiltered>(find.byType(ImageFiltered));
    expect(settledFilters.where((f) => f.enabled), isEmpty);

    // Swapping back to a previous verb also settles crisp.
    await tester.pumpWidget(
      _harness(data: _workingData(verb: 'Thinking'), onAnswer: (_) {}),
    );
    await tester.pumpAndSettle();
    expect(find.text('Thinking'), findsOneWidget);
    final repeatFilters = tester.widgetList<ImageFiltered>(find.byType(ImageFiltered));
    expect(repeatFilters.where((f) => f.enabled), isEmpty);
  });
}
