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
            entries: [ChannelMessage(id: '13', by: YouAuthor(), at: 1762880000, text: 'ship it')],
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
