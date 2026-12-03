import 'package:agent_terminal/proto/messages.dart';
import 'package:agent_terminal/state/app_state.dart';
import 'package:flutter_test/flutter_test.dart';

/// Draws [host] as the state's host until the server's host is [host].
final class _Rename extends Mutation {
  const _Rename(this.host, {required super.id, super.delivery, super.reason});

  final String host;

  @override
  AppState apply(AppState state) => state.host == host ? state : state.copyWith(host: host);

  @override
  bool settledBy(AppState server) => server.host == host;

  @override
  Mutation? dropped() => delivery == Delivery.sending ? withDelivery(Delivery.checking) : this;

  @override
  Mutation withDelivery(Delivery delivery, {String? reason}) =>
      _Rename(host, id: id, delivery: delivery, reason: reason ?? this.reason);
}

void main() {
  const server = AppState(host: 'devbox', connection: Connection.live);

  test('no mutations: the view is the server state itself', () {
    expect(identical(viewOf(server), server), isTrue);
  });

  test('a pending mutation draws on the view, never on the server state', () {
    final state = server.copyWith(mutations: Mutations.empty.add(const _Rename('pi', id: 1)));
    expect(state.host, 'devbox');
    expect(viewOf(state).host, 'pi');
    expect(identical(viewOf(state), viewOf(state)), isTrue);
  });

  test('a failed mutation rolls back: the view is the server again', () {
    final state = server.copyWith(
      mutations: Mutations.empty.add(const _Rename('pi', id: 1, delivery: Delivery.failed)),
    );
    expect(viewOf(state).host, 'devbox');
  });

  test('the later of two mutations wins', () {
    final state = server.copyWith(
      mutations: Mutations.empty.add(const _Rename('pi', id: 1)).add(const _Rename('lab', id: 2)),
    );
    expect(viewOf(state).host, 'lab');
  });

  test('the reducer settles a mutation the host state shows', () {
    final state = server.copyWith(mutations: Mutations.empty.add(const _Rename('pi', id: 1)));
    const welcome = Welcome(proto: 1, host: 'pi', session: 's', mirrorArgv: []);
    final next = reduce(state, const ServerEvent(welcome));
    expect(next.mutations.isEmpty, isTrue);
  });

  test('a dropped link asks each mutation what it is now', () {
    final state = server.copyWith(mutations: Mutations.empty.add(const _Rename('pi', id: 1)));
    final next = reduce(state, const ConnectionEvent(Connection.reconnecting));
    expect(next.mutations[1]?.delivery, Delivery.checking);
  });

  group('prompts and posts are mutations', () {
    const post = PendingPost(request: 7, channel: 'nails', text: 'ship it');

    test('a prompt and a post live in the queue, read back as today', () {
      var state = promptSent(server, 'p', 'deploy', 1762880000, id: 3);
      state = postSent(state, post);
      expect(state.pending['p']?.single.text, 'deploy');
      expect(state.posts.keys, [7]);
      expect(state.mutations.all.length, 2);
    });

    test('a prompt changing leaves the posts the same map, and the reverse', () {
      final state = postSent(promptSent(server, 'p', '', 1762880000, id: 3), post);
      final posts = state.posts;
      final pending = state.pending;
      final uploaded = updatePending(state, 3, (p) => p.withUploaded(0.5));
      expect(identical(uploaded.posts, posts), isTrue);
      expect(identical(uploaded.pending, pending), isFalse);
      final failed = updatePost(uploaded, 7, (p) => p.failed('board down'));
      expect(identical(failed.pending, uploaded.pending), isTrue);
    });

    test('nothing pending reads as the same empty maps', () {
      expect(identical(server.posts, const AppState().posts), isTrue);
      expect(identical(server.pending, const AppState().pending), isTrue);
    });

    test('the board showing the post settles it; the log never held it', () {
      final sent = reduce(postSent(server, post), const ServerEvent(PostedMsg(request: 7, id: '13')));
      expect(sent.posts[7]?.postedId, '13');
      final logged = reduce(
        sent,
        const ServerEvent(
          ChannelMsg(
            channel: 'nails',
            from: 0,
            entries: [ChannelGoal(id: '13', by: YouAuthor(), at: 1762880000, text: 'ship it', state: TaskState.working, tasks: 0)],
          ),
        ),
      );
      expect(logged.posts, isEmpty);
      expect(logged.mutations.isEmpty, isTrue);
    });

    test('a dropped link makes a sending post unconfirmed and leaves a prompt to the welcome', () {
      final state = postSent(promptSent(server, 'p', 'deploy', 1762880000, id: 3), post);
      final dropped = reduce(state, const ConnectionEvent(Connection.reconnecting));
      expect(dropped.posts[7]?.delivery, Delivery.unconfirmed);
      expect(dropped.pending['p']?.single.delivery, Delivery.sending);
    });

    group('a post never stays sending for good', () {
      const sent = PendingPost(request: 7, channel: 'nails', text: 'ship it', at: 1762880000);
      const mine = ChannelGoal(id: '13', by: YouAuthor(), at: 1762880002, text: 'ship it', state: TaskState.working, tasks: 0);

      AppState logged(AppState state, List<ChannelEntry> entries) =>
          reduce(state, ServerEvent(ChannelMsg(channel: 'nails', from: 0, entries: entries)));

      test('no answer from the board in time: unconfirmed, so it can be sent again', () {
        final state = postUnanswered(postSent(server, sent), 7);
        expect(state.posts[7]?.delivery, Delivery.unconfirmed);
      });

      test('an answer that came leaves it alone', () {
        final acked = reduce(postSent(server, sent), const ServerEvent(PostedMsg(request: 7, id: '13')));
        expect(identical(postUnanswered(acked, 7), acked), isTrue);
        final failed = updatePost(postSent(server, sent), 7, (p) => p.failed('board down'));
        expect(postUnanswered(failed, 7).posts[7]?.delivery, Delivery.failed);
      });

      test('a dropped link after the board named it keeps it sent, not to be sent twice', () {
        final acked = reduce(postSent(server, sent), const ServerEvent(PostedMsg(request: 7, id: '13')));
        final dropped = reduce(acked, const ConnectionEvent(Connection.reconnecting));
        expect(dropped.posts[7]?.delivery, Delivery.sending);
        expect(logged(dropped, const [mine]).posts, isEmpty);
      });

      test('a post the drop caught whose ack was lost settles when the log shows your words', () {
        final dropped = reduce(postSent(server, sent), const ConnectionEvent(Connection.reconnecting));
        expect(dropped.posts[7]?.delivery, Delivery.unconfirmed);
        expect(logged(dropped, const [mine]).posts, isEmpty);
      });

      test('a reply settles only against its own thread, and not on an older message', () {
        const reply = PendingPost(request: 8, channel: 'nails', text: 'ship it', thread: '30', at: 1762880000);
        final dropped = reduce(postSent(server, reply), const ConnectionEvent(Connection.reconnecting));
        expect(logged(dropped, const [mine]).posts[8]?.delivery, Delivery.unconfirmed);
        const older = ChannelMessage(id: '9', by: YouAuthor(), at: 1762870000, text: 'ship it', thread: '30');
        expect(logged(dropped, const [older]).posts[8]?.delivery, Delivery.unconfirmed);
        const inThread = ChannelMessage(id: '14', by: YouAuthor(), at: 1762880003, text: 'ship it', thread: '30');
        expect(logged(dropped, const [inThread]).posts, isEmpty);
      });

      test('an ack that comes after the drop turns it sent again, and the log settles it', () {
        final dropped = reduce(postSent(server, sent), const ConnectionEvent(Connection.reconnecting));
        final acked = reduce(dropped, const ServerEvent(PostedMsg(request: 7, id: '13')));
        expect(acked.posts[7]?.delivery, Delivery.sending);
        expect(logged(acked, const [mine]).posts, isEmpty);
      });

      test("a goal's post waits for the log after a reconnect before it reads unconfirmed", () {
        final dropped = reduce(postSent(server, sent), const ConnectionEvent(Connection.reconnecting));
        const welcome = Welcome(proto: 1, host: 'devbox', session: 's', mirrorArgv: []);
        final back = reduce(dropped, const ServerEvent(welcome));
        expect(back.posts[7]?.delivery, Delivery.checking);
        expect(back.posts[7]!.notSent(back.connection), isFalse);

        final without = logged(back, const []);
        expect(without.posts[7]?.delivery, Delivery.unconfirmed);
        expect(without.posts[7]!.notSent(without.connection), isTrue);
        expect(logged(back, const [mine]).posts, isEmpty);
      });

      test('a goal named by the board keeps the name it had across a retry', () {
        const again = PendingPost(request: 9, channel: 'nails', text: 'ship it', origin: 7);
        final acked = reduce(postSent(server, again), const ServerEvent(PostedMsg(request: 9, id: '13')));
        expect(acked.canvasNames, {'g7': '13'});
      });

      test('the board refusing it ends in failed', () {
        final state = reduce(postSent(server, sent), const ServerEvent(PostFailedMsg(request: 7, reason: 'no board')));
        expect(state.posts[7]?.delivery, Delivery.failed);
      });
    });

    test('a failed send rolls nothing into the turns: the prompt stays, failed, for its retry', () {
      final state = reduce(
        promptSent(server, 'p', 'deploy', 1762880000, id: 3),
        const ServerEvent(SendFailedMsg(pane: 'p', request: 3, reason: 'no Enter')),
      );
      final failed = sendFailed(state, 3, 'no Enter');
      expect(failed.pending['p']?.single.delivery, Delivery.failed);
      expect(failed.turns, isEmpty);
    });
  });
}
