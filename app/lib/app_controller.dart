/// The one object the screens talk to: it owns the pairing, the osewa link,
/// the gateway and the reducer, and every mutation goes through it.
library;

import 'dart:async';

import 'package:at_native/at_native.dart';
import 'package:flutter/foundation.dart';

import 'gateway/gateway.dart';
import 'pairing/pair_store.dart';
import 'pairing/pairing_service.dart';
import 'pairing/saved_pairing.dart';
import 'proto/messages.dart';
import 'proto/pair.dart';
import 'state/app_state.dart';
import 'state/settings.dart';

final class AppController extends ChangeNotifier {
  AppController({
    required this.native,
    required this.pairStore,
    required this.settingsStore,
    this.deviceName = 'Phone',
  }) : _pairingService = PairingService(
          native: native,
          store: pairStore,
          deviceName: deviceName,
        );

  final AtNative native;
  final String deviceName;
  final PairStore pairStore;
  final SettingsStore settingsStore;
  final PairingService _pairingService;

  AppState _state = const AppState();
  AppState get state => _state;

  Settings _settings = const Settings();
  Settings get settings => _settings;

  SavedPairing? _pairing;
  SavedPairing? get pairing => _pairing;

  OsewaLink? _link;
  GatewayClient? _gateway;
  StreamSubscription<ServerMsg>? _messages;
  StreamSubscription<GatewayStatus>? _statuses;
  StreamSubscription<LinkState>? _linkStates;
  bool _started = false;
  bool _disposed = false;

  /// Where the app is: still starting, needs a host, or connected to one.
  bool get ready => _started;
  bool get isPaired => _pairing != null;

  Future<void> boot() async {
    _settings = await settingsStore.read();
    _pairing = await pairStore.read();
    _started = true;
    if (_pairing != null) start();
    _notify();
  }

  /// Opens the link, the forward and the socket; safe to call twice.
  void start() {
    final pairing = _pairing;
    if (pairing == null) return;
    _teardownLink();
    final link = native.openLink(LinkOptions(
      addr: pairing.addr,
      serverKey: pairing.serverKey,
      deviceKey: DeviceKey(pkcs8: pairing.deviceKeyPkcs8, publicKey: pairing.devicePublicKey),
      clientId: pairing.clientId,
      deviceName: pairing.deviceName,
    ));
    _link = link;
    _linkStates = link.states.listen((linkState) {
      // A forward dies with the osewa connection, so a fresh attempt re-forwards.
      if (linkState == LinkState.connected) _gateway?.retryNow();
    });
    final gateway = GatewayClient(
      connect: () async {
        final port = await link.forward('localhost', pairing.gatewayPort);
        return SocketChannel.connect('127.0.0.1', port);
      },
      hello: const Hello(proto: 1, client: 'phone'),
    );
    _gateway = gateway;
    _messages = gateway.messages.listen(_onServerMsg);
    _statuses = gateway.statuses.listen(_onStatus);
    gateway.start();
    _apply(const ConnectionEvent(Connection.connecting));
  }

  void _onServerMsg(ServerMsg msg) => _apply(ServerEvent(msg));

  void _onStatus(GatewayStatus status) => _apply(switch (status) {
        Attempting(first: final first) => ConnectionEvent(
            first ? Connection.connecting : Connection.reconnecting,
          ),
        GatewayLive() => const ConnectionEvent(Connection.live),
        GatewayWaiting(:final remaining) =>
          ConnectionEvent(Connection.offline, nextTry: remaining),
        GatewayClosed() => const ConnectionEvent(Connection.offline),
      });

  void _apply(AppEvent event) {
    final next = reduce(_state, event);
    if (identical(next, _state)) return;
    _state = next;
    _notify();
  }

  void retry() {
    _apply(const ConnectionEvent(Connection.reconnecting));
    _gateway?.retryNow();
  }

  /// The pane the user is looking at, so Home can mark it expanded.
  String? _openPane;
  String? get openPane => _openPane;

  void setOpenPane(String? paneId) {
    if (_openPane == paneId) return;
    _openPane = paneId;
    _notify();
  }

  /// Opening an agent clears its done check (herdr's completion_seq).
  void noteOpened(Pane pane) {
    final agent = pane.agent;
    if (agent == null) return;
    if (!pane.seen) {
      _gateway?.send(OpenedMsg(pane: pane.id, completionSeq: agent.completionSeq));
      _state = markOpened(_state, pane.id);
      _notify();
    }
  }

  void watch(String paneId) => _gateway?.send(Watch(paneId));

  void unwatch(String paneId) => _gateway?.send(Unwatch(paneId));

  void answer(String paneId, Answer answer) {
    final msg = answerMessage(_state, paneId, answer);
    if (msg == null) return;
    _gateway?.send(msg);
  }

  void sendPrompt(String paneId, String text) {
    if (text.trim().isEmpty) return;
    _gateway?.send(SendMsg(pane: paneId, text: text));
    final turns = _state.turns[paneId] ?? const <Turn>[];
    _state = _state.copyWith(turns: {
      ..._state.turns,
      paneId: [
        ...turns,
        YouTurn(text: text, at: DateTime.now().millisecondsSinceEpoch ~/ 1000, answered: false),
      ],
    });
    _notify();
  }

  /// The raw view's osewa session: the mirror command with this pane filled in.
  Future<RawSession> openRaw(Pane pane) async {
    final link = _link;
    if (link == null) throw StateError('no link');
    final argv = [
      for (final arg in _state.mirrorArgv) arg.replaceAll('{pane}', pane.id),
    ];
    final size = pane.size;
    return link.openSession(
      argv: argv,
      tag: 'pane:${pane.id}',
      cols: size?.cols ?? 100,
      rows: size?.rows ?? 40,
    );
  }

  bool get hasRawPath => _state.mirrorArgv.isNotEmpty;

  Future<PairOutcome> pairFromLink(String link) async {
    final outcome = await _pairingService.pairFromLink(link);
    if (outcome is PairSucceeded) {
      _pairing = outcome.pairing;
      start();
    }
    _notify();
    return outcome;
  }

  Future<void> setLabels({required bool on}) async {
    _settings = _settings.copyWith(labelsOn: on);
    _notify();
    await settingsStore.write(_settings);
  }

  Future<void> setTerminalView(TerminalView view) async {
    _settings = _settings.copyWith(terminalView: view);
    _notify();
    await settingsStore.write(_settings);
  }

  Future<void> forget() async {
    _teardownLink();
    await pairStore.clear();
    _pairing = null;
    _state = const AppState();
    _notify();
  }

  void _teardownLink() {
    _messages?.cancel();
    _statuses?.cancel();
    _linkStates?.cancel();
    _messages = null;
    _statuses = null;
    _linkStates = null;
    _gateway?.dispose();
    _gateway = null;
    _link?.close();
    _link = null;
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _teardownLink();
    super.dispose();
  }
}

/// Kept out of [AppController] so the screens never import the service.
PairProblemKind? problemOf(PairOutcome outcome) =>
    outcome is PairFailed ? outcome.kind : null;

/// The pairing link the host prints, as a pasteable string.
String? encodePairLink(PairCode code) => PairLink.encode(code);
