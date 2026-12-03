import 'package:agent_terminal/proto/messages.dart';
import 'package:agent_terminal/state/app_state.dart';
import 'package:flutter_test/flutter_test.dart';

Pane _pane(
  String id, {
  AgentStatus status = AgentStatus.working,
  int seq = 1,
  int completion = 1,
  bool seen = false,
  Member? member,
}) =>
    Pane(
      id: id,
      tab: 1,
      kind: AgentKind(
        harness: const OtherHarness('opencode'),
        status: status,
        completionSeq: completion,
        stateChangeSeq: seq,
      ),
      title: 'Fix the build',
      size: const GridSize(cols: 120, rows: 40),
      seen: seen,
      member: member,
    );

Workspace _ws(String id, List<Pane> panes, {String? repo, bool linked = false, String? path}) =>
    Workspace(id: id, label: id, repo: repo, linkedWorktree: linked, path: path, panes: panes);

FleetMsg _fleet(int revision, List<Workspace> workspaces) =>
    FleetMsg(Fleet(revision: revision, workspaces: workspaces));

void main() {
  group('fleet', () {
    test('arriving fleet replaces everything and quietens the connection', () {
      final state = reduce(
        const AppState(connection: Connection.connecting),
        ServerEvent(_fleet(3, [_ws('w1', [_pane('w1:p1')])])),
      );
      expect(state.revision, 3);
      expect(state.workspaces, hasLength(1));
      expect(state.connection, Connection.connecting);
      expect(state.hasFleet, isTrue);
    });

    test('only a fleet says herdr has no workspaces; welcome alone does not', () {
      const welcome = ServerEvent(Welcome(proto: 1, host: 'devbox', session: 'pi', mirrorArgv: []));
      var state = reduce(const AppState(), const ConnectionEvent(Connection.live));
      expect(state.fleetKnown, isFalse);
      state = reduce(state, welcome);
      expect(state.fleetKnown, isFalse);
      state = reduce(state, ServerEvent(_fleet(1, const [])));
      expect(state.fleetKnown, isTrue);
      state = reduce(state, welcome);
      expect(state.fleetKnown, isFalse, reason: 'a new connection has not told us yet');
    });

    test('an older fleet is dropped', () {
      var state = reduce(const AppState(), ServerEvent(_fleet(7, [_ws('w1', [_pane('w1:p1')])])));
      state = reduce(state, ServerEvent(_fleet(6, [_ws('w9', [])])));
      expect(state.revision, 7);
      expect(state.workspaces.single.id, 'w1');
    });

    test('welcome names the host, session and mirror argv', () {
      final state = reduce(
        const AppState(),
        const ServerEvent(Welcome(
          proto: 1,
          host: 'devbox',
          session: 'pi',
          mirrorArgv: ['redil', 'mirror', '{pane}'],
        )),
      );
      expect(state.host, 'devbox');
      expect(state.session, 'pi');
      expect(state.mirrorArgv, contains('{pane}'));
      expect(state.connection, Connection.live);
      expect(state.nextTry, isNull);
    });
  });

  group('changed and gone', () {
    test('a change upserts the pane in its workspace', () {
      var state = reduce(const AppState(), ServerEvent(_fleet(3, [_ws('w1', [_pane('w1:p1')])])));
      state = reduce(
        state,
        ServerEvent(ChangedMsg(
          revision: 4,
          workspace: 'w1',
          pane: _pane('w1:p1', status: AgentStatus.done, completion: 12),
        )),
      );
      expect(state.revision, 4);
      expect(state.paneById('w1:p1')!.status, AgentStatus.done);
      expect(state.paneById('w1:p1')!.agent!.completionSeq, 12);
    });

    test('a change adds a pane it has not seen', () {
      var state = reduce(const AppState(), ServerEvent(_fleet(3, [_ws('w1', [])])));
      state = reduce(
        state,
        ServerEvent(ChangedMsg(revision: 4, workspace: 'w1', pane: _pane('w1:p9'))),
      );
      expect(state.workspaces.single.panes, hasLength(1));
    });

    test('a stale change is dropped by revision', () {
      var state = reduce(const AppState(), ServerEvent(_fleet(5, [_ws('w1', [_pane('w1:p1')])])));
      state = reduce(
        state,
        ServerEvent(ChangedMsg(
          revision: 5,
          workspace: 'w1',
          pane: _pane('w1:p1', status: AgentStatus.blocked),
        )),
      );
      expect(state.paneById('w1:p1')!.status, AgentStatus.working);
    });

    test('a change for an unknown workspace is ignored', () {
      final state = reduce(
        const AppState(revision: 1),
        ServerEvent(ChangedMsg(revision: 2, workspace: 'nope', pane: _pane('w9:p1'))),
      );
      expect(state.revision, 1);
      expect(state.workspaces, isEmpty);
    });

    test('gone drops the pane, its question and its turns', () {
      var state = reduce(const AppState(), ServerEvent(_fleet(3, [_ws('w1', [_pane('w1:p1')])])));
      state = reduce(
        state,
        const ServerEvent(AskedMsg(Question(
          pane: 'w1:p1',
          episode: 1,
          text: 'Run it?',
          kind: ApproveQuestion('git push'),
        ))),
      );
      state = reduce(
        state,
        const ServerEvent(TurnsMsg(pane: 'w1:p1', from: 0, turns: [ToolTurn(verb: 'ran', title: 'x')])),
      );
      state = reduce(state, const ServerEvent(GoneMsg(revision: 5, pane: 'w1:p1')));
      expect(state.panes, isEmpty);
      expect(state.questions, isEmpty);
      expect(state.turns, isEmpty);
    });
  });

  group('a worker a lead starts', () {
    const lead = Member(lead: true);
    const worker = Member(workerOf: 'w1:p1');

    test('taking its place in a later change takes decision AE\'s light', () {
      var state = reduce(const AppState(), ServerEvent(_fleet(3, [_ws('w1', [_pane('w1:p1', member: lead)])])));
      state = reduce(
        state,
        ServerEvent(ChangedMsg(revision: 4, workspace: 'w1', pane: _pane('w1:p9', member: worker))),
      );
      expect(state.joined.keys, ['w1:p9']);
    });

    test('a fleet that gains one after the app knows the fleet lights it', () {
      var state = reduce(const AppState(), ServerEvent(_fleet(3, [_ws('w1', [_pane('w1:p1', member: lead)])])));
      state = reduce(
        state,
        ServerEvent(_fleet(4, [
          _ws('w1', [_pane('w1:p1', member: lead), _pane('w1:p9', member: worker)]),
        ])),
      );
      expect(state.joined.keys, ['w1:p9']);
    });

    test('a worker in the snapshot does not light: it was already there', () {
      final state = reduce(
        const AppState(),
        ServerEvent(_fleet(3, [_ws('w1', [_pane('w1:p1', member: lead), _pane('w1:p9', member: worker)])])),
      );
      expect(state.joined, isEmpty);
    });

    test('a reconnect answers with the fleet again, and nothing lights', () {
      var state = reduce(const AppState(), ServerEvent(_fleet(3, [_ws('w1', [_pane('w1:p1', member: lead)])])));
      state = reduce(
        state,
        const ServerEvent(Welcome(proto: 1, host: 'devbox', session: 'pi', mirrorArgv: [])),
      );
      state = reduce(
        state,
        ServerEvent(_fleet(1, [
          _ws('w1', [_pane('w1:p1', member: lead), _pane('w1:p9', member: worker)]),
        ])),
      );
      expect(state.joined, isEmpty, reason: 'a snapshot on a new connection is not a worker joining');
    });

    test('an agent the fleet already held, and one bound without a lead, do not light', () {
      var state = reduce(const AppState(), ServerEvent(_fleet(3, [_ws('w1', [_pane('w1:p1', member: lead)])])));
      state = reduce(
        state,
        ServerEvent(ChangedMsg(revision: 4, workspace: 'w1', pane: _pane('w1:p2', member: const Member()))),
      );
      state = reduce(
        state,
        ServerEvent(ChangedMsg(revision: 5, workspace: 'w1', pane: _pane('w1:p3'))),
      );
      expect(state.joined, isEmpty);
    });

    test('gone forgets the join it carries', () {
      var state = reduce(const AppState(), ServerEvent(_fleet(3, [_ws('w1', [_pane('w1:p1', member: lead)])])));
      state = reduce(
        state,
        ServerEvent(ChangedMsg(revision: 4, workspace: 'w1', pane: _pane('w1:p9', member: worker))),
      );
      state = reduce(state, const ServerEvent(GoneMsg(revision: 5, pane: 'w1:p9')));
      expect(state.joined, isEmpty);
    });
  });

  group('questions', () {
    test('an asked question is stored per pane with its episode', () {
      final state = reduce(
        const AppState(),
        const ServerEvent(AskedMsg(Question(
          pane: 'w1:p1',
          episode: 40,
          text: 'Run this command?',
          kind: ApproveQuestion('git push'),
        ))),
      );
      expect(state.questionFor('w1:p1')!.episode, 40);
      expect(state.questionFor('w1:p1')!.kind, isA<ApproveQuestion>());
    });

    test('resolved clears only its own episode', () {
      var state = reduce(
        const AppState(),
        const ServerEvent(AskedMsg(Question(
          pane: 'w1:p1',
          episode: 40,
          text: 'q',
          kind: TextQuestion(),
        ))),
      );
      state = reduce(state, const ServerEvent(ResolvedMsg(pane: 'w1:p1', episode: 39)));
      expect(state.questionFor('w1:p1'), isNotNull);
      state = reduce(state, const ServerEvent(ResolvedMsg(pane: 'w1:p1', episode: 40)));
      expect(state.questionFor('w1:p1'), isNull);
    });

    test('an older episode cannot replace a newer question', () {
      var state = reduce(
        const AppState(),
        const ServerEvent(AskedMsg(Question(
          pane: 'w1:p1',
          episode: 41,
          text: 'newer',
          kind: TextQuestion(),
        ))),
      );
      state = reduce(
        state,
        const ServerEvent(AskedMsg(Question(
          pane: 'w1:p1',
          episode: 40,
          text: 'older',
          kind: TextQuestion(),
        ))),
      );
      expect(state.questionFor('w1:p1')!.text, 'newer');
    });

    test('the answer carries the question episode, and none when it is gone', () {
      var state = reduce(
        const AppState(),
        const ServerEvent(AskedMsg(Question(
          pane: 'w1:p1',
          episode: 40,
          text: 'q',
          kind: ChooseQuestion(['a', 'b']),
        ))),
      );
      final msg = answerMessage(state, 'w1:p1', const PickAnswer(1))!;
      expect(msg.episode, 40);
      expect(msg.answer.toJson(), {'kind': 'pick', 'value': 1});

      state = reduce(state, const ServerEvent(ResolvedMsg(pane: 'w1:p1', episode: 40)));
      expect(answerMessage(state, 'w1:p1', const AllowAnswer()), isNull);
    });
  });

  group('syncing', () {
    AppState live() {
      var state = reduce(
        const AppState(),
        const ServerEvent(Welcome(proto: 1, host: 'devbox', session: 'pi', mirrorArgv: [])),
      );
      state = reduce(state, ServerEvent(_fleet(1, [
        _ws('w1', [
          Pane(
            id: 'h',
            tab: 1,
            kind: const AgentKind(
              harness: HermesHarness(),
              status: AgentStatus.idle,
              completionSeq: 1,
              stateChangeSeq: 1,
            ),
            title: 'hermes',
            size: null,
            seen: true,
          ),
          _pane('c'),
        ]),
      ])));
      return state;
    }

    const turns = ServerEvent(TurnsMsg(pane: 'h', from: 0, turns: [
      YouTurn(text: 'hi', at: 1, answered: true),
    ]));

    test('a Hermes chat syncs until its turns arrive on this connection', () {
      var state = live();
      expect(isSyncing(state, 'h'), isTrue);
      state = reduce(state, turns);
      expect(isSyncing(state, 'h'), isFalse);
      state = reduce(
        state,
        const ServerEvent(Welcome(proto: 1, host: 'devbox', session: 'pi', mirrorArgv: [])),
      );
      expect(isSyncing(state, 'h'), isTrue, reason: 'a new connection knows nothing yet');
    });

    test('asking again makes a synced chat sync', () {
      final state = reduce(live(), turns);
      expect(isSyncing(syncing(state, 'h'), 'h'), isTrue);
    });

    test('panes the host sends no turns for never sync', () {
      expect(isSyncing(live(), 'c'), isFalse);
    });

    test('every harness with an adapter has turns, others and shells do not', () {
      Pane agent(String id, Harness harness) => Pane(
            id: id,
            tab: 1,
            kind: AgentKind(harness: harness, status: AgentStatus.idle, completionSeq: 0, stateChangeSeq: 0),
            title: '',
            size: null,
            seen: true,
          );
      final state = reduce(
        const AppState(),
        ServerEvent(_fleet(1, [
          _ws('w1', [
            agent('h', const HermesHarness()),
            agent('cl', const ClaudeHarness()),
            agent('cx', const CodexHarness()),
            agent('ag', const AntigravityHarness()),
            agent('o', const OtherHarness('opencode')),
          ]),
        ])),
      );
      expect([for (final id in ['h', 'cl', 'cx', 'ag', 'o', 'missing']) hasTurns(state, id)], [true, true, true, true, false, false]);
    });

    test('off the link the connection line speaks, not the sync', () {
      final state = reduce(live(), const ConnectionEvent(Connection.reconnecting));
      expect(isSyncing(state, 'h'), isFalse);
    });
  });

  group('turns', () {
    test('from 0 replaces, a later batch appends', () {
      var state = reduce(
        const AppState(),
        const ServerEvent(TurnsMsg(pane: 'p', from: 0, turns: [
          YouTurn(text: 'build it', at: 1, answered: false),
          ToolTurn(verb: 'ran', title: 'cargo build'),
        ])),
      );
      state = reduce(
        state,
        const ServerEvent(TurnsMsg(pane: 'p', from: 2, turns: [
          AgentTurn(text: 'done', complete: true),
        ])),
      );
      expect(state.turns['p']!.map((t) => t.runtimeType), [YouTurn, ToolTurn, AgentTurn]);
    });

    test('a batch that rewrites the tail replaces from its index', () {
      var state = reduce(
        const AppState(),
        const ServerEvent(TurnsMsg(pane: 'p', from: 0, turns: [
          YouTurn(text: 'a', at: 1, answered: false),
          AgentTurn(text: 'partial', complete: false),
        ])),
      );
      state = reduce(
        state,
        const ServerEvent(TurnsMsg(pane: 'p', from: 1, turns: [
          AgentTurn(text: 'final', complete: true),
        ])),
      );
      expect((state.turns['p']![1] as AgentTurn).text, 'final');
      expect(state.turns['p'], hasLength(2));
    });

    test('a batch from beyond the end keeps what arrived', () {
      final state = reduce(
        const AppState(),
        const ServerEvent(TurnsMsg(pane: 'p', from: 9, turns: [AgentTurn(text: 'x', complete: true)])),
      );
      expect(state.turns['p'], hasLength(1));
    });

    test('turns are per pane', () {
      var state = reduce(
        const AppState(),
        const ServerEvent(TurnsMsg(pane: 'a', from: 0, turns: [AgentTurn(text: 'one', complete: true)])),
      );
      state = reduce(
        state,
        const ServerEvent(TurnsMsg(pane: 'b', from: 0, turns: [AgentTurn(text: 'two', complete: true)])),
      );
      expect((state.turns['a']!.single as AgentTurn).text, 'one');
      expect((state.turns['b']!.single as AgentTurn).text, 'two');
    });
  });

  group('connection and refusals', () {
    test('backoff state carries the next try and clears it when live', () {
      var state = reduce(
        const AppState(),
        const ConnectionEvent(Connection.offline, nextTry: Duration(seconds: 10)),
      );
      expect(state.nextTry, const Duration(seconds: 10));
      state = reduce(state, const ConnectionEvent(Connection.reconnecting));
      expect(state.nextTry, isNull);
    });

    test('a refusal is kept until cleared', () {
      var state = reduce(const AppState(), const ServerEvent(RefusedMsg('question already answered')));
      expect(state.refused, 'question already answered');
      state = state.copyWith(clearRefused: true);
      expect(state.refused, isNull);
    });

    test('a refusal about something else leaves a registration in flight', () {
      const registering = AppState(push: PushRegistering(4));
      final state = reduce(
        registering,
        const ServerEvent(RefusedMsg('w1:p1 is not in this session')),
      );
      expect(state.push, isA<PushRegistering>());
      expect((state.push as PushRegistering).request, 4);
      expect(state.refused, 'w1:p1 is not in this session');
    });

    test('a host too old to read register_push reads as unsupported', () {
      for (final reason in ['unreadable message: unknown variant `register_push`', 'unreadable message']) {
        final state = reduce(const AppState(push: PushRegistering(4)), ServerEvent(RefusedMsg(reason)));
        expect(state.push, isA<PushUnsupported>(), reason: reason);
      }
    });
  });

  group('opening an agent', () {
    test('marking opened clears the done check once', () {
      var state = reduce(
        const AppState(),
        ServerEvent(_fleet(3, [_ws('w1', [_pane('w1:p1', status: AgentStatus.done, seen: false)])])),
      );
      final server = state;
      state = markOpened(state, 'w1:p1');
      expect(state.paneById('w1:p1')!.seen, isFalse, reason: 'the fleet stays what the host said');
      expect(viewOf(state).paneById('w1:p1')!.seen, isTrue);
      final again = markOpened(viewOf(state), 'w1:p1');
      expect(identical(again, viewOf(state)), isTrue, reason: 'seen already: nothing more to draw');
      expect(identical(state.workspaces, server.workspaces), isTrue);
    });

    test('reducing leaves the state it was given untouched', () {
      final base = reduce(const AppState(), ServerEvent(_fleet(3, [_ws('w1', [_pane('w1:p1')])])));
      final refused = reduce(base, const ServerEvent(RefusedMsg('x')));
      expect(refused.refused, 'x');
      expect(base.refused, isNull);
      expect(base.workspaces, hasLength(1));
    });
  });

  group('prompts sent from the phone', () {
    const sentAt = 1762880000;
    AppState turns(AppState state, List<Turn> turns) =>
        reduce(state, ServerEvent(TurnsMsg(pane: 'p', from: 0, turns: turns)));
    const welcome = ServerEvent(Welcome(proto: 1, host: 'devbox', session: 'pi', mirrorArgv: []));
    List<Delivery> deliveries(AppState state) =>
        [for (final p in state.pending['p'] ?? const <PendingPrompt>[]) p.delivery];

    test('a sent prompt shows until the host stores it', () {
      var state = turns(const AppState(), const [YouTurn(text: 'yes', at: sentAt - 600, answered: false)]);
      state = promptSent(state, 'p', 'yes', sentAt);
      expect(deliveries(state), [Delivery.sending]);

      state = turns(state, const [
        YouTurn(text: 'yes', at: sentAt - 600, answered: false),
        AgentTurn(text: 'working', complete: false),
      ]);
      expect(deliveries(state), [Delivery.sending], reason: 'an older identical prompt is not this one');

      state = turns(state, const [
        AgentTurn(text: 'working', complete: true),
        YouTurn(text: 'yes', at: sentAt + 1, answered: false),
      ]);
      expect(deliveries(state), isEmpty);
    });

    test('the queue dock confirms a prompt, clipped to the pane width', () {
      var state = promptSent(const AppState(), 'p', 'then run the smoke tests on staging', sentAt);
      state = turns(state, const [
        YouTurn(text: 'then run the smoke…', at: null, answered: false, queued: true),
      ]);
      expect(deliveries(state), isEmpty);
    });

    test('a prompt the host never got is unconfirmed after a reconnect', () {
      var state = promptSent(const AppState(), 'p', 'deploy', sentAt);
      state = reduce(state, welcome);
      expect(deliveries(state), [Delivery.checking]);

      state = turns(state, const [AgentTurn(text: 'done', complete: true)]);
      expect(deliveries(state), [Delivery.unconfirmed]);

      state = dropPending(state, state.pending['p']!.single);
      expect(deliveries(state), isEmpty);
    });

    test('a prompt that arrived before the drop is confirmed after it', () {
      var state = promptSent(const AppState(), 'p', 'deploy', sentAt);
      state = reduce(state, welcome);
      state = turns(state, const [YouTurn(text: 'deploy', at: sentAt, answered: false)]);
      expect(deliveries(state), isEmpty);
    });

    List<(String, bool)> inked(AppState before, AppState now) =>
        [for (final (:turn, :wasQueued) in justDelivered(before, now, 'p')) (turn.text, wasQueued)];

    test('a prompt inks once, when the host stores it', () {
      final old = turns(const AppState(), const [YouTurn(text: 'yes', at: sentAt - 600, answered: false)]);
      final sent = promptSent(old, 'p', 'yes', sentAt);
      expect(inked(old, sent), isEmpty);

      final stored = turns(sent, const [
        YouTurn(text: 'yes', at: sentAt - 600, answered: false),
        YouTurn(text: 'yes', at: sentAt + 1, answered: false),
      ]);
      expect(inked(sent, stored), [('yes', false)], reason: 'the new one, not the older identical prompt');

      final again = turns(stored, const [
        YouTurn(text: 'yes', at: sentAt - 600, answered: false),
        YouTurn(text: 'yes', at: sentAt + 1, answered: false),
        AgentTurn(text: 'ok', complete: false),
      ]);
      expect(inked(stored, again), isEmpty);
    });

    test('a queued prompt stays outlined, and inks when the harness takes it', () {
      final sent = promptSent(const AppState(), 'p', 'then run the smoke tests on staging', sentAt);
      final held = turns(sent, const [
        YouTurn(text: 'then run the smoke…', at: null, answered: false, queued: true),
      ]);
      expect(inked(sent, held), isEmpty);

      final taken = turns(held, const [
        YouTurn(text: 'then run the smoke tests on staging', at: sentAt + 9, answered: false),
      ]);
      expect(inked(held, taken), [('then run the smoke tests on staging', true)]);
    });

    test('a held "yes" does not ink a later message that only starts with it', () {
      final sent = promptSent(const AppState(), 'p', 'yes', sentAt);
      final held = turns(sent, const [YouTurn(text: 'yes', at: null, answered: false, queued: true)]);
      final taken = turns(held, const [
        YouTurn(text: 'yes, also run the tests', at: sentAt + 5, answered: false),
      ]);
      expect(inked(held, taken), isEmpty);
    });

    test('messages typed elsewhere do not ink', () {
      final before = turns(const AppState(), const [AgentTurn(text: 'done', complete: true)]);
      final now = turns(before, const [
        AgentTurn(text: 'done', complete: true),
        YouTurn(text: 'from the laptop', at: sentAt, answered: false),
      ]);
      expect(inked(before, now), isEmpty);
    });

    test('a slash command never waits, and /clear empties the chat', () {
      var state = turns(const AppState(), const [YouTurn(text: 'hi', at: sentAt - 60, answered: true)]);
      state = promptSent(state, 'p', '/clear', sentAt);
      expect(deliveries(state), isEmpty);

      state = turns(state, const []);
      expect(state.turns['p'], isEmpty);
    });
  });

  group('starting an agent', () {
    const launcher = Launcher(kind: 'hermes', args: ['--tui']);

    test('the welcome names what the host can start; an older host names none', () {
      final state = reduce(
        const AppState(),
        const ServerEvent(Welcome(
          proto: 1,
          host: 'devbox',
          session: 'pi',
          mirrorArgv: [],
          launchers: [launcher],
        )),
      );
      expect(state.launchers.single.kind, 'hermes');
      expect(state.launchers.single.command, 'hermes --tui');

      final older = reduce(
        const AppState(),
        const ServerEvent(Welcome(proto: 1, host: 'devbox', session: 'pi', mirrorArgv: [])),
      );
      expect(older.launchers, isEmpty);
    });

    test('a start is in flight until the host answers that request', () {
      var state = startRequested(
        const AppState(connection: Connection.live),
        const AgentStart(request: 4, workspace: 'w1', kind: 'hermes'),
      );
      expect(state.starting?.request, 4);
      expect(canStart(state), isFalse, reason: 'one start at a time');

      state = reduce(state, const ServerEvent(StartedMsg(request: 3, pane: 'w1:p4')));
      expect(state.starting, isNotNull, reason: "another request's answer is not ours");

      state = reduce(state, const ServerEvent(StartedMsg(request: 4, pane: 'w1:p4')));
      expect(state.starting, isNull);
      expect(state.startedPane, 'w1:p4');
      expect(canStart(state), isTrue);
      expect(startNotesCleared(state).startedPane, isNull, reason: 'the app opens it once');
    });

    test('an answer nobody asked for is ignored', () {
      expect(reduce(const AppState(), const ServerEvent(StartedMsg(request: 1, pane: 'w1:p4')))
          .startedPane, isNull);
      expect(reduce(const AppState(), const ServerEvent(StartFailedMsg(request: 1, reason: 'x')))
          .startFailure, isNull);
    });

    test('a refused start keeps the kind and the host\'s reason', () {
      var state = startRequested(
        const AppState(connection: Connection.live),
        const AgentStart(request: 4, workspace: 'w1', kind: 'hermes'),
      );
      state = reduce(
        state,
        const ServerEvent(StartFailedMsg(request: 4, reason: 'agent_name_taken')),
      );
      expect(state.starting, isNull);
      expect(state.startFailure?.kind, 'hermes');
      expect(state.startFailure?.reason, 'agent_name_taken');
      expect(canStart(state), isTrue, reason: 'the row offers start again');
    });

    test('a start dies with the connection that carried it', () {
      var state = startRequested(
        const AppState(connection: Connection.live),
        const AgentStart(request: 4, workspace: 'w1', kind: 'hermes'),
      );
      state = reduce(state, const ConnectionEvent(Connection.reconnecting));
      expect(state.starting, isNull);
      expect(state.startFailure?.reason, 'the connection dropped');

      state = reduce(state, const ConnectionEvent(Connection.offline));
      expect(state.startFailure?.reason, 'the connection dropped', reason: 'kept for the menu');
    });

    test('nothing starts while the link is not live', () {
      expect(canStart(const AppState()), isFalse);
      expect(canStart(const AppState(connection: Connection.reconnecting)), isFalse);
      expect(canStart(const AppState(connection: Connection.offline)), isFalse);
      expect(canStart(const AppState(connection: Connection.live)), isTrue);
    });
  });

  group('working', () {
    const busy = Busy(verb: 'musing…', elapsed: 28, extras: ['opus 5.5']);

    test('the bar arrives, counts on and clears when the turn ends', () {
      var state = reduce(const AppState(), const ServerEvent(WorkingMsg(pane: 'w1:p1', busy: busy)));
      final working = state.working['w1:p1']!;
      expect(working.busy.verb, 'musing…');
      expect(working.elapsedAt(working.readAt.add(const Duration(seconds: 5))), 33);
      state = reduce(state, const ServerEvent(WorkingMsg(pane: 'w1:p1')));
      expect(state.working, isEmpty);
    });

    test('a bar without a clock has no elapsed time', () {
      final state = reduce(const AppState(), const ServerEvent(WorkingMsg(pane: 'w1:p1', busy: Busy())));
      expect(state.working['w1:p1']!.elapsedAt(DateTime.now()), isNull);
    });

    test('a new connection forgets every bar until the watches are answered again', () {
      var state = reduce(const AppState(), const ServerEvent(WorkingMsg(pane: 'w1:p1', busy: busy)));
      state = reduce(state, const ServerEvent(Welcome(proto: 1, host: 'devbox', session: 'pi', mirrorArgv: [])));
      expect(state.working, isEmpty);
    });
  });

  group('subagents', () {
    test('kept per pane until the last one reports, and dropped with the connection', () {
      const two = Subagents(live: 2, shown: [Subagent(goal: 'Lint the repo', elapsed: 3, activity: 'terminal')]);
      var state = reduce(const AppState(), const ServerEvent(SubagentsMsg(pane: 'w1:p1', subagents: two)));
      expect(state.subagents['w1:p1']?.live, 2);
      state = reduce(state, const ServerEvent(SubagentsMsg(pane: 'w1:p1', subagents: Subagents(live: 0, shown: []))));
      expect(state.subagents, isEmpty);
      state = reduce(state, const ServerEvent(SubagentsMsg(pane: 'w1:p1', subagents: two)));
      state = reduce(state, const ServerEvent(Welcome(proto: 1, host: 'devbox', session: 'pi', mirrorArgv: [])));
      expect(state.subagents, isEmpty);
    });

    test('background processes ride the same message and go with their last one', () {
      const none = Subagents(live: 0, shown: []);
      const one = Processes(live: 1, shown: [BackgroundProcess(command: 'npm run dev', elapsed: 12)]);
      var state = reduce(const AppState(), const ServerEvent(SubagentsMsg(pane: 'w1:p1', subagents: none, processes: one)));
      expect(state.processes['w1:p1']?.shown.single.command, 'npm run dev');
      expect(state.subagents, isEmpty);
      state = reduce(state, const ServerEvent(SubagentsMsg(pane: 'w1:p1', subagents: none)));
      expect(state.processes, isEmpty);
      state = reduce(state, const ServerEvent(SubagentsMsg(pane: 'w1:p1', subagents: none, processes: one)));
      state = reduce(state, const ServerEvent(Welcome(proto: 1, host: 'devbox', session: 'pi', mirrorArgv: [])));
      expect(state.processes, isEmpty);
    });
  });

  group('a channel post that landed', () {
    // A post the host took as message 13, still drawn as `sending` until the
    // log holds it.
    AppState sent() => postSent(
          const AppState(),
          const PendingPost(request: 7, channel: 'nails', text: 'add a reminder email').posted('13'),
        );

    AppState logged(AppState state, Map<String, Object?> entry) => reduce(
          state,
          ServerEvent(ServerMsg.fromJson({'type': 'channel', 'channel': 'nails', 'from': 0, 'entries': [entry]})),
        );

    Map<String, Object?> task(String id) => {
          'kind': 'task',
          'id': id,
          'by': {'kind': 'you'},
          'at': 1795340000,
          'title': 'add a reminder email',
          'state': 'working',
        };

    test('clears once the log holds it as a goal task', () {
      expect(logged(sent(), task('13')).posts, isEmpty);
    });

    test('stays on its way while the log holds it only as a message, which no goal is yet', () {
      final message = {
        'kind': 'message',
        'id': '13',
        'by': {'kind': 'you'},
        'at': 1795340000,
        'text': 'add a reminder email',
      };
      expect(logged(sent(), message).posts.keys, [7]);
    });

    test('stays sending while the log holds only another task', () {
      expect(logged(sent(), task('15')).posts.keys, [7]);
    });
  });
}
