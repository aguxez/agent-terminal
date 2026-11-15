import 'dart:io';

import 'package:agent_terminal/design/tokens.dart';
import 'package:agent_terminal/screens/settings.dart';
import 'package:agent_terminal/state/app_state.dart';
import 'package:agent_terminal/state/settings.dart';
import 'package:agent_terminal/voice/model_shelf.dart';
import 'package:agent_terminal/voice/voice_model.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

Widget _frame(Widget child) => MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: ThemeData(fontFamily: AtFonts.sans, useMaterial3: false),
      home: Material(color: AtColors.bg, child: child),
    );

/// One model row in [state], recording what its action asked for.
Widget _row(ModelState state, List<String> asked) => _frame(Center(
      child: ModelRow(
        model: parakeet,
        state: state,
        onDownload: () => asked.add('download'),
        onCancel: () => asked.add('cancel'),
        onRemove: () => asked.add('remove'),
      ),
    ));

final _total = parakeet.bytes;

void main() {
  testWidgets('each state reads as one lean line with one action', (tester) async {
    final asked = <String>[];
    await tester.pumpWidget(_row(const ModelAbsent(), asked));
    expect(find.text('671 MB'), findsOneWidget);
    await tester.tap(find.text('Download'));
    expect(asked, ['download']);

    await tester.pumpWidget(_row(ModelDownloading((_total * 0.38).round(), _total), asked));
    expect(find.text('38% · 255 of 671 MB'), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    expect(asked, ['download', 'cancel']);

    await tester.pumpWidget(_row(ModelStopped((_total * 0.625).round(), _total), asked));
    expect(find.text('stopped at 62%'), findsOneWidget);
    await tester.tap(find.text('Retry'));
    expect(asked, ['download', 'cancel', 'download']);
  });

  testWidgets('Remove asks twice, and forgets the first tap after a few seconds', (tester) async {
    final asked = <String>[];
    await tester.pumpWidget(_row(const ModelReady(), asked));
    await tester.tap(find.text('Remove'));
    await tester.pump();
    expect(asked, isEmpty);
    expect(find.text('Remove?'), findsOneWidget);
    await tester.pump(const Duration(seconds: 4));
    expect(find.text('Remove'), findsOneWidget);

    await tester.tap(find.text('Remove'));
    await tester.pump();
    await tester.tap(find.text('Remove?'));
    await tester.pump();
    expect(asked, ['remove']);
  });

  testWidgets('a tap on the name swaps the line for the details, in place', (tester) async {
    await tester.pumpWidget(_row(const ModelAbsent(), []));
    final before = tester.getRect(find.byType(ModelRow));
    await tester.tap(find.text('Parakeet'));
    await tester.pumpAndSettle();
    expect(find.text('TDT 0.6B v3 · 25 languages'), findsOneWidget);
    expect(find.text('671 MB'), findsNothing);
    expect(tester.getRect(find.byType(ModelRow)), before, reason: 'nothing grows or moves');
    await tester.tap(find.text('Parakeet'));
    await tester.pumpAndSettle();
    expect(find.text('671 MB'), findsOneWidget);
  });

  testWidgets('a finished download holds the full line, then settles into ready', (tester) async {
    await tester.pumpWidget(_row(ModelDownloading(_total, _total), []));
    await tester.pumpWidget(_row(const ModelReady(), []));
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.text('Cancel'), findsOneWidget, reason: 'the full line holds for a beat');
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pumpAndSettle();
    expect(find.text('Remove'), findsOneWidget);
  });

  testWidgets('Voice input off folds the model list away', (tester) async {
    final semantics = tester.ensureSemantics();
    tester.view.physicalSize = const Size(412, 1400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    // Never read: nothing here loads or downloads.
    final root = Directory.systemTemp;
    final shelf = ModelShelf(root: () async => root, models: voiceModels);
    var settings = const Settings();
    late StateSetter set;
    await tester.pumpWidget(_frame(StatefulBuilder(builder: (context, setState) {
      set = setState;
      return SettingsScreen(
        pairing: null,
        connection: Connection.live,
        settings: settings,
        buildInfo: 'osewa 0.1.2',
        onBack: () {},
        onPairAgain: () {},
        onForget: () {},
        onLabels: (_) {},
        onTerminalView: (_) {},
        onKeepAwake: (_) {},
        onDictation: (on) => set(() => settings = settings.copyWith(dictation: on)),
        models: shelf,
      );
    })));
    expect(find.text('// model'), findsOneWidget);
    await tester.tap(find.byWidgetPredicate((w) => w is Semantics && w.properties.label == 'Voice input' && w.properties.toggled != null));
    await tester.pumpAndSettle();
    expect(settings.dictation, isFalse);
    expect(find.text('// model'), findsNothing);
    semantics.dispose();
  });
}
