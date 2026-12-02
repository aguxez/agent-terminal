import 'dart:async';

import 'package:agent_terminal/design/style.dart';
import 'package:agent_terminal/design/tokens.dart';
import 'package:agent_terminal/proto/json.dart';
import 'package:agent_terminal/proto/messages.dart';
import 'package:agent_terminal/screens/menu_parts.dart';
import 'package:agent_terminal/screens/workspace_menu.dart';
import 'package:agent_terminal/state/app_state.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'support/screen_helpers.dart';

const _welcome = '{"type":"welcome","proto":1,"host":"devbox","session":"pi","mirror_argv":["redil","mirror","{pane}"],'
    '"launchers":[{"kind":"hermes","args":["--tui"]},{"kind":"claude","args":[]},'
    '{"kind":"codex","args":[]},{"kind":"agy","args":[]}]}';

const _fleet = '{"type":"fleet","revision":3,"workspaces":[{"id":"w17","label":"nails","repo":"nails",'
    '"linked_worktree":false,"path":"/home/aguxez/workspace/nails-development","panes":[],'
    '"channel":{"id":"nails","on_hold":0,"in_play":4}}]}';

/// The frame's settings: the lead set for this workspace, the workers on the host default.
const _settings = '{"type":"channel_settings","channel":"nails",'
    '"lead":{"choice":{"harness":"hermes","model":{"provider":"anthropic","id":"claude-opus-5-5"}},"own":true},'
    '"workers":{"choice":{"harness":"codex","model":{"id":"gpt-6.2-sol"}}}}';

/// decision BP: the workers set for this workspace with no model of their own.
const _settingsNoModel = '{"type":"channel_settings","channel":"nails",'
    '"lead":{"choice":{"harness":"hermes","model":{"provider":"anthropic","id":"claude-opus-5-5"}},"own":true},'
    '"workers":{"choice":{"harness":"codex"},"own":true}}';

const _hermesModels = '{"type":"models","harness":"hermes","models":['
    '{"provider":"anthropic","id":"claude-opus-5-5"},{"provider":"anthropic","id":"claude-sonnet-4-5"},'
    '{"provider":"anthropic","id":"claude-haiku-4-5"},{"provider":"opencode-go","id":"deepseek-v4.1-flash"},'
    '{"provider":"copilot","id":"gpt-6.2-sol"}]}';

const _hermesFailed = '{"type":"models","harness":"hermes","models":['
    '{"provider":"anthropic","id":"claude-opus-5-5"},{"provider":"anthropic","id":"claude-sonnet-4-5"},'
    '{"provider":"anthropic","id":"claude-haiku-4-5"}],'
    '"failed":"hermes models failed: provider_models_cache.json: no such file"}';

const _codexModels = '{"type":"models","harness":"codex","models":[{"id":"gpt-6.2-sol"}]}';

const _settingsWithEffort = '{"type":"channel_settings","channel":"nails",'
    '"lead":{"choice":{"harness":"hermes","model":{"provider":"anthropic","id":"claude-opus-5-5"},"effort":"high"},"own":true},'
    '"workers":{"choice":{"harness":"codex","model":{"id":"gpt-6-luna"}}}}';

const _hermesWithEfforts = '{"type":"models","harness":"hermes","models":['
    '{"provider":"anthropic","id":"claude-opus-5-5"},{"provider":"anthropic","id":"claude-sonnet-4-5"}],'
    '"efforts":{"levels":["none","minimal","low","medium","high","xhigh","max","ultra"]}}';

const _codexWithEfforts = '{"type":"models","harness":"codex","models":[{"id":"gpt-6.2-sol"},{"id":"gpt-6-luna"}],'
    '"efforts":{"levels":["low","medium","high","xhigh","max","ultra"],'
    '"by_model":[{"model":{"id":"gpt-6.2-sol"},"levels":["low","medium","high","xhigh","max","ultra"]},'
    '{"model":{"id":"gpt-6-luna"},"levels":["low","medium","high","xhigh","max"]}]}}';

