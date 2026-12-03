import 'dart:convert';

import 'package:agent_terminal/proto/json.dart';
import 'package:agent_terminal/proto/messages.dart';
import 'package:agent_terminal/state/app_state.dart';
import 'package:agent_terminal/state/canvas_acts.dart';
import 'package:agent_terminal/state/canvas_aside.dart';
import 'package:agent_terminal/state/workspace_goals.dart';
import 'package:flutter_test/flutter_test.dart';

const _welcome =
    r'{"type":"welcome","proto":1,"host":"devbox","session":"pi","mirror_argv":["redil","mirror","{pane}"]}';

const _fleet = '{"type":"fleet","revision":3,"workspaces":[{"id":"w17","label":"nails","repo":"nails",'
    '"linked_worktree":false,"path":"/home/aguxez/workspace/nails","panes":[],'
    '"channel":{"id":"nails","on_hold":0,"in_play":2,"goals":[]}}]}';

const _log = '{"type":"channel","channel":"nails","from":0,"start":true,"entries":['
    '{"kind":"goal","id":"21","by":{"kind":"you"},"at":100,"text":"Add Spanish","state":"working","tasks":0},'
    '{"kind":"goal","id":"45","by":{"kind":"you"},"at":101,"text":"Move images","state":"ready","tasks":0}]}';

const _canvas = '{"type":"canvas","channel":"nails","canvas":{"goals":['
    '{"id":"21","title":"Add Spanish","state":"working","at":100,"moved_at":200},'
    '{"id":"45","title":"Move images","state":"ready","at":101,"parked":400,"moved_at":170}],'
    '"notes":[{"id":"61","by":{"kind":"you"},"at":500,"text":"Staff photos"}]}}';

AppState _reduce(AppState state, String line) => reduce(state, ServerEvent(ServerMsg.fromJson(jsonObject(line))));

AppState _server({Connection connection = Connection.live}) {
  var state = const AppState();
  for (final line in [_welcome, _fleet, _log, _canvas]) {
    state = _reduce(state, line);
  }
  return reduce(state, ConnectionEvent(connection));
}

AppState _asked(AppState state, CanvasMutation asked) => state.copyWith(mutations: state.mutations.add(asked));

CanvasAside _aside(AppState server) {
  final view = viewOf(server);
  return canvasAside(view, 'w17', workspaceModel(view, 'w17'));
}

