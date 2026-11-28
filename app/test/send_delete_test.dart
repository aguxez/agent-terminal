import 'package:agent_terminal/proto/messages.dart';
import 'package:agent_terminal/state/app_state.dart';
import 'package:flutter_test/flutter_test.dart';

/// Decision CF: Delete takes a message that will not finish sending off this
/// phone only, and whatever the host says about it afterwards finds nothing to
/// change.
void main() {
  const sentAt = 1762880000;

  group('deleting a prompt', () {
    test('drops it from the pane and leaves what else is pending', () {
      var state = promptSent(const AppState(), 'p', 'deploy', sentAt);
      state = promptSent(state, 'p', 'and tag it', sentAt + 1);
      final stuck = state.pending['p']!.first;

      state = dropPending(state, stuck);

      expect([for (final p in state.pending['p']!) p.text], ['and tag it']);
    });

    test('an answer after it is a no-op', () {
      var state = promptSent(const AppState(), 'p', 'deploy', sentAt);
      final stuck = state.pending['p']!.single;
      state = dropPending(state, stuck);

      final failed = sendFailed(state, stuck.id, 'no pane');

      expect(identical(failed, state), isTrue);
      expect(failed.pending['p'] ?? const <PendingPrompt>[], isEmpty);
    });

    test('the turns show it if the agent did get it', () {
      var state = promptSent(const AppState(), 'p', 'deploy', sentAt);
      state = dropPending(state, state.pending['p']!.single);

      state = reduce(
        state,
        ServerEvent(TurnsMsg(pane: 'p', from: 0, turns: const [YouTurn(text: 'deploy', at: sentAt, answered: false)])),
      );

      expect(state.pending['p'] ?? const <PendingPrompt>[], isEmpty);
      expect((state.turns['p']!.single as YouTurn).text, 'deploy');
    });

    test('deleting one that is already gone changes nothing', () {
      var state = promptSent(const AppState(), 'p', 'deploy', sentAt);
      final stuck = state.pending['p']!.single;
      state = dropPending(state, stuck);

      expect(identical(dropPending(state, stuck), state), isTrue);
    });
  });

  group('deleting a post', () {
    const post = PendingPost(request: 41, channel: 'nails', text: 'Ship it.');

    test('drops it and leaves the other posts', () {
      var state = postSent(const AppState(), post);
      state = postSent(state, const PendingPost(request: 42, channel: 'nails', text: 'Then tag it.'));

      state = dropPost(state, 41);

      expect([for (final p in state.pendingPosts('nails')) p.request], [42]);
    });

    test('the board acking it later brings nothing back', () {
      var state = postSent(const AppState(), post);
      state = dropPost(state, 41);

      final posted = reduce(state, const ServerEvent(PostedMsg(request: 41, id: '50')));

      expect(identical(posted, state), isTrue);
      expect(posted.pendingPosts('nails'), isEmpty);
    });

    test('the board refusing it later brings nothing back', () {
      var state = postSent(const AppState(), post);
      state = dropPost(state, 41);

      final failed = reduce(state, const ServerEvent(PostFailedMsg(request: 41, reason: 'board unavailable')));

      expect(identical(failed, state), isTrue);
    });

    test('a post nobody answered stays deleted when its wait ends', () {
      var state = postSent(const AppState(), post);
      state = dropPost(state, 41);

      expect(identical(postUnanswered(state, 41), state), isTrue);
    });
  });
}