const _claudeWithEfforts = '{"type":"models","harness":"claude","models":[{"id":"claude-sonnet-4-5"}],'
    '"efforts":{"levels":["low","medium","high","xhigh","max"]}}';

const _agyModels = '{"type":"models","harness":"agy","models":[{"id":"claude-opus-5-5-high"}]}';

AppState _say(AppState state, String json) => reduce(state, ServerEvent(ServerMsg.fromJson(jsonObject(json))));

AppState _state({List<String> more = const [_settings]}) {
  var state = _say(const AppState(), _welcome);
  state = _say(state, _fleet);
  for (final json in more) {
    state = _say(state, json);
  }
  return reduce(state, const ConnectionEvent(Connection.live));
}

/// The menu over [state], kept in a holder so a test can feed it the host's answers.
class _Holder {
  _Holder(this.state);
  AppState state;
  final reads = <String>[];
  final models = <String>[];
  final sets = <(AgentRole, RoleChoice)>[];
}

Widget _menu(_Holder holder, {int startAt = 1}) => MaterialApp(
      theme: ThemeData(useMaterial3: false, fontFamily: AtFonts.sans),
      home: Material(
        color: AtColors.bg,
        child: StatefulBuilder(
          builder: (context, setState) => WorkspaceMenu(
            state: holder.state,
            workspace: holder.state.workspaceById('w17')!,
            startAt: startAt,
            onClose: () {},
            onReadSettings: () => holder.reads.add('nails'),
            onReadModels: holder.models.add,
            onSetRole: (role, choice) => holder.sets.add((role, choice)),
            onStart: (_) {},
          ),
        ),
      ),
    );

Finder _row(String label) => find.bySemanticsLabel(label);

/// Tells a test the screen under it was left.
class _Left extends NavigatorObserver {
  _Left(this.onLeft);
  final VoidCallback onLeft;

  @override
  void didPop(Route<dynamic> route, Route<dynamic>? previous) => onLeft();
}

