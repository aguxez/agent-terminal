/// Optimistic UI as Instagram Direct's mutation manager does it: the screens
/// draw the host's state with this phone's pending mutations replayed on top.
///
/// The reducer only ever writes what the host said ([AppState] as reduced is
/// the server cache). A mutation never writes its result into that cache: it
/// lives in [Mutations] until the host's state shows it ([Mutation.settledBy])
/// or the host refuses it, and [viewOf] folds the queue over the cache each
/// time the screens ask. Rolling one back is dropping it: the next view is the
/// host's state again, with nothing to undo.
library;

import 'app_state.dart';

/// One thing this phone asked of the host, from tap until the host's state
/// shows it. Subclasses are immutable: a change is a new value under the same
/// [id].
abstract base class Mutation {
  const Mutation({required this.id, this.delivery = Delivery.sending, this.reason});

  /// The phone's own id for it, unique across kinds for this run of the app;
  /// the request the host echoes, where the message carries one.
  final int id;

  final Delivery delivery;

  /// Why a [Delivery.failed] mutation did not take, when something said.
  final String? reason;

  /// [state] with this mutation's effect drawn on it. Returns [state] itself
  /// when it changes nothing there, so an unchanged slice stays the same
  /// object (docs/workloop/PERFORMANCE.md rule 3). Never called for a failed one unless
  /// [appliesWhenFailed].
  AppState apply(AppState state) => state;

  /// A failed mutation stays in the queue for its retry or its note; most
  /// stop drawing their effect then (the rollback), some keep it (a failed
  /// message still stands in the log with its retry).
  bool get appliesWhenFailed => false;

  /// The host's state already shows it: it is done and leaves the queue.
  bool settledBy(AppState server);

  /// What a dropped connection makes of it; null drops it.
  Mutation? dropped();

  /// The same mutation, now [delivery] (and [reason] for a failure).
  Mutation withDelivery(Delivery delivery, {String? reason});
}

/// The pending mutations, in the order they were made: replay order matters
/// when two touch the same thing (the later one wins).
final class Mutations {
  const Mutations._(this._byId);

  static const empty = Mutations._({});

  final Map<int, Mutation> _byId;

  bool get isEmpty => _byId.isEmpty;

  Iterable<Mutation> get all => _byId.values;

  Mutation? operator [](int id) => _byId[id];

  /// An id no pending mutation holds, for callers with no counter of their own.
  int get nextFree => _byId.keys.fold(0, (top, id) => id > top ? id : top) + 1;

  /// The pending mutations of type [T], oldest first.
  Iterable<T> of<T extends Mutation>() => _byId.values.whereType<T>();

  /// A queue made from this one inherits what this one derived (or inherited),
  /// so [derive] can hand back the same object when its slice did not change.
  Mutations _next(Map<int, Mutation> byId) {
    final next = Mutations._(byId);
    final kept = _derived[this] ?? _carried[this];
    if (kept != null) _carried[next] = kept;
    return next;
  }

  Mutations add(Mutation mutation) => _next({..._byId, mutation.id: mutation});

  /// [id] rewritten by [change]; this when there is no such mutation.
  Mutations update(int id, Mutation Function(Mutation) change) {
    final current = _byId[id];
    if (current == null) return this;
    final next = change(current);
    if (identical(next, current)) return this;
    return _next({..._byId, id: next});
  }

  /// [id] gone: done, or rolled back.
  Mutations drop(int id) => _byId.containsKey(id) ? _next({..._byId}..remove(id)) : this;

  /// Every mutation [keep] says no to gone.
  Mutations where(bool Function(Mutation) keep) {
    if (_byId.values.every(keep)) return this;
    return _next({
      for (final MapEntry(:key, :value) in _byId.entries)
        if (keep(value)) key: value,
    });
  }

  /// Each mutation [change] rewrites; this when it rewrites none.
  Mutations map(Mutation? Function(Mutation) change) {
    var changed = false;
    final next = <int, Mutation>{};
    for (final MapEntry(:key, :value) in _byId.entries) {
      final now = change(value);
      if (!identical(now, value)) changed = true;
      if (now != null) next[key] = now;
    }
    return changed ? _next(next) : this;
  }

  /// The ones [server] now shows gone, failed ones too: what the host shows wins.
  Mutations settle(AppState server) => where((m) => !m.settledBy(server));

  /// The link dropped: each says what it is now, or goes.
  Mutations dropAll() => map((m) => m.dropped());

  /// A slice of the queue the screens read (the posts on their way, say),
  /// computed once per queue under [key]. When [same] finds it unchanged from
  /// the last one derived, that object comes back, so a screen comparing by
  /// identity redraws only for its own slice.
  T derive<T extends Object>(Object key, T Function(Mutations) compute, T Function(T before, T now) same) {
    final own = _derived[this] ??= {};
    final kept = own[key];
    if (kept is T) return kept;
    final now = compute(this);
    final before = _carried[this]?[key];
    final value = before is T ? same(before, now) : now;
    own[key] = value;
    return value;
  }
}

final Expando<Map<Object, Object>> _derived = Expando('derived slices');
final Expando<Map<Object, Object>> _carried = Expando('inherited slices');

final Expando<AppState> _views = Expando('mutation views');

/// What the screens draw: [server] with its pending mutations replayed in
/// order. Kept per server state, so asking twice folds once, and [server]
/// itself when nothing is pending or nothing pending touches it.
AppState viewOf(AppState server) {
  if (server.mutations.isEmpty) return server;
  final kept = _views[server];
  if (kept != null) return kept;
  var view = server;
  for (final mutation in server.mutations.all) {
    if (mutation.delivery == Delivery.failed && !mutation.appliesWhenFailed) continue;
    view = mutation.apply(view);
  }
  _views[server] = view;
  return view;
}