void main() {
  test('a parked goal leaves the canvas and its notes take none', () {
    final aside = _aside(_server());

    expect(aside.parked, {'45'});
    expect([for (final home in aside.homes) home.id], ['21']);
    expect(aside.shelf.parked.single.id, '45');
    expect(aside.shelf.parked.single.line, startsWith('parked · was quiet'));
    expect(aside.shelf.done, isEmpty);
  });

  test('a finished goal you marked says so on the shelf, not how long ago it ended', () {
    final at = DateTime(2026, 12, 2, 19, 21).millisecondsSinceEpoch ~/ 1000;
    final server = _reduce(
      _server(),
      '{"type":"canvas","channel":"nails","canvas":{"goals":['
      '{"id":"22","title":"Count no-shows","state":"done","at":100,"moved_at":200,"finished_at":200,'
      '"result":"PR #61 open for your review","reviewed":$at,'
      '"pr":{"number":61,"url":"https://example.invalid/pr/61","state":"open"}},'
      '{"id":"40","title":"Translate the email","state":"done","at":100,"moved_at":200,"finished_at":200,'
      '"result":"Drafts in the goal","reviewed":$at}]}}',
    );

    final view = viewOf(server);
    final shelf = canvasAside(view, 'w17', workspaceModel(view, 'w17'), now: DateTime(2026, 12, 2, 20)).shelf;

    expect(
      {for (final goal in shelf.done) goal.id: goal.line},
      {'22': 'PR #61 open for your review · you reviewed it 19:21', '40': 'Drafts in the goal · you read it 19:21'},
    );
  });

  test('a note on its way is drawn, says it waits offline, and gives way to the host\'s own', () {
    var server = _asked(
      _server(connection: Connection.reconnecting),
      NoteAdd(id: 7, channel: 'nails', text: 'Waitlist', at: 600),
    );

    final card = _aside(server).loose.last;
    expect(card.id, 'p7');
    expect(card.label, endsWith('· sends when back'));
    expect(card.gatherable, isFalse);

    server = reduce(server, const ConnectionEvent(Connection.live));
    server = _reduce(server, '{"type":"canvas_acted","request":7,"id":"62"}');
    expect(server.canvasNames['p7'], '62');
    expect(_aside(server).loose.map((card) => card.id), ['61', '62']);

    server = _reduce(
      server,
      '{"type":"canvas","channel":"nails","canvas":{"notes":['
      '{"id":"61","by":{"kind":"you"},"at":500,"text":"Staff photos"},'
      '{"id":"62","by":{"kind":"you"},"at":600,"text":"Waitlist"}]}}',
    );
    expect(server.mutations.of<CanvasMutation>(), isEmpty);
    expect(_aside(server).loose.map((card) => card.id), ['61', '62']);
  });

  test('an edit that adds a photo and did not go stays on its one card, with what it was to carry', () {
    final taken = Media(id: 'ab' * 32, kind: MediaKind.photo);
    var server = _asked(_server(), NoteEdit(id: 7, channel: 'nails', note: '61', text: 'Staff photos', at: 600, kept: [taken]));
    expect(_aside(server).loose.map((card) => card.id), ['61']);

    server = _reduce(server, '{"type":"canvas_act_failed","request":7,"reason":"no board here"}');

    final card = _aside(server).loose.single;
    expect((card.id, card.text, card.label, card.unsent), ('61', 'Staff photos', '// not sent · text kept', true));
    expect(card.media.map((item) => item.id), [taken.id]);
    expect(viewOf(server).canvasRefusals('nails'), isEmpty);
  });

  NoteEdit edit({bool sent = true, String text = 'Staff pictures', Set<String> was = const {'Staff photos'}}) => NoteEdit(
        id: 7,
        channel: 'nails',
        note: '61',
        text: text,
        at: 600,
        was: {for (final words in was) noteReading(words, const [])},
        sent: sent,
      );

  String canvasWith(String words, {String id = '61'}) => _canvas.replaceFirst('Staff photos', words).replaceFirst('"61"', '"$id"');

  List<(String, String)> loose(AppState server) => [for (final card in _aside(server).loose) (card.id, card.text)];

  test('new words are drawn on their note, which says it waits while devbox is away', () {
    final server = _asked(_server(connection: Connection.reconnecting), edit(sent: false));

    final card = _aside(server).loose.single;
    expect((card.id, card.text), ('61', 'Staff pictures'));
    expect(card.label, endsWith('· sends when back'));
    expect(server.canvasWaiting('nails'), {'61'});
    expect(card.gatherable, isFalse);
  });

  test('an answer with the same id settles in place once the host shows the new words', () {
    var server = _reduce(_asked(_server(), edit()), '{"type":"canvas_acted","request":7,"id":"61"}');

    expect(server.canvasNames, isEmpty);
    expect(server.canvasWaiting('nails'), isEmpty);
    expect(loose(server), [('61', 'Staff pictures')]);
    server = _reduce(server, _canvas);
    expect(loose(server), [('61', 'Staff pictures')]);
    expect(server.mutations.of<NoteEdit>(), hasLength(1));

    server = _reduce(server, canvasWith('Staff pictures'));
    expect(server.mutations.of<CanvasMutation>(), isEmpty);
    expect(loose(server), [('61', 'Staff pictures')]);
  });

  test('an answered edit gives way to whatever else the host then holds', () {
    var server = _reduce(_asked(_server(), edit()), '{"type":"canvas_acted","request":7,"id":"61"}');
    server = _reduce(server, canvasWith('Staff portraits'));

    expect(server.mutations.of<CanvasMutation>(), isEmpty);
    expect(loose(server), [('61', 'Staff portraits')]);
  });

  test('words typed over an edit the host has not shown yet outlast the earlier words arriving', () {
    var server = _asked(_server(), edit(text: 'Staff portraits', was: {'Staff photos', 'Staff pictures'}));
    server = _reduce(server, '{"type":"canvas_acted","request":7,"id":"61"}');
    server = _reduce(server, canvasWith('Staff pictures'));

    expect(loose(server), [('61', 'Staff portraits')]);
    server = _reduce(server, canvasWith('Staff portraits'));
    expect(server.mutations.of<CanvasMutation>(), isEmpty);
  });

  for (final (way, refusal) in [
    ('the host refuses', '{"type":"canvas_act_failed","request":7,"reason":"no board here"}'),
    (
      'a host too old for it refuses',
      jsonEncode({
        'type': 'refused',
        'reason': 'unreadable message: unknown variant `edit_note`, expected one of `hello`, `add_note` at line 1 column 19',
      }),
    ),
  ]) {
    test('new words $way stay on the same note, unsent, and a note on its way is left alone', () {
      var server = _asked(_server(), edit());
      server = _asked(server, NoteAdd(id: 8, channel: 'nails', text: 'Waitlist', at: 600, sent: true));
      server = _reduce(server, refusal);
      server = _reduce(server, _canvas);

      final card = _aside(server).loose.first;
      expect((card.id, card.text, card.label), ('61', 'Staff pictures', '// not sent · text kept'));
      expect((card.unsent, card.unsentEdit), (true, true));
      expect([for (final each in _aside(server).loose) each.text], ['Staff pictures', 'Waitlist']);
      expect(server.canvasUnsent('nails'), contains('61'));
      expect(viewOf(server).canvasRefusals('nails'), isEmpty);
    });
  }

  test('new words that did not go are kept when their note is gone', () {
    var server = _reduce(_asked(_server(), edit()), '{"type":"canvas_act_failed","request":7,"reason":"#61 was discarded"}');
    server = _reduce(server, '{"type":"canvas","channel":"nails","canvas":{}}');

    expect(loose(server), [('61', 'Staff pictures')]);
  });

  test('an edit the link dropped under is asked again unless the host already shows it', () {
    var server = reduce(_asked(_server(), edit()), const ConnectionEvent(Connection.reconnecting));
    final waiting = server.mutations.of<NoteEdit>().single;
    expect((waiting.unsent, waiting.delivery), (true, Delivery.unconfirmed));

    server = _reduce(server, _canvas);
    expect(server.mutations.of<NoteEdit>(), hasLength(1));
    server = _reduce(server, canvasWith('Staff pictures'));
    expect(server.mutations.of<NoteEdit>(), isEmpty);
  });

  test('a note keeps its id whatever an edit changes', () {
    final photo = Media(id: 'ab' * 32, kind: MediaKind.photo);
    NoteEdit carrying(String text, List<Media> kept) => NoteEdit(id: 7, channel: 'nails', note: '61', text: text, at: 600, kept: kept);

    for (final edit in [carrying('Both', [photo]), carrying('None', const []), carrying(' ', [photo])]) {
      expect(edit.noteId, '61');
      expect(_aside(_asked(_server(), edit)).loose.single.id, '61');
    }
  });

  test('an edit of files alone settles once the host shows them, not before', () {
    final photo = Media(id: 'ab' * 32, kind: MediaKind.photo);
    final added = NoteEdit(
      id: 7,
      channel: 'nails',
      note: '61',
      text: 'Staff photos',
      at: 600,
      kept: [photo],
      was: {noteReading('Staff photos', const [])},
      sent: true,
    );
    var server = _reduce(_asked(_server(), added), '{"type":"canvas_acted","request":7,"id":"61"}');
    server = _reduce(server, _canvas);
    expect(server.mutations.of<NoteEdit>(), hasLength(1));
    expect(_aside(server).loose.single.media.single.id, photo.id);

    server = _reduce(server, canvasWith('Staff photos').replaceFirst('"at":500', '"at":500,"media":[{"id":"${photo.id}","kind":"photo"}]'));
    expect(server.mutations.of<CanvasMutation>(), isEmpty);
    expect(server.canvasNames, isEmpty);
    expect(_aside(server).loose.single.media.single.id, photo.id);
  });

  test('a refused act reads as what did not happen, over the reason', () {
    var server = _asked(_server(), NoteActing(id: 8, channel: 'nails', notes: ['61'], act: const FileNotes('21')));
    expect(_aside(server).loose, isEmpty);
    expect(_aside(server).handed['21']!.single.id, '61');

    server = _reduce(server, '{"type":"canvas_act_failed","request":8,"reason":"#61 is not a note"}');

    expect(_aside(server).loose.single.id, '61');
    expect(viewOf(server).canvasRefusals('nails'), [(request: 8, line: "// #61 wasn't filed", reason: '#61 is not a note')]);
  });

  test('a thought asked for waits on the canvas, and one the host refuses offers itself again', () {
    var server = _asked(_server(), ThinkAsking(id: 9, channel: 'nails', kind: ThinkKind.think, notes: ['61'], at: 600));
    expect(_aside(server).thoughts.single.cards.single.label, '// reading 1 note…');

    server = _reduce(server, '{"type":"canvas_act_failed","request":9,"reason":"no headless agent"}');

    final card = _aside(server).thoughts.single.cards.single;
    expect(card.label, "// it didn't think it through");
    expect(card.failure, 'no headless agent');
    expect(card.gatherable, isFalse);
  });

  test('an act given offline draws nothing and is queued behind the answers', () {
    final server = _asked(
      _server(connection: Connection.reconnecting),
      GoalActing(id: 10, channel: 'nails', goal: '21', act: GoalAct.park, at: 600),
    );

    expect(server.mutations.of<GoalActing>().single.queued, isTrue);
    expect(_aside(server).parked, {'45'});
  });

  test('a park that left and was not answered waits for the canvas, which may already show it', () {
    var server = _asked(_server(), GoalActing(id: 10, channel: 'nails', goal: '21', act: GoalAct.park, at: 600, sent: true));
    expect(_aside(server).parked, {'21', '45'});

    server = reduce(server, const ConnectionEvent(Connection.reconnecting));
    final waiting = server.mutations.of<GoalActing>().single;
    expect((waiting.unsent, waiting.queued), (true, false));

    server = _reduce(server, _canvas.replaceFirst('"at":100,"moved_at":200', '"at":100,"parked":600,"moved_at":200'));
    expect(server.mutations.of<GoalActing>(), isEmpty);
  });

  test('a nudge the host never answered is dropped rather than typed twice', () {
    var server = _asked(_server(), GoalActing(id: 10, channel: 'nails', goal: '21', act: GoalAct.nudge, at: 600, sent: true));

    server = reduce(server, const ConnectionEvent(Connection.reconnecting));

    expect(server.mutations.of<GoalActing>(), isEmpty);
  });

  test('a note is drawn on a workspace whose host sent no canvas', () {
    var server = const AppState();
    for (final line in [_welcome, _fleet, _log]) {
      server = _reduce(server, line);
    }
    server = reduce(server, const ConnectionEvent(Connection.live));

    server = _asked(server, NoteAdd(id: 7, channel: 'nails', text: 'Waitlist', at: 600, sent: true));

    final card = _aside(server).loose.single;
    expect((card.id, card.text), ('p7', 'Waitlist'));
    final drawn = viewOf(server).canvases['nails'];
    expect(identical(viewOf(server.copyWith(refused: 'other')).canvases['nails'], drawn), isTrue);
  });

  test('a host too old to read add_note leaves every note on its way unsent, its words kept', () {
    var server = _asked(_server(), NoteAdd(id: 7, channel: 'nails', text: 'Waitlist', at: 600, sent: true));
    server = _asked(server, NoteAdd(id: 8, channel: 'nails', text: 'Gift cards', at: 601));

    for (final other in ['refused', 'unreadable message: unknown variant `think`']) {
      final kept = _reduce(server, jsonEncode({'type': 'refused', 'reason': other}));
      expect(kept.canvasUnsent('nails'), isEmpty, reason: other);
    }

    server = _reduce(
      server,
      jsonEncode({
        'type': 'refused',
        'reason': 'unreadable message: unknown variant `add_note`, expected one of `hello`, `post` at line 1 column 18',
      }),
    );

    expect(server.canvasUnsent('nails'), {'p7', 'p8'});
    expect(
      [for (final card in _aside(server).loose) if (card.unsent) (card.text, card.label)],
      [('Waitlist', '// not sent · text kept'), ('Gift cards', '// not sent · text kept')],
    );
  });

  test('the same queue is handed back until what is asked changes', () {
    final server = _asked(_server(), NoteAdd(id: 7, channel: 'nails', text: 'Waitlist', at: 600));
    final queue = server.canvasQueue;
    final drawn = viewOf(server).canvases['nails'];

    final other = reduce(server, const ConnectionEvent(Connection.reconnecting));

    expect(identical(other.canvasQueue, queue), isTrue);
    expect(identical(viewOf(other).canvases['nails'], drawn), isTrue);
  });
}