void main() {
  testWidgets('the menu has no settings row: the goal head opens it (BU)', (tester) async {
    phone(tester);
    final holder = _Holder(_state(more: const []));
    await tester.pumpWidget(_menu(holder));

    expect(find.text('New agent'), findsOneWidget);
    expect(find.text('Channel'), findsNothing);
    expect(find.text('Workspace settings'), findsNothing);
    expect(find.text("its lead's and workers' harness and model"), findsNothing);
    expect(holder.reads, isEmpty);
  });

  testWidgets('opened for the channel it reads the settings, and back leaves the sheet', (tester) async {
    phone(tester);
    final semantics = tester.ensureSemantics();
    final holder = _Holder(_state(more: const []));
    var left = false;
    await tester.pumpWidget(MaterialApp(
      home: const Material(child: SizedBox()),
      navigatorObservers: [_Left(() => left = true)],
    ));
    unawaited(tester.state<NavigatorState>(find.byType(Navigator)).push<void>(MaterialPageRoute(
      builder: (_) => Material(
        child: WorkspaceMenu(
          state: holder.state,
          workspace: holder.state.workspaceById('w17')!,
          startAt: 5,
          onClose: () {},
          onReadSettings: () => holder.reads.add('nails'),
          onStart: (_) {},
        ),
      ),
    )));
    await tester.pumpAndSettle();
    expect(holder.reads, ['nails']);
    expect(find.text('Workspace settings'), findsOneWidget, reason: 'the level, empty until the host answers');
    expect(find.text('// lead'), findsNothing);
    expect(find.text('nails › workspace'), findsOneWidget);

    await tester.tap(find.bySemanticsLabel('Back to the workspace'));
    await tester.pumpAndSettle();
    expect(left, isTrue);
    semantics.dispose();
  });

  testWidgets('no channel, no settings read', (tester) async {
    phone(tester);
    final holder = _Holder(_state(more: const []));
    await tester.pumpWidget(MaterialApp(
      home: Material(
        child: WorkspaceMenu(
          state: holder.state,
          workspace: holder.state.workspaceById('w17')!,
          onClose: () {},
          onStart: (_) {},
          onReadSettings: () {},
        ),
      ),
    ));
    expect(find.text('Workspace settings'), findsNothing);
  });

  testWidgets('settings: each role a harness row over its model row, and the note', (tester) async {
    phone(tester);
    final semantics = tester.ensureSemantics();
    await tester.pumpWidget(_menu(_Holder(_state()), startAt: 5));
    await tester.pumpAndSettle();

    expect(find.text('Workspace settings'), findsOneWidget);
    expect(find.text('// lead'), findsOneWidget);
    expect(find.text('// workers'), findsOneWidget);
    expect(find.text('hermes --tui'), findsOneWidget);
    expect(find.text('anthropic · claude-opus-5-5'), findsOneWidget);
    expect(find.text('set for this workspace'), findsOneWidget);
    expect(find.text('codex'), findsNWidgets(2), reason: 'the harness name and its command');
    expect(find.text('gpt-6.2-sol'), findsOneWidget);
    expect(find.text('host default'), findsOneWidget);
    expect(find.text('// applies from the next goal'),
        findsOneWidget);
    final lead = tester.getTopLeft(find.text('// lead')).dy;
    final workers = tester.getTopLeft(find.text('// workers')).dy;
    expect(tester.getTopLeft(find.text('hermes --tui')).dy, inInclusiveRange(lead, workers));
    semantics.dispose();
  });

  testWidgets('a role with no model reads harness default, first and current in its list (BP)', (tester) async {
    phone(tester);
    final semantics = tester.ensureSemantics();
    final holder = _Holder(_state(more: const [_settingsNoModel, _codexModels]));
    await tester.pumpWidget(_menu(holder, startAt: 5));
    await tester.pumpAndSettle();
    expect(find.text('harness default'), findsOneWidget);
    expect(find.text('set for this workspace'), findsNWidgets(2));

    await tester.tap(_row('workers model, harness default'));
    await tester.pumpAndSettle();
    expect(holder.models, ['hermes', 'codex'], reason: 'codex was already held on open; hermes was not');
    expect(find.text('// workers · codex'), findsOneWidget);
    expect(_row('harness default, current'), findsOneWidget);
    expect(tester.getTopLeft(find.text('harness default')).dy, lessThan(tester.getTopLeft(find.text('gpt-6.2-sol')).dy));

    await tester.tap(find.text('gpt-6.2-sol'));
    expect(holder.sets.single.$1, AgentRole.workers);
    expect(holder.sets.single.$2.harness, 'codex');
    expect(holder.sets.single.$2.model, const HarnessModel(id: 'gpt-6.2-sol'));
    semantics.dispose();
  });

  testWidgets('choose a model: the list read from hermes, the current one marked', (tester) async {
    phone(tester);
    final semantics = tester.ensureSemantics();
    final holder = _Holder(_state());
    await tester.pumpWidget(_menu(holder, startAt: 5));
    await tester.pumpAndSettle();
    await tester.tap(_row('lead model, anthropic · claude-opus-5-5'));
    await tester.pumpAndSettle();
    expect(holder.models, ['hermes', 'codex', 'hermes']);
    expect(find.text('Choose a model'), findsOneWidget);
    expect(find.text('// lead · hermes'), findsOneWidget);
    expect(find.text('current'), findsNothing, reason: 'nothing listed until the host answers');

    holder.state = _say(holder.state, _hermesModels);
    await tester.pumpWidget(_menu(holder, startAt: 5));
    await tester.pumpAndSettle();
    expect(_row('anthropic · claude-opus-5-5, current'), findsOneWidget);
    expect(find.text('current'), findsOneWidget);
    expect(find.text('copilot · gpt-6.2-sol'), findsOneWidget);
    expect(find.text('// read from hermes'), findsOneWidget);
    expect(find.textContaining("couldn't be read"), findsNothing);

    await tester.tap(find.text('harness default'));
    expect(holder.sets.single.$2.model, isNull, reason: 'harness default is a choice with no model');
    await tester.tap(find.text('anthropic · claude-sonnet-4-5'));
    expect(holder.sets.last.$2.model, const HarnessModel(provider: 'anthropic', id: 'claude-sonnet-4-5'));

    await tester.tap(find.bySemanticsLabel('Back to Workspace settings'));
    await tester.pumpAndSettle();
    expect(find.text('Workspace settings'), findsOneWidget, reason: 'back to the settings level');
    semantics.dispose();
  });

  testWidgets("a failed read says so, shows the host's reason and the host file's list", (tester) async {
    phone(tester);
    final semantics = tester.ensureSemantics();
    final holder = _Holder(_state(more: const [_settings, _hermesFailed]));
    await tester.pumpWidget(_menu(holder, startAt: 5));
    await tester.pumpAndSettle();
    await tester.tap(_row('lead model, anthropic · claude-opus-5-5'));
    await tester.pumpAndSettle();
    expect(find.text("// couldn't read hermes's models · from the host file"), findsOneWidget);
    expect(tester.widget<MenuNote>(find.byType(MenuNote)).alert, isTrue);
    expect(find.widgetWithText(CodeTile, 'hermes models failed: provider_models_cache.json: no such file'), findsOneWidget);
    expect(find.text('anthropic · claude-haiku-4-5'), findsOneWidget);
    expect(find.text('// read from hermes'), findsNothing);
    semantics.dispose();
  });

  testWidgets('choose a harness: New agent\'s rows, the current one marked; a pick opens its models (BP)',
      (tester) async {
    phone(tester);
    final semantics = tester.ensureSemantics();
    final holder = _Holder(_state());
    await tester.pumpWidget(_menu(holder, startAt: 5));
    await tester.pumpAndSettle();
    await tester.tap(_row('lead harness, hermes'));
    await tester.pumpAndSettle();
    expect(find.text('Choose a harness'), findsOneWidget);
    expect(find.text('// lead'), findsOneWidget);
    expect(_row('hermes, hermes --tui, current'), findsOneWidget);
    expect(find.text('agy'), findsOneWidget, reason: 'its command; the row is named antigravity');
    expect(find.text('antigravity'), findsOneWidget);

    // The harness in force opens its list and changes nothing.
    await tester.tap(_row('hermes, hermes --tui, current'));
    await tester.pumpAndSettle();
    expect(find.text('Choose a model'), findsOneWidget);
    expect(holder.models, ['hermes', 'codex', 'hermes']);
    expect(holder.sets, isEmpty);

    await tester.tap(find.bySemanticsLabel('Back to Workspace settings'));
    await tester.pumpAndSettle();
    await tester.tap(_row('lead harness, hermes'));
    await tester.pumpAndSettle();
    await tester.tap(_row('claude, claude'));
    await tester.pumpAndSettle();
    expect(holder.sets.single.$1, AgentRole.lead);
    expect(holder.sets.single.$2.harness, 'claude');
    expect(holder.sets.single.$2.model, isNull, reason: 'its own default until a model is picked');
    expect(holder.models, ['hermes', 'codex', 'hermes', 'claude']);
    expect(find.text('// lead · claude'), findsOneWidget);
    semantics.dispose();
  });

  testWidgets("a refused setting says so under its list, with the host's reason", (tester) async {
    phone(tester);
    final holder = _Holder(_state(more: const [_settings, _hermesModels]));
    await tester.pumpWidget(_menu(holder, startAt: 5));
    await tester.pumpAndSettle();
    await tester.tap(_row('lead model, anthropic · claude-opus-5-5'));
    await tester.pumpAndSettle();
    expect(find.text("// the setting wasn't saved"), findsNothing);

    holder.state = roleSetSent(holder.state, const RoleSet(request: 3, channel: 'nails', role: AgentRole.lead));
    holder.state = _say(holder.state, '{"type":"set_channel_settings_failed","request":3,"reason":"hermes does not offer x"}');
    await tester.pumpWidget(_menu(holder, startAt: 5));
    await tester.pumpAndSettle();
    expect(find.text("// the setting wasn't saved"), findsOneWidget);
    expect(find.widgetWithText(CodeTile, 'hermes does not offer x'), findsOneWidget);
    expect(find.text('current'), findsOneWidget, reason: 'current stays where it was');
  });

  testWidgets("settings the host can't read say so with its reason and show no rows (BR)", (tester) async {
    phone(tester);
    final semantics = tester.ensureSemantics();
    final holder = _Holder(_state());
    holder.state = settingsReadSent(holder.state, 'nails');
    await tester.pumpWidget(_menu(holder, startAt: 5));
    await tester.pumpAndSettle();
    expect(find.text('// lead'), findsOneWidget, reason: 'the last answer, until the host says it cannot read');

    holder.state = _say(holder.state, '{"type":"refused","reason":"channel-settings.json: expected value at line 1 column 1"}');
    await tester.pumpWidget(_menu(holder, startAt: 5));
    await tester.pumpAndSettle();
    expect(find.text('Workspace settings'), findsOneWidget, reason: 'the title stays');
    expect(find.text("// the settings didn't load"), findsOneWidget);
    expect(find.widgetWithText(CodeTile, 'channel-settings.json: expected value at line 1 column 1'), findsOneWidget);
    expect(find.text('// lead'), findsNothing);
    expect(find.text('// workers'), findsNothing);
    expect(find.textContaining('a change applies'), findsNothing);
    expect(_row('lead harness, hermes'), findsNothing);
    semantics.dispose();
  });

  group('the settings state', () {
    test("a refusal answers the read that is open, and asking again forgets it", () {
      var state = settingsReadSent(_state(more: const []), 'nails');
      state = _say(state, '{"type":"refused","reason":"the channel settings do not read"}');
      expect(state.settingsRead?.failure, 'the channel settings do not read');
      state = settingsReadSent(state, 'nails');
      expect(state.settingsRead?.failure, isNull);
      expect(_say(state, _settings).settingsRead, isNull, reason: 'the host answered');
    });

    test('a refusal with no read open is nobody\'s settings', () {
      expect(_say(_state(more: const []), '{"type":"refused","reason":"t9 is not in this session"}').settingsRead, isNull);
    });

    test('a read the link dropped on is not answered by the next refusal', () {
      var state = settingsReadSent(_state(more: const []), 'nails');
      state = reduce(state, const ConnectionEvent(Connection.reconnecting));
      expect(state.settingsRead, isNull);
    });

    test('keeps what the host says per channel and per harness', () {
      final state = _state(more: const [_settings, _hermesFailed]);
      expect(state.channelRoles['nails']?.lead.own, isTrue);
      expect(state.channelRoles['nails']?.of(AgentRole.workers).choice.harness, 'codex');
      expect(state.harnessModels['hermes']?.models, hasLength(3));
      expect(state.harnessModels['hermes']?.failed, startsWith('hermes models failed'));
    });

    AppState sent() => roleSetSent(_state(), const RoleSet(request: 3, channel: 'nails', role: AgentRole.lead));

    test('a set clears once the host takes it, and the fresh settings replace the old', () {
      var state = _say(sent(), '{"type":"channel_settings_set","request":3}');
      expect(state.roleSet, isNull);
      state = _say(state, _settingsNoModel);
      expect(state.channelRoles['nails']?.workers.choice.model, isNull);
    });

    test('a refused set keeps why', () {
      final state = _say(sent(), '{"type":"set_channel_settings_failed","request":3,"reason":"codex does not offer gpt-5"}');
      expect(state.roleSet?.failure, 'codex does not offer gpt-5');
    });

    test("another request's answer changes nothing", () {
      expect(_say(sent(), '{"type":"channel_settings_set","request":9}').roleSet?.request, 3);
    });

    test('optimistic RoleSet carries effort and reverts on refusal', () {
      var state = _state(more: const [_settingsWithEffort, _hermesWithEfforts, _codexWithEfforts]);
      const chosen = RoleChoice(
        harness: 'codex',
        model: HarnessModel(id: 'gpt-6-luna'),
        effort: 'max',
      );
      state = roleSetSent(state, const RoleSet(request: 7, channel: 'nails', role: AgentRole.workers, choice: chosen));
      expect(state.channelRoles['nails']?.workers.choice.effort, isNull);
      expect(viewOf(state).channelRoles['nails']?.workers.choice, chosen);

      final refused = _say(state, '{"type":"set_channel_settings_failed","request":7,"reason":"bad effort"}');
      expect(viewOf(refused).channelRoles['nails']?.workers.choice.effort, isNull);
    });

    test('proto round-trips RoleChoice.effort and ModelsMsg.efforts', () {
      for (final raw in [
        _settingsWithEffort,
        _hermesWithEfforts,
        _codexWithEfforts,
        _agyModels,
      ]) {
        final json = jsonObject(raw);
        expect(ServerMsg.fromJson(json).toJson(), equals(json));
      }
      final setWithEffort = jsonObject(
        '{"type":"set_channel_settings","request":26,"channel":"nails","role":"lead",'
        '"choice":{"harness":"hermes","model":{"provider":"anthropic","id":"claude-opus-5-5"},"effort":"high"}}',
      );
      expect(ClientMsg.fromJson(setWithEffort).toJson(), equals(setWithEffort));
      final setDefaultEffort = jsonObject(
        '{"type":"set_channel_settings","request":27,"channel":"nails","role":"workers",'
        '"choice":{"harness":"codex","model":{"id":"gpt-6-luna"}}}',
      );
      final parsed = ClientMsg.fromJson(setDefaultEffort) as SetChannelSettingsMsg;
      expect(parsed.choice?.effort, isNull);
      expect(parsed.toJson(), equals(setDefaultEffort));
    });
  });

  testWidgets('effort row shows under the model row when the harness takes efforts, and hides for Antigravity (CE)',
      (tester) async {
    phone(tester);
    final semantics = tester.ensureSemantics();
    final holder = _Holder(_state(more: const []));
    await tester.pumpWidget(_menu(holder, startAt: 5));
    await tester.pumpAndSettle();
    expect(holder.reads, ['nails']);
    expect(holder.models, isEmpty);

    // Settings arrive first: missing harness models are read once so the rows know whether to show.
    holder.state = _say(holder.state, _settingsWithEffort);
    await tester.pumpWidget(_menu(holder, startAt: 5));
    await tester.pumpAndSettle();
    expect(holder.models, ['hermes', 'codex']);
    expect(find.text('effort'), findsNothing, reason: 'hidden until the harness models answer');

    holder.state = _say(_say(holder.state, _hermesWithEfforts), _codexWithEfforts);
    await tester.pumpWidget(_menu(holder, startAt: 5));
    await tester.pumpAndSettle();
    expect(_row('lead effort, high'), findsOneWidget);
    expect(_row('workers effort, harness default'), findsOneWidget);
    expect(find.text('effort'), findsNWidgets(2));
    expect(
      tester.getTopLeft(find.text('high')).dy,
      greaterThan(tester.getTopLeft(find.text('anthropic · claude-opus-5-5')).dy),
    );
    expect(
      tester.getTopLeft(find.text('high')).dy,
      lessThan(tester.getTopLeft(find.text('// workers')).dy),
    );

    // Reopening when models are already held does not ask again; Antigravity shows no effort row.
    const agySettings = '{"type":"channel_settings","channel":"nails",'
        '"lead":{"choice":{"harness":"hermes","model":{"provider":"anthropic","id":"claude-opus-5-5"},"effort":"high"},"own":true},'
        '"workers":{"choice":{"harness":"agy","model":{"id":"claude-opus-5-5-high"}},"own":true}}';
    final agyHolder = _Holder(_state(more: const [agySettings, _hermesWithEfforts, _agyModels]));
    await tester.pumpWidget(_menu(agyHolder, startAt: 5));
    await tester.pumpAndSettle();
    expect(agyHolder.models, isEmpty, reason: 'both harnesses are already held');
    expect(_row('lead effort, high'), findsOneWidget);
    expect(find.text('claude-opus-5-5-high'), findsOneWidget);
    expect(find.text('effort'), findsOneWidget, reason: 'Antigravity carries effort in its model id');
    expect(find.bySemanticsLabel(RegExp(r'^workers effort,')), findsNothing);
    semantics.dispose();
  });

  testWidgets('choose an effort: harness default first, per-model levels, current marked, pick sets and goes back (CE)',
      (tester) async {
    phone(tester);
    final semantics = tester.ensureSemantics();
    final holder = _Holder(_state(more: const [_settingsWithEffort, _hermesWithEfforts, _codexWithEfforts]));
    await tester.pumpWidget(_menu(holder, startAt: 5));
    await tester.pumpAndSettle();

    await tester.tap(_row('lead effort, high'));
    await tester.pumpAndSettle();
    expect(find.text('Choose an effort'), findsOneWidget);
    expect(find.text('nails › workspace'), findsOneWidget);
    expect(find.text('// lead · hermes · anthropic · claude-opus-5-5'), findsOneWidget);
    expect(_row('high, current'), findsOneWidget);
    expect(tester.getTopLeft(find.text('harness default')).dy, lessThan(tester.getTopLeft(find.text('none')).dy));
    expect(find.text('ultra'), findsOneWidget);

    await tester.tap(find.bySemanticsLabel('Back to Workspace settings'));
    await tester.pumpAndSettle();
    expect(find.text('Workspace settings'), findsOneWidget);
    expect(holder.sets, isEmpty);

    // Workers are on gpt-6-luna, whose by_model entry stops at max (no ultra).
    await tester.tap(_row('workers effort, harness default'));
    await tester.pumpAndSettle();
    expect(find.text('// workers · codex · gpt-6-luna'), findsOneWidget);
    expect(_row('harness default, current'), findsOneWidget);
    expect(find.text('max'), findsOneWidget);
    expect(find.text('ultra'), findsNothing, reason: 'by_model narrows gpt-6-luna to low..max');

    await tester.tap(find.text('max'));
    await tester.pumpAndSettle();
    expect(find.text('Workspace settings'), findsOneWidget, reason: 'a pick goes back to Workspace settings');
    expect(
      holder.sets.single,
      (AgentRole.workers, const RoleChoice(harness: 'codex', model: HarnessModel(id: 'gpt-6-luna'), effort: 'max')),
    );

    // Picking harness default sends effort null with the same harness and model.
    await tester.tap(_row('lead effort, high'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('harness default'));
    await tester.pumpAndSettle();
    expect(find.text('Workspace settings'), findsOneWidget);
    expect(
      holder.sets.last,
      (
        AgentRole.lead,
        const RoleChoice(harness: 'hermes', model: HarnessModel(provider: 'anthropic', id: 'claude-opus-5-5')),
      ),
    );
    semantics.dispose();
  });

  testWidgets('changing model or harness drops an effort the new target does not take and keeps one it does (CE)',
      (tester) async {
    phone(tester);
    final semantics = tester.ensureSemantics();
    const ultraWorkers = '{"type":"channel_settings","channel":"nails",'
        '"lead":{"choice":{"harness":"hermes","model":{"provider":"anthropic","id":"claude-opus-5-5"},"effort":"ultra"},"own":true},'
        '"workers":{"choice":{"harness":"codex","model":{"id":"gpt-6.2-sol"},"effort":"ultra"},"own":true}}';
    final holder = _Holder(
      _state(more: const [ultraWorkers, _hermesWithEfforts, _codexWithEfforts, _claudeWithEfforts, _agyModels]),
    );
    await tester.pumpWidget(_menu(holder, startAt: 5));
    await tester.pumpAndSettle();

    // gpt-6-luna does not take ultra: changing to it drops effort to null.
    await tester.tap(_row('workers model, gpt-6.2-sol'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('gpt-6-luna'));
    expect(
      holder.sets.single,
      (AgentRole.workers, const RoleChoice(harness: 'codex', model: HarnessModel(id: 'gpt-6-luna'))),
    );

    // With effort high (which gpt-6-luna takes), changing model keeps high.
    const highWorkers = '{"type":"channel_settings","channel":"nails",'
        '"lead":{"choice":{"harness":"hermes","model":{"provider":"anthropic","id":"claude-opus-5-5"},"effort":"high"},"own":true},'
        '"workers":{"choice":{"harness":"codex","model":{"id":"gpt-6.2-sol"},"effort":"high"},"own":true}}';
    holder.state = _say(holder.state, highWorkers);
    await tester.pumpWidget(_menu(holder, startAt: 5));
    await tester.pumpAndSettle();
    await tester.tap(find.text('gpt-6-luna'));
    expect(
      holder.sets.last,
      (AgentRole.workers, const RoleChoice(harness: 'codex', model: HarnessModel(id: 'gpt-6-luna'), effort: 'high')),
    );

    // Changing lead's harness from hermes (ultra) to claude (low..max) or agy (none) drops effort.
    holder.state = _say(holder.state, ultraWorkers);
    await tester.pumpWidget(_menu(holder, startAt: 5));
    await tester.tap(find.bySemanticsLabel('Back to Workspace settings'));
    await tester.pumpAndSettle();
    await tester.tap(_row('lead harness, hermes'));
    await tester.pumpAndSettle();
    await tester.tap(_row('claude, claude'));
    await tester.pumpAndSettle();
    expect(holder.sets.last, (AgentRole.lead, const RoleChoice(harness: 'claude')));

    await tester.tap(find.bySemanticsLabel('Back to Workspace settings'));
    await tester.pumpAndSettle();
    await tester.tap(_row('lead harness, hermes'));
    await tester.pumpAndSettle();
    await tester.ensureVisible(_row('antigravity, agy'));
    await tester.tap(_row('antigravity, agy'));
    await tester.pumpAndSettle();
    expect(holder.sets.last, (AgentRole.lead, const RoleChoice(harness: 'agy')));
    semantics.dispose();
  });

  testWidgets('opening it under a listener that the reads notify builds without a build-phase error', (tester) async {
    tester.view.physicalSize = const Size(1440, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    // The app's sheet rebuilds on the controller, and a read notifies it.
    final controller = ValueNotifier(0);
    addTearDown(controller.dispose);
    final holder = _Holder(_state());
    await tester.pumpWidget(MaterialApp(
      home: Material(
        child: ListenableBuilder(
          listenable: controller,
          builder: (_, _) => WorkspaceMenu(
            state: holder.state,
            workspace: holder.state.workspaceById('w17')!,
            startAt: 5,
            onClose: () {},
            onReadSettings: () {
              holder.reads.add('nails');
              controller.value++;
            },
            onReadModels: (harness) {
              holder.models.add(harness);
              controller.value++;
            },
            onStart: (_) {},
          ),
        ),
      ),
    ));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(holder.reads, ['nails']);
    expect(holder.models, ['hermes', 'codex']);
  });
}
