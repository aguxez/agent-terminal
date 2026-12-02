import 'package:agent_terminal/proto/json.dart';
import 'package:agent_terminal/proto/messages.dart';
import 'package:agent_terminal/state/app_state.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/nails.dart';

void main() {
  test("a post is landed by the goal that carries its id", () {
    var state = nailsState(nailsGoals);
    state = postSent(
      state,
      PendingPost(request: 7, channel: 'nails', text: 'Send a digest every Monday.'),
    );
    state = reduce(state, ServerEvent(ServerMsg.fromJson(jsonObject('{"type":"posted","request":7,"id":"29"}'))));
    expect(state.posts.keys, [7], reason: 'posted, not on the board yet');
    final from = state.channelById('nails')!.entries.length;
    state = reduce(state, ServerEvent(ServerMsg.fromJson(jsonObject(
        '{"type":"channel","channel":"nails","from":$from,"entries":[$nailsWaiting]}'))));
    expect(state.posts, isEmpty);
  });

  group('closing a goal is tracked until the host answers', () {
    AppState sent() => closeGoalSent(nailsState(nailsGoals), const GoalClose(request: 4, channel: 'nails', goal: '23'));

    test('sent', () {
      expect(sent().closes.keys, ['23']);
      expect(sent().closes['23']?.failure, isNull);
    });

    test('closed: it leaves', () {
      final state = reduce(sent(), ServerEvent(ServerMsg.fromJson(jsonObject('{"type":"goal_closed","request":4}'))));
      expect(state.closes, isEmpty);
    });

    test('failed: it keeps why', () {
      final state = reduce(sent(), ServerEvent(ServerMsg.fromJson(jsonObject(
          '{"type":"close_goal_failed","request":4,"reason":"no goal 23"}'))));
      expect(state.closes['23']?.failure, 'no goal 23');
    });

    test("another request's answer changes nothing", () {
      final state = reduce(sent(), ServerEvent(ServerMsg.fromJson(jsonObject('{"type":"goal_closed","request":5}'))));
      expect(state.closes.keys, ['23']);
    });

    test('a dropped link says it did not land, as Close workspace does', () {
      final state = reduce(sent(), const ConnectionEvent(Connection.reconnecting));
      expect(state.closes['23']?.failure, 'the connection dropped');
    });
  });
}
