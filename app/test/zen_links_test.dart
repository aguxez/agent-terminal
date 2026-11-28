import 'package:agent_terminal/design/style.dart';
import 'package:agent_terminal/native/fake_at_native.dart';
import 'package:agent_terminal/proto/json.dart';
import 'package:agent_terminal/proto/messages.dart';
import 'package:agent_terminal/screens/markdown_view.dart';
import 'package:agent_terminal/screens/terminal.dart';
import 'package:agent_terminal/state/app_state.dart';
import 'package:agent_terminal/state/settings.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

const _welcome =
    r'{"type":"welcome","proto":1,"host":"devbox","session":"pi","mirror_argv":["m","{pane}"]}';
const _fleet = r'''{"type":"fleet","revision":1,"workspaces":[{"id":"w1","label":"x","repo":null,"linked_worktree":false,"panes":[
 {"id":"w1:p1","tab":1,"kind":{"kind":"agent","harness":{"name":"hermes"},"status":"idle","completion_seq":0,"state_change_seq":1},"title":"t","size":{"cols":80,"rows":24},"seen":false}]}]}''';

AppState _state(List<Turn> turns) {
  var state = reduce(const AppState(), ServerEvent(ServerMsg.fromJson(jsonObject(_welcome))));
  state = reduce(state, ServerEvent(ServerMsg.fromJson(jsonObject(_fleet))));
  state = reduce(state, const ConnectionEvent(Connection.live));
  return state.copyWith(turns: {'w1:p1': turns});
}

Widget _screen(AppState state, List<Uri> opened) => MaterialApp(
  home: Material(
    child: LinkOpener(
      open: opened.add,
      child: TerminalScreen(
        state: state,
        paneId: 'w1:p1',
        native: FakeAtNative(),
        initialView: TerminalView.zen,
        openRaw: (_) async => throw StateError('zen only'),
        onSend: (_) => true,
        onResend: (_) {},
        onDelete: (_) {},
        onAnswer: (_) {},
        onStop: () {},
        onBack: () {},
        onRetry: () {},
        onSwitch: (_) {},
      ),
    ),
  ),
);

Future<void> _open(WidgetTester tester, Widget screen) async {
  tester.view.physicalSize = const Size(412, 915);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(screen);
  await tester.pumpAndSettle();
}

/// The middle of [sub] where it is drawn, for touches the tap helpers cannot make.
Offset _at(WidgetTester tester, String sub) {
  final element = find.byWidgetPredicate((w) => w is RichText && w.text.toPlainText().contains(sub)).evaluate().first;
  final paragraph = element.renderObject! as RenderParagraph;
  final start = paragraph.text.toPlainText().indexOf(sub);
  final box = paragraph.getBoxesForSelection(TextSelection(baseOffset: start, extentOffset: start + sub.length)).first;
  return paragraph.localToGlobal(box.toRect().center);
}

List<(String, String?)> _runs(String text) => [
  for (final run in parseInline(text, style: AtText.body)) (run.text, run.link?.toString()),
];

void main() {
  group('parseInline', () {
    test('a bare URL stops before sentence punctuation', () {
      expect(_runs('See https://example.com/a. Then'), [
        ('See ', null),
        ('https://example.com/a', 'https://example.com/a'),
        ('. Then', null),
      ]);
    });

    test('a bare URL keeps its own parentheses but not one that closes the sentence', () {
      expect(_runs('(at https://en.wikipedia.org/wiki/Go_(game))'), [
        ('(at ', null),
        ('https://en.wikipedia.org/wiki/Go_(game)', 'https://en.wikipedia.org/wiki/Go_(game)'),
        (')', null),
      ]);
    });

    test('a markdown link shows its label and opens its target', () {
      expect(_runs('read [the docs](https://docs.rs/x) now'), [
        ('read ', null),
        ('the docs', 'https://docs.rs/x'),
        (' now', null),
      ]);
    });

    test('autolinks, links in code and in bold open; other schemes do not', () {
      expect(_runs('<https://a.dev>'), [('https://a.dev', 'https://a.dev')]);
      expect(_runs('`https://b.dev/x`'), [('https://b.dev/x', 'https://b.dev/x')]);
      expect(_runs('**https://c.dev**'), [('https://c.dev', 'https://c.dev')]);
      expect(_runs('[run](javascript:void) `file:///etc`'), [
        ('run', null),
        (' ', null),
        ('file:///etc', null),
      ]);
    });
  });

  testWidgets('tapping a link in a reply opens it', (tester) async {
    final opened = <Uri>[];
    await _open(
      tester,
      _screen(
        _state(const [
          AgentTurn(text: 'Deployed. See https://devbox.example/status for the [log](https://devbox.example/log).', complete: true),
        ]),
        opened,
      ),
    );

    await tester.tapOnText(find.textRange.ofSubstring('devbox.example/status'));
    await tester.pumpAndSettle();
    await tester.tapOnText(find.textRange.ofSubstring('log'));
    await tester.pumpAndSettle();

    expect(opened, [Uri.parse('https://devbox.example/status'), Uri.parse('https://devbox.example/log')]);
  });

  testWidgets('a link in your own message opens too', (tester) async {
    final opened = <Uri>[];
    await _open(
      tester,
      _screen(_state(const [YouTurn(text: 'check https://x.dev/a please', at: 1, answered: false)]), opened),
    );

    await tester.tapOnText(find.textRange.ofSubstring('x.dev/a'));
    await tester.pumpAndSettle();

    expect(opened, [Uri.parse('https://x.dev/a')]);
  });

  testWidgets('a new Turns message between finger down and up keeps the tap', (tester) async {
    final opened = <Uri>[];
    const reply = AgentTurn(text: 'see https://x.dev/a', complete: true);
    await _open(tester, _screen(_state(const [reply]), opened));

    final at = _at(tester, 'x.dev/a');
    final gesture = await tester.startGesture(at);
    await tester.pumpWidget(_screen(_state(const [reply, ToolTurn(verb: 'read', title: 'f')]), opened));
    await gesture.up();
    await tester.pumpAndSettle();

    expect(opened, [Uri.parse('https://x.dev/a')]);
  });

  testWidgets('holding a reply selects it and Copy puts it on the clipboard', (tester) async {
    String? copied;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') {
        copied = (call.arguments as Map<Object?, Object?>)['text'] as String?;
      }
      return null;
    });
    addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, null));

    await _open(
      tester,
      _screen(_state(const [AgentTurn(text: 'the build passed on devbox', complete: true)]), <Uri>[]),
    );

    await tester.longPressAt(_at(tester, 'devbox'));
    await tester.pumpAndSettle();
    expect(find.text('Copy'), findsOneWidget);

    await tester.tap(find.text('Copy'));
    await tester.pumpAndSettle();

    expect(copied, 'devbox');
  });
}
