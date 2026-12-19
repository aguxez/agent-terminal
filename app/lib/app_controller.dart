/// The one object the screens talk to: it owns the pairing, the osewa link,
/// the gateway and the reducer, and every mutation goes through it.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:at_native/at_native.dart';
import 'package:flutter/foundation.dart';

import 'gateway/gateway.dart';
import 'native/phone_sized_session.dart';
import 'notify/key.dart';
import 'notify/registrar.dart';
import 'pairing/pair_store.dart';
import 'pairing/pairing_service.dart';
import 'pairing/saved_pairing.dart';
import 'proto/messages.dart';
import 'ssh/ssh_key_store.dart';
import 'ssh/ssh_link.dart';
import 'ssh/ssh_policy.dart';
import 'state/app_state.dart';
import 'state/canvas_acts.dart';
import 'state/channel_reads.dart';
import 'state/goal_terms.dart';
import 'state/media.dart';
import 'state/preview_cache.dart';
import 'state/settings.dart';
import 'voice/voice_capture.dart';
import 'voice/voice_engine.dart';
import 'voice/voice_frames.dart';
import 'voice/voice_session.dart';

final class AppController extends ChangeNotifier {
  AppController({
    required this.native,
    required this.pairStore,
    required this.settingsStore,
    this.deviceName = 'Phone',
    this.onReceived,
    this.syncPatience = const Duration(seconds: 6),
    this.uploadPatience = const Duration(seconds: 30),
    this.sshKeepAlive = sshKeepAliveInterval,
    this.answerPatience = const Duration(seconds: 10),
    this.actPatience = const Duration(minutes: 2),
    this.postPatience = const Duration(seconds: 60),
    this.voiceEngine,
    this.captureRoot,
    this.pushTokens = const NoPushTokens(),
    this.notificationKeys,
    this.previewCache,
    SshKeyStore? sshKeyStore,
  }) : sshKeys = sshKeyStore ?? SecureSshKeyStore();

  final AtNative native;
  final SshKeyStore sshKeys;

  /// How often an SSH link asks the host whether it is still there.
  final Duration sshKeepAlive;

  /// Where previews the host sent are kept between runs; null keeps none.
  final PreviewCache? previewCache;
  final String deviceName;

  /// Told of each message from the host, before it is applied.
  final ValueChanged<ServerMsg>? onReceived;
  final PairStore pairStore;
  final SettingsStore settingsStore;

  /// Builds voice mode over a link's connection to the host's audio port;
  /// null leaves Home without the glyph.
  final VoiceEngine Function(VoiceConnect connect, String device)? voiceEngine;

  /// Where a recorded voice session spools until it is uploaded; null leaves
  /// the app unable to record one.
  final Future<Directory> Function()? captureRoot;

  /// Recorded voice sessions (`voice_capture.dart`), armed from Settings.
  late final CaptureSpool? captures = switch (captureRoot) {
    null => null,
    final root => CaptureSpool(
        root: root,
        armed: () => (on: _settings.captureArmed, raw: _settings.captureRaw),
        onRecorded: () => unawaited(uploadCaptures()),
      ),
  };

  /// Opens a connection to the recording host, while a link is up.
  Future<Socket> Function()? _captureConnect;

  /// The waiting recordings were already sent on this link.
  bool _capturesSent = false;

  VoiceEngine? _voice;
  VoiceSession? get voice => _voice;
  /// Where this phone's push token comes from; today nothing answers one, so
  /// no registration leaves the phone.
  final PushTokenSource pushTokens;

  /// The phone's notification key; null leaves pushes unregistered.
  final NotificationKeyStore? notificationKeys;

  late final PairingService _pairingService = PairingService(
    native: native,
    store: pairStore,
    deviceName: deviceName,
    sshKeys: sshKeys,
  );

  AppState _state = const AppState();
  /// The host's state with this phone's pending mutations drawn on it.
  AppState get state => viewOf(_state);

  Settings _settings = const Settings();
  Settings get settings => _settings;

  List<SavedPairing> _hosts = const [];
  List<SavedPairing> get hosts => List.unmodifiable(_hosts);
  SavedPairing? get _pairing => _hosts.firstOrNull;
  SavedPairing? get pairing => _pairing;
  bool _changingHost = false;

  OsewaLink? _link;
  GatewayClient? _gateway;
  StreamSubscription<ServerMsg>? _messages;
  StreamSubscription<GatewayStatus>? _statuses;
  StreamSubscription<LinkState>? _linkStates;
  bool _started = false;
  bool _disposed = false;

  /// How long a watched pane may stay syncing on a live link before the app
  /// asks again, and then once more before it redials.
  final Duration syncPatience;
  Timer? _syncTimer;
  bool _backgrounded = false;
  DateTime? _linkWoken;

  /// How long an answer, a stop or a tell-again stays drawn with the host not
  /// showing it: then the screens read as the host has it, to be asked again.
  final Duration answerPatience;

  /// How long a nudge or a restart draws the goal going again before the goal
  /// reads as the host has it.
  final Duration actPatience;

  /// How long a post may wait for the board's answer before it reads unconfirmed.
  /// The host gives each board call 30 s, and a hard-line answer or a resume makes two.
  final Duration postPatience;
  final Set<Timer> _answerTimers = {};
  final Set<Timer> _postTimers = {};
  final Map<String, DateTime> _syncAsked = {};
  final Set<String> _syncRetried = {};
  // One redial per stuck spell: a Hermes pane the host can't map to a session
  // never sends turns, and redialling for it forever would cut every chat.
  bool _syncRedialed = false;

  /// How long an upload waits for the host to acknowledge a chunk.
  final Duration uploadPatience;
  final Map<String, _Upload> _uploads = {};

  /// Where the app is: still starting, needs a host, or connected to one.
  bool get ready => _started;
  bool get isPaired => _pairing != null;

  /// What this phone last told the host about pushes, and one ask at a time.
  final PushRegistrar _push = PushRegistrar();
  bool _registeringPush = false;
  bool _registerPushAgain = false;
  StreamSubscription<String>? _tokenRefreshes;
  final _pushedNotes = StreamController<String>.broadcast();

  /// Sealed notes the host sent down the link, as a push service would carry
  /// them (a desktop's).
  Stream<String> get pushedNotes => _pushedNotes.stream;

  /// Done once the settings and the paired hosts are read: a tap that launched
  /// the app arrives before that, and would otherwise find no host.
  final Completer<void> _booted = Completer<void>();

  Future<void> boot() async {
    _settings = await settingsStore.read();
    _hosts = await pairStore.readHosts();
    final active = _pairing;
    if (active != null && _settings.lastSession[active.id] == null) {
      final previous = _settings.lastSession[active.host];
      if (previous != null) {
        _settings = _settings.withLastSession(active.host, null).withLastSession(active.id, previous);
        await settingsStore.write(_settings);
      }
    }
    _started = true;
    mediaPreviews.fetcher = _fetchPreview;
    if (previewCache case final cache?) unawaited(cache.sizes().then(mediaPreviews.sized));
    if (!_booted.isCompleted) _booted.complete();
    _tokenRefreshes = pushTokens.refreshes.listen((_) => unawaited(_registerPushIfDue()));
    if (_pairing != null) start();
    _notify();
    unawaited(_registerPushIfDue());
  }

  /// Opens the link, the forward and the socket; safe to call twice.
  void start() {
    final pairing = _pairing;
    if (pairing == null) return;
    _teardownLink();
    final ssh = pairing.ssh;
    OsewaLink open() => pairing.transport == HostTransport.ssh && ssh != null
        ? SshLink(options: ssh.toLinkOptions(keepAliveInterval: sshKeepAlive), native: native)
        : native.openLink(LinkOptions(
            addr: pairing.addr,
            serverKey: pairing.serverKey,
            deviceKey: DeviceKey(pkcs8: pairing.deviceKeyPkcs8, publicKey: pairing.devicePublicKey),
            clientId: pairing.clientId,
            deviceName: pairing.deviceName,
          ));
    late OsewaLink link;
    void follow(OsewaLink next) {
      link = _link = next;
      var linkState = next.state;
      _linkStates = next.states.listen((state) {
        final was = linkState;
        linkState = state;
        // A forwarded connection dies with the osewa connection, so redial once
        // it is back. osewa repeats `connected` on carrier changes; only the
        // transition counts, or every repeat would cut a working gateway.
        if (state == LinkState.connected && was != LinkState.connected) {
          _gateway?.retryNow();
        }
      });
    }

    follow(open());
    final asked = _settings.lastSession[pairing.id];
    // Name the host from the pairing until its welcome does, so Home never draws `// ` and `[ ]`.
    _state = _state.copyWith(
      host: _state.host.isEmpty ? pairing.host : null,
      session: _state.session.isEmpty ? asked ?? pairing.session : null,
    );
    // The forward's port outlives osewa reconnects; one per link is enough.
    Future<int>? port;
    // A cached forward may be what the host never answers on. A forward cannot
    // be closed on its own, so it is replaced once per outage, not per attempt.
    var replaced = false;
    final gateway = GatewayClient(
      onAttemptFailed: () {
        if (replaced || link.state != LinkState.connected) return;
        replaced = true;
        port = null;
      },
      connect: () async {
        // osewa closes a link for good on a refused handshake: it dials nothing
        // more, so only a new one gets through. The backoff paces these.
        if (link.state == LinkState.closed) {
          unawaited(_linkStates?.cancel());
          link.close();
          follow(open());
          port = null;
        }
        final local = port ??= link.forward('localhost', pairing.gatewayPort);
        try {
          return await SocketChannel.connect('127.0.0.1', await local);
        } on Object {
          port = null;
          rethrow;
        }
      },
      hello: Hello(proto: 1, client: 'phone', session: asked),
      resume: () {
        // An older page asked on the last link never comes on this one.
        _olderAsked.clear();
        return [
          for (final pane in _watched) Watch(pane),
          for (final channel in _channels.keys) WatchChannel(channel),
        ];
      },
    );
    _gateway = gateway;
    final voiceEngine = this.voiceEngine;
    if (voiceEngine != null) {
      Future<int>? audioPort;
      Future<int>? capturePort;
      void dropAudioPort() {
        audioPort = null;
        capturePort = null;
      }

      Future<Socket> openCapture() async {
        final local = capturePort ??= link.forward('localhost', voiceCapturePort);
        try {
          return await Socket.connect('127.0.0.1', await local);
        } on Object {
          capturePort = null;
          rethrow;
        }
      }

      // An upload gets a forward of its own each time: a forward that outlived
      // an osewa reconnect still accepts and then says nothing, and a cached
      // one kept every retry failing.
      _captureConnect = captures == null
          ? null
          : () async => Socket.connect('127.0.0.1', await link.forward('localhost', voiceCapturePort));
      _voice = voiceEngine(
        VoiceConnect(
          () async {
            final local = audioPort ??= link.forward('localhost', voicePort);
            return await Socket.connect('127.0.0.1', await local);
          },
          // A failed open (a throw or a host that never said ready) leaves the
          // forward dead, so the next attempt asks osewa for a new one.
          failed: dropAudioPort,
          openCapture: captures == null ? null : openCapture,
        ),
        pairing.deviceName,
      );
      unawaited(captures?.refresh());
      _capturesSent = false;
    }
    mediaPreviews.fetcher = _fetchPreview;
    _messages = gateway.messages.listen(_onServerMsg);
    _statuses = gateway.statuses.listen((status) {
      if (status is GatewayLive) replaced = false;
      _onStatus(status);
    });
    gateway.start();
    _apply(const ConnectionEvent(Connection.connecting));
  }

  void _onServerMsg(ServerMsg msg) {
    onReceived?.call(msg);
    // The resume Watches went out with Hello: their clock starts now.
    if (msg is Welcome) {
      _askedAgain(_watched);
      _remember(msg.session);
      mediaPreviews.reconnected();
      // A new connection: tell the host again rather than trust a memo of the last one.
      final active = _pairing;
      if (active != null) _push.resetHost(active.id);
      unawaited(_registerPushIfDue());
      // Opening is idempotent: what the last link may not have carried goes again.
      for (final opened in _state.mutations.of<Opened>()) {
        _gateway?.send(OpenedMsg(pane: opened.pane, completionSeq: opened.completionSeq));
      }
    }
    if (msg is ReceivedMsg) _uploads[msg.name]?.acked(msg.bytes);
    if (msg is UploadFailedMsg) _uploads[msg.name]?.fail(msg.reason);
    if (msg is PushMsg) _pushedNotes.add(jsonEncode(msg.envelope.toJson()));
    if (msg is SendFailedMsg) _sendFailed(msg);
    if (msg is PreviewMsg) _onPreview(msg);
    if (msg is PreviewFailedMsg) {
      _previews.remove(msg.id);
      mediaPreviews.failed(msg.id);
    }
    // Read before the reducer settles it away.
    final answered = msg is CanvasActedMsg ? _state.mutations[msg.request] : null;
    _apply(ServerEvent(msg));
    if (msg is CanvasMsg) _flushCanvas((asked) => asked.channel == msg.channel);
    // A channel nobody watches sends no canvas to wait for, and a note that
    // never left the phone can be on none: a host too old for it sends none.
    if (msg is Welcome) {
      _flushCanvas((asked) =>
          !_channels.containsKey(asked.channel) || asked is PendingNote && asked.delivery != Delivery.unconfirmed);
    }
    if (answered is NoteAdd) _afterNote(answered, (msg as CanvasActedMsg).id);
    // The fleet is what says which questions still wait.
    if (msg is FleetMsg) _sendWaiting();
  }

  /// Previews arriving, by media id, until their last chunk.
  final Map<String, _PreviewParts> _previews = {};

  /// Preview ids whose disk read is in flight.
  final Set<String> _diskReads = {};

  /// Looks for the preview of [id] on the disk, then asks the host.
  bool _fetchPreview(String id) {
    if (mediaPreviews.containsKey(id)) return true;
    final cache = previewCache;
    if (cache == null) return _sendFetch(id);
    if (_diskReads.add(id)) unawaited(_fromDiskOrHost(cache, id));
    return true;
  }

  Future<void> _fromDiskOrHost(PreviewCache cache, String id) async {
    try {
      final kept = await cache.read(id);
      if (_disposed) return;
      if (kept != null) {
        mediaPreviews[id] = kept;
      } else if (!mediaPreviews.containsKey(id) && !_sendFetch(id)) {
        mediaPreviews.unask(id);
      }
    } finally {
      _diskReads.remove(id);
    }
  }

  /// Keeps sent media previews in memory and on disk so restarting the app
  /// renders them immediately without waiting on the host.
  void _rememberMedia(List<Attachment> media) {
    for (final item in media) {
      final preview = item.preview;
      if (preview == null) continue;
      mediaPreviews[item.id] = preview;
      if (preview.bytes.isNotEmpty) {
        unawaited(previewCache?.write(item.id, preview));
      }
    }
  }

  bool _sendFetch(String id) => _gateway?.send(FetchPreview(id)) ?? false;

  void _onPreview(PreviewMsg msg) {
    if (mediaPreviews.containsKey(msg.id)) {
      _previews.remove(msg.id);
      return;
    }
    final existing = _previews[msg.id];
    if (existing != null && msg.offset < existing.length) return;
    final Uint8List chunk;
    try {
      chunk = base64Decode(msg.data);
    } on FormatException {
      _previews.remove(msg.id);
      mediaPreviews.failed(msg.id);
      return;
    }
    final parts = existing ?? (msg.offset == 0 ? (_previews[msg.id] = _PreviewParts()) : null);
    if (parts == null || parts.length != msg.offset) {
      _previews.remove(msg.id);
      mediaPreviews.failed(msg.id);
      return;
    }
    parts.add(chunk);
    if (!msg.last) return;
    _previews.remove(msg.id);
    if (parts.length == 0) {
      mediaPreviews.failed(msg.id);
      return;
    }
    final preview = MediaPreview(bytes: parts.bytes(), width: msg.width, height: msg.height, seconds: msg.seconds);
    mediaPreviews[msg.id] = preview;
    unawaited(previewCache?.write(msg.id, preview));
  }

  void _onStatus(GatewayStatus status) {
    // Recordings an earlier session could not send go once the link is live.
    if (status is GatewayLive && !_capturesSent) {
      _capturesSent = true;
      unawaited(uploadCaptures());
    }
    // The host keeps nothing per connection, but chunks in flight are lost with it.
    if (status is! GatewayLive) {
      for (final upload in _uploads.values) {
        upload.fail('the link to ${_state.host} dropped');
      }
      _previews.clear();
    }
    _onConnection(status);
  }

  void _onConnection(GatewayStatus status) => _apply(switch (status) {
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

  void _update(AppState next) {
    if (identical(next, _state)) return;
    _state = next;
    _notify();
  }

  /// The session the host served is the one to ask for next time; a session
  /// that stopped meanwhile was answered with the host's own, which then sticks.
  void _remember(String session) {
    final host = _pairing?.id;
    if (host == null || _settings.lastSession[host] == session) return;
    _settings = _settings.withLastSession(host, session);
    unawaited(settingsStore.write(_settings));
  }

  /// Asks the host for its running sessions; false when the link cannot carry it.
  bool listSessions() => _gateway?.send(const ListSessions()) ?? false;

  /// Opens another herdr session (decision AX): the link redials asking for
  /// [name], and the welcome says which session it serves.
  bool switchSession(String name) {
    final gateway = _gateway;
    if (gateway == null || _state.connection != Connection.live || name == _state.session) return false;
    if (_state.sessionSwitch is SwitchSent) return false;
    // The panes and channels being watched belong to the session being left.
    _watched.clear();
    _channels.clear();
    _syncAsked.clear();
    _syncRetried.clear();
    gateway.hello = Hello(proto: 1, client: 'phone', session: name);
    _update(_state.copyWith(sessionSwitch: SwitchSent(name)));
    gateway.retryNow();
    return true;
  }

  /// Drops what the last sessions sheet left, before the next one opens.
  void clearSessionSwitch() {
    if (_state.sessionSwitch is SwitchMissed) _update(_state.copyWith(clearSessionSwitch: true));
  }

  void retry() {
    _apply(const ConnectionEvent(Connection.reconnecting));
    final link = _link;
    if (link != null && link.state != LinkState.connected) link.networkChanged();
    _gateway?.retryNow();
  }

  /// The request ids the host echoes back; unique per run is enough.
  int _startRequest = 0;

  /// Asks the host to start [launcher] in [workspaceId]. False when the link
  /// cannot carry it, so the menu keeps offering `start`.
  ///
  /// The host answers only once the agent is running, which can take tens of
  /// seconds: nothing here times it out. A dropped connection ends it instead.
  bool startAgent(String workspaceId, Launcher launcher) {
    if (!canStart(_state)) return false;
    final request = ++_startRequest;
    final sent =
        _gateway?.send(StartMsg(request: request, workspace: workspaceId, kind: launcher.kind)) ??
            false;
    _update(sent
        ? startRequested(
            _state,
            AgentStart(request: request, workspace: workspaceId, kind: launcher.kind),
          )
        : startFailed(_state, launcher.kind, 'the link to ${_state.host} is not open'));
    return sent;
  }

  /// Asks the host to start a 1-on-1 session in [workspaceId] with the lead
  /// configured for that workspace. Returns the request id when sent, or null
  /// when the link cannot carry it or a start is already in flight.
  int? startLead(String workspaceId) {
    if (!canStart(_state)) return null;
    final channel = _state.workspaceById(workspaceId)?.channel?.id;
    final kind = (channel == null ? null : _state.channelRoles[channel]?.lead.choice.harness) ?? 'lead';
    final request = ++_startRequest;
    final sent = _gateway?.send(StartLeadMsg(request: request, workspace: workspaceId)) ?? false;
    _update(sent
        ? startRequested(
            _state,
            AgentStart(request: request, workspace: workspaceId, kind: kind),
          )
        : startFailed(_state, kind, 'the link to ${_state.host} is not open'));
    return sent ? request : null;
  }

  /// Drops a closed menu's failure and opened pane before the next one opens.
  void clearStartNotes() => _update(startNotesCleared(_state));

  /// The pane a `started` answered, consumed by the app as it opens it.
  String? takeStartedPane() {
    final pane = _state.startedPane;
    if (pane == null) return null;
    _update(_state.copyWith(clearStartedPane: true));
    return pane;
  }

  int _createRequest = 0;

  /// Asks the host for a new workspace at [cwd], named [label] when given.
  /// False when the link cannot carry it, and the form says why.
  bool createWorkspace(String cwd, String? label) {
    if (!canCreateWorkspace(_state)) return false;
    final request = ++_createRequest;
    final sent =
        _gateway?.send(CreateWorkspaceMsg(request: request, cwd: cwd, label: label)) ?? false;
    _update(_state.copyWith(
      creation: sent
          ? CreateSent(request: request)
          : CreateRefused(reason: 'the link to ${_state.host} is not open'),
    ));
    return sent;
  }

  /// Drops what the last Home menu left, before the next one opens.
  void clearCreation() {
    if (_state.creation != null) _update(_state.copyWith(clearCreation: true));
  }

  int _worktreeRequest = 0;

  /// Asks the host to branch [workspace] into a worktree on [branch], from
  /// [base] when given, starting [start]'s agent in it when given. False when
  /// the link cannot carry it, and the form says why.
  bool createWorktree(Workspace workspace, String branch, {String? base, String? start}) {
    if (!canCreateWorktree(_state)) return false;
    final request = ++_worktreeRequest;
    final sent = _gateway?.send(CreateWorktreeMsg(
          request: request,
          workspace: workspace.id,
          branch: branch,
          base: base,
          start: start,
        )) ??
        false;
    _update(_state.copyWith(
      worktree: sent
          ? WorktreeSent(request: request, workspace: workspace.id, start: start)
          : WorktreeRefused(workspace: workspace.id, reason: 'the link to ${_state.host} is not open'),
    ));
    return sent;
  }

  /// Drops what the last New worktree left, before the next menu opens.
  void clearWorktree() {
    if (_state.worktree != null) _update(_state.copyWith(clearWorktree: true));
  }

  int _closeWorkspaceRequest = 0;

  bool closeWorkspace(Workspace workspace) {
    if (_state.connection != Connection.live || _state.workspaceClosure is CloseWorkspaceSent) return false;
    final request = ++_closeWorkspaceRequest;
    final sent = _gateway?.send(CloseWorkspaceMsg(request: request, workspace: workspace.id)) ?? false;
    _update(_state.copyWith(workspaceClosure: sent
      ? CloseWorkspaceSent(request: request, workspace: workspace.id, name: workspace.label)
      : CloseWorkspaceRefused(workspace: workspace.id, name: workspace.label, reason: 'the link to ${_state.host} is not open')));
    return sent;
  }

  void clearWorkspaceClosure() {
    if (_state.workspaceClosure != null) _update(_state.copyWith(clearWorkspaceClosure: true));
  }

  int _terminateRequest = 0;

  /// Asks the host to close [paneId]'s agent; [name] is how the menu calls it.
  /// False when the link cannot carry it, and the menu says why.
  bool terminate(String paneId, String name) {
    if (!canTerminate(_state)) return false;
    final request = ++_terminateRequest;
    final sent = _gateway?.send(TerminateMsg(request: request, pane: paneId)) ?? false;
    _update(_state.copyWith(
      termination: sent
          ? TerminateSent(request: request, pane: paneId, name: name)
          : TerminateRefused(pane: paneId, name: name, reason: 'the link to ${_state.host} is not open'),
    ));
    return sent;
  }

  /// Drops what the last terminate left, before the next peek opens.
  void clearTermination() {
    if (_state.termination != null) _update(_state.copyWith(clearTermination: true));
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
      _update(markOpened(_state, pane.id, id: ++_mutationId));
    }
  }

  final Set<String> _watched = {};

  void watch(String paneId) {
    _watched.add(paneId);
    _gateway?.send(Watch(paneId));
    _askedAgain({paneId});
  }

  /// Whether a terminal shows [paneId] now.
  bool watches(String paneId) => _watched.contains(paneId);

  void unwatch(String paneId) {
    _watched.remove(paneId);
    _syncAsked.remove(paneId);
    _syncRetried.remove(paneId);
    _gateway?.send(Unwatch(paneId));
    if (_watched.isEmpty) _stopSyncTimer();
  }

  /// Ask for every channel the phone has open again; the host forgets what it
  /// last sent on this connection.
  void resumed() {
    shown();
    unawaited(_registerPushIfDue());
    // Short of live, the next Welcome asks for everything again.
    if (_state.connection != Connection.live) return;
    for (final pane in _watched) {
      _resync(pane);
    }
    for (final channel in _channels.keys) {
      _gateway?.send(UnwatchChannel(channel));
      _gateway?.send(WatchChannel(channel));
    }
  }

  /// The app is on screen again.
  void shown() => _setBackgrounded(false);

  /// The app left the screen, on a system that throttles it there.
  void backgrounded() {
    // Voice stays up behind, over this link.
    if ((_voice?.phase ?? VoicePhase.off) != VoicePhase.off) return;
    // A patience that ran out behind would redial a healthy link on return.
    _stopSyncTimer();
    _syncAsked.clear();
    _syncRetried.clear();
    _linkWoken = null;
    _setBackgrounded(true);
  }

  void _setBackgrounded(bool value) {
    _backgrounded = value;
    final link = _link;
    if (link is SshLink) {
      link.setBackgrounded(value);
    } else if (!value && link != null && link.state == LinkState.reconnecting) {
      // osewa would otherwise sit out its own backoff. One return reports both
      // shown and resumed, and a second wake would restart the first's dial.
      final now = DateTime.now();
      final last = _linkWoken;
      if (last == null || now.difference(last) >= const Duration(seconds: 1)) {
        _linkWoken = now;
        link.networkChanged();
      }
    }
    _gateway?.setBackgrounded(value);
  }

  /// Unwatch then Watch: the host forgets what it last sent and sends it all.
  void _resync(String paneId) {
    _gateway?.send(Unwatch(paneId));
    _gateway?.send(Watch(paneId));
    _askedAgain({paneId});
  }

  void _askedAgain(Set<String> panes) {
    if (panes.isEmpty) return;
    final now = DateTime.now();
    var next = _state;
    for (final pane in panes) {
      if (!_backgrounded) _syncAsked[pane] = now;
      next = syncing(next, pane);
    }
    if (!identical(next, _state)) {
      _state = next;
      _notify();
    }
    if (!_backgrounded) _syncTimer ??= Timer.periodic(syncPatience ~/ 4, (_) => _checkSync());
  }

  /// Turns that never come leave the chat frozen with no sign of it; ask
  /// once more, then treat the connection as dead and redial.
  void _checkSync() {
    if (_state.connection != Connection.live) return;
    final now = DateTime.now();
    for (final pane in _watched.toList()) {
      if (_state.synced.contains(pane) || !hasTurns(_state, pane)) {
        _syncAsked.remove(pane);
        _syncRetried.remove(pane);
        continue;
      }
      final asked = _syncAsked[pane];
      if (asked == null || now.difference(asked) < syncPatience) continue;
      if (_syncRetried.add(pane)) {
        _resync(pane);
      } else if (!_syncRedialed) {
        _syncRedialed = true;
        _syncRetried.clear();
        _syncAsked.clear();
        _gateway?.retryNow();
        return;
      } else {
        _syncAsked.remove(pane);
      }
    }
    if (_watched.every(_state.synced.contains)) _syncRedialed = false;
    if (_syncAsked.isEmpty) _stopSyncTimer();
  }

  void _stopSyncTimer() {
    _syncTimer?.cancel();
    _syncTimer = null;
  }

  /// Channels the phone has open: the host streams each one's log while the
  /// screen showing it is in front (decision BG).
  /// Counted, since one channel can be open on two screens (a goal over its
  /// workspace).
  final Map<String, int> _channels = {};

  void watchChannel(String channel) {
    _channels[channel] = (_channels[channel] ?? 0) + 1;
    _gateway?.send(WatchChannel(channel));
  }

  void unwatchChannel(String channel) {
    final open = _channels[channel];
    if (open == null) return;
    if (open > 1) {
      _channels[channel] = open - 1;
      return;
    }
    _channels.remove(channel);
    _gateway?.send(UnwatchChannel(channel));
  }

  /// The older page each channel asked for, by the message it comes before.
  final Map<String, String> _olderAsked = {};

  /// Asks for the page before what [channel]'s log holds (decision BN): once
  /// per oldest message, and not once the channel's start is held or the last
  /// page failed (its retry asks again).
  void readOlder(String channel) {
    final log = _state.channels[channel];
    final before = log?.oldestId;
    if (log == null || before == null || log.start || log.olderFailure != null) return;
    if (_olderAsked[channel] == before || _state.connection != Connection.live) return;
    if (_gateway?.send(ReadOlder(channel: channel, before: before)) ?? false) {
      _olderAsked[channel] = before;
    }
  }

  /// `retry` on `earlier messages didn't load`.
  void retryOlder(String channel) {
    if (_state.channels[channel]?.olderFailure == null) return;
    _state = olderRetried(_state, channel);
    _olderAsked.remove(channel);
    _notify();
    readOlder(channel);
  }

  /// One id per mutation, of every kind, for this run of the app: the
  /// request the host echoes, so an answer finds its mutation in the queue.
  int _mutationId = 0;

  /// Posts to [channel] as the person: at the top level, in [thread], or as
  /// the reply that lifts the hold of [thread] when [resume] is set.
  /// [mentions] are the panes the text writes as `@[<pane id>]`.
  ///
  /// False when the link cannot carry it, so the box keeps the draft.
  bool post(
    String channel,
    String text, {
    String? thread,
    List<String> mentions = const [],
    List<Attachment> media = const [],
    bool resume = false,
    GoalTerms? terms,
    String? agrees,
    HardLineAnswer? hardline,
    List<String> notes = const [],
    int? origin,
  }) {
    if (_gateway == null || _state.connection != Connection.live) return false;
    if (text.trim().isEmpty && media.isEmpty && hardline == null) return false;
    final request = ++_mutationId;
    _rememberMedia(media);
    final post = PendingPost(
      request: request,
      channel: channel,
      text: text,
      thread: thread,
      resume: resume,
      media: media,
      at: DateTime.now().millisecondsSinceEpoch ~/ 1000,
      terms: thread == null ? terms : null,
      hardline: thread == null ? null : hardline,
      notes: thread == null ? notes : const [],
      origin: origin,
      agrees: switch (agrees) {
        final id? when thread != null => ReadBack(id: id, agreed: DateTime.now().millisecondsSinceEpoch ~/ 1000),
        _ => null,
      },
    );
    _state = postSent(_state, post);
    _notify();
    if (media.isEmpty) {
      final sent = _gateway?.send(PostMsg(
            request: request,
            channel: channel,
            text: text,
            thread: thread,
            mentions: mentions,
            resume: resume,
            terms: post.terms,
            agrees: post.agrees?.id,
            hardline: post.hardline,
            notes: post.notes,
          )) ??
          false;
      if (!sent) {
        _failPost(request, 'the link to ${_state.host} is not open');
      } else {
        _awaitPost(request);
      }
      return sent;
    }
    unawaited(_deliverPost(post, media, mentions));
    return true;
  }

  Future<void> _deliverPost(PendingPost post, List<Attachment> media, List<String> mentions) async {
    final gateway = _gateway;
    try {
      final total = media.fold<int>(0, (sum, item) => sum + item.size);
      var done = 0;
      for (final item in media) {
        final before = done;
        final bytes = await item.read();
        if (!identical(gateway, _gateway)) return;
        await _upload(item.name, bytes, (acked) {
          if (total == 0) return;
          _update(updatePost(_state, post.request, (now) => now.withUploaded((before + acked) / total)));
        }, file: item.kind == MediaKind.file);
        done += item.size;
      }
      if (!identical(gateway, _gateway) || _state.mutations[post.request] == null) return;
      final files = [
        for (final item in media)
          if (item.file case final file?) SentFile(upload: item.name, name: file.name),
      ];
      final sent = _gateway?.send(PostMsg(
            request: post.request,
            channel: post.channel,
            text: post.text,
            thread: post.thread,
            mentions: mentions,
            media: [for (final item in media) item.name],
            files: files,
            resume: post.resume,
            terms: post.terms,
            agrees: post.agrees?.id,
            hardline: post.hardline,
            notes: post.notes,
          )) ??
          false;
      if (!sent) throw UploadError('the link to ${_state.host} dropped');
      _awaitPost(post.request);
    } on Object catch (error) {
      if (!identical(gateway, _gateway)) return;
      // Anything else (a file gone from the gallery) would leave it sending forever.
      final reason = error is UploadError ? error.reason : '$error';
      debugPrint('upload for ${post.channel} failed: $reason');
      _failPost(post.request, reason);
    }
  }

  /// A post the board never answers must not read "sending" for good.
  void _awaitPost(int request) {
    late final Timer timer;
    timer = Timer(postPatience, () {
      _postTimers.remove(timer);
      _update(postUnanswered(_state, request));
    });
    _postTimers.add(timer);
  }

  void _failPost(int request, String reason) {
    _update(updatePost(_state, request, (post) => post.failed(reason)));
  }

  /// Sends a failed or unconfirmed post again, in place of the old block.
  void retryPost(PendingPost failed) {
    if (_state.connection != Connection.live) return;
    _update(dropPost(_state, failed.request));
    post(
      failed.channel,
      failed.text,
      thread: failed.thread,
      media: failed.media,
      resume: failed.resume,
      terms: failed.terms,
      agrees: failed.agrees?.id,
      hardline: failed.hardline,
      notes: failed.notes,
      origin: failed.origin ?? failed.request,
    );
  }

  /// Deletes a stuck post from this phone only (decision CF): the board keeps
  /// it if it already has it.
  void deletePost(PendingPost stuck) => _update(dropPost(_state, stuck.request));

  /// Keeps a note in [channel]; with [brought] it waits in the tray, and with
  /// [fileInto] it goes on that goal once the host has it. Offline it waits for
  /// the link. Returns the name the canvas knows it by until the host's own, or
  /// null with nothing to keep.
  String? addNote(
    String channel,
    String text, {
    List<Attachment> media = const [],
    BroughtIn? brought,
    String? fileInto,
  }) {
    if (_gateway == null || text.trim().isEmpty && media.isEmpty) return null;
    _rememberMedia(media);
    final add = NoteAdd(
      id: ++_mutationId,
      channel: channel,
      text: text,
      at: _now(),
      media: media,
      brought: brought,
      before: {for (final note in _state.canvases[channel]?.notes ?? const <CanvasNote>[]) note.id},
      fileInto: fileInto,
    );
    _ask(add);
    return add.localId;
  }

  /// Types over [note], keeping [keep] of what it carries and adding [media].
  /// It stays the same note whatever changes. A note not on the board yet is
  /// its pending add, which takes the words unless it is already on its way.
  /// Offline it waits for the link. Returns the name the canvas draws it under,
  /// or null with nothing to keep.
  String? editNote(
    String channel,
    String note,
    String text, {
    List<Media> keep = const [],
    List<Attachment> media = const [],
  }) {
    if (_gateway == null || text.trim().isEmpty && keep.isEmpty && media.isEmpty) return null;
    _rememberMedia(media);
    final id = _state.canvasNames[note] ?? note;
    final add = _state.mutations.of<NoteAdd>().where((each) => !each.done && each.noteId == id).firstOrNull;
    if (add != null) {
      if (add.delivery != Delivery.failed && !(add.unsent && add.delivery != Delivery.unconfirmed)) return null;
      final without = {
        for (final (i, item) in add.carried.indexed)
          if (!keep.any((kept) => kept.id == item.id)) i,
      };
      _update(_state.copyWith(mutations: _state.mutations.update(add.id, (_) => add.again(text, media, without))));
      _sendCanvas(add.id);
      return add.localId;
    }
    final shown = viewOf(_state).canvases[channel]?.notes.where((each) => each.id == id).firstOrNull;
    final earlier = [
      for (final each in _state.mutations.of<NoteEdit>())
        if (each.channel == channel && each.note == id) each,
    ];
    final wanted = {for (final item in keep) item.id};
    // What an earlier edit picked and the host may not have yet goes with this one.
    final unheld = {
      for (final each in earlier)
        if (!each.done)
          for (final item in each.media)
            if (wanted.contains(item.id)) item.id: item,
    };
    final edit = NoteEdit(
      id: ++_mutationId,
      channel: channel,
      note: id,
      text: text,
      at: _now(),
      kept: [for (final item in keep) if (!unheld.containsKey(item.id)) item],
      was: {
        for (final each in _state.canvases[channel]?.notes ?? const <CanvasNote>[])
          if (each.id == id) noteReading(each.text, each.media),
        if (shown != null) noteReading(shown.text, shown.media),
        for (final each in earlier) ...[...each.was, noteReading(each.text, each.carried)],
      },
      media: [...unheld.values, ...media.where((item) => !unheld.containsKey(item.id))],
    );
    // It takes the place of the edits before it, so a note has one on its way.
    _state = _state.copyWith(mutations: _state.mutations.where((each) => !earlier.contains(each)));
    _ask(edit);
    return id;
  }

  /// Moves or discards [notes] of [channel]; [kept] are the notes as they
  /// were, for putting them back.
  void noteAct(String channel, List<String> notes, NoteAct act, {List<CanvasNote> kept = const []}) {
    if (_gateway == null || notes.isEmpty) return;
    _ask(NoteActing(id: ++_mutationId, channel: channel, notes: notes, act: act, kept: kept));
  }

  /// Asks again for a note that did not go, keeping what it carries; [text]
  /// is its words when they were typed over, [more] what was picked since and
  /// [without] where the media taken off it stood.
  void retryNote(String name, {String? text, List<Attachment> more = const [], Set<int> without = const {}}) {
    final note = _pendingNote(name);
    if (note == null || note.delivery != Delivery.failed) return;
    _rememberMedia(more);
    final again = note.again(text ?? note.text, more, without);
    _update(_state.copyWith(mutations: _state.mutations.update(note.id, (_) => again)));
    _sendCanvas(note.id);
  }

  /// What is still to reach the host of the note the canvas draws as [name].
  PendingNote? _pendingNote(String name) =>
      _state.mutations.of<PendingNote>().where((each) => !each.done && each.noteId == name).firstOrNull;

  /// What never reached the host leaves with nothing to tell it: a note, or
  /// new words for one.
  void forgetNote(String name) {
    final note = _pendingNote(name);
    if (note != null) _update(_state.copyWith(mutations: _state.mutations.drop(note.id)));
  }

  /// False when there is no host to ever send it to.
  bool goalAct(String channel, String goal, GoalAct act) {
    if (_gateway == null) return false;
    // A new act on a goal replaces what an earlier one that left said of it;
    // those still waiting all go.
    _state = _state.copyWith(
      mutations: _state.mutations
          .where((each) => each is! GoalActing || each.channel != channel || each.goal != goal || each.queued),
    );
    _ask(GoalActing(id: ++_mutationId, channel: channel, goal: goal, act: act, at: _now()));
    return true;
  }

  /// Links or unlinks two goals in [channel]. False when there is no host to
  /// ever send it to, or when [a] and [b] are the same goal.
  bool linkGoals(String channel, String a, String b, {bool unlink = false}) {
    if (_gateway == null || a == b) return false;
    _ask(GoalLinking(id: ++_mutationId, channel: channel, a: a, b: b, unlink: unlink));
    return true;
  }

  /// Asks a headless agent to think [notes] through, or to sort them. Returns
  /// the name the canvas knows the thought by until the host's own.
  String? think(String channel, ThinkKind kind, List<String> notes) {
    if (_gateway == null || notes.isEmpty) return null;
    final asking = ThinkAsking(id: ++_mutationId, channel: channel, kind: kind, notes: notes, at: _now());
    _ask(asking);
    return asking.thoughtId;
  }

  /// Asks again for [thought], which failed: the old card goes, whether the
  /// board holds it or the host never took it on.
  String? retryThought(String channel, String thought, ThinkKind kind, List<String> notes) {
    final refused = _state.mutations.of<ThinkAsking>().where((each) => each.thoughtId == thought).firstOrNull;
    if (refused != null) {
      _dropCanvas(refused.id);
    } else {
      noteAct(channel, [thought], const DiscardNotes());
    }
    return think(channel, kind, notes);
  }

  /// Answers a thought, or says more to it.
  void replyThought(String channel, String thought, String text) {
    if (_gateway == null || text.trim().isEmpty) return;
    final said = _state.canvases[channel]?.thoughts.where((each) => each.id == thought).firstOrNull?.said;
    _ask(ThoughtReply(
      id: ++_mutationId,
      channel: channel,
      thought: thought,
      text: text.trim(),
      at: _now(),
      after: said?.where((each) => each.kind == SaidKind.you).length ?? 0,
    ));
  }

  /// A refusal read and put away.
  void dismissRefusal(int request) => _dropCanvas(request);

  void _dropCanvas(int request) => _update(_state.copyWith(mutations: _state.mutations.drop(request)));

  int _now() => DateTime.now().millisecondsSinceEpoch ~/ 1000;

  /// A new ask puts away the refusals before it; a note's words stay.
  void _ask(CanvasMutation asked) {
    final cleared = _state.mutations.where((each) =>
        each is! CanvasMutation || each is PendingNote || each.channel != asked.channel || each.delivery != Delivery.failed);
    _state = _state.copyWith(mutations: cleared.add(asked));
    _notify();
    _sendCanvas(asked.id);
  }

  /// Sends what a canvas can now be checked against. A goal act that never
  /// left goes with the held answers instead.
  void _flushCanvas(bool Function(CanvasMutation asked) of) {
    for (final asked in _state.mutations.of<CanvasMutation>().toList()) {
      if (asked is GoalActing && asked.queued) continue;
      if (asked.unsent && of(asked)) _sendCanvas(asked.id);
    }
  }

  void _sendCanvas(int request) {
    final asked = _state.mutations[request];
    final gateway = _gateway;
    if (asked is! CanvasMutation || !asked.unsent) return;
    if (gateway == null || _state.connection != Connection.live) return;
    _markCanvas(request, (now) => now.copy(sent: true, delivery: Delivery.sending));
    if (asked is PendingNote && asked.media.isNotEmpty) {
      unawaited(_deliverNote(asked));
    } else if (!gateway.send(asked.message())) {
      _markCanvas(request, (now) => now.copy(sent: false));
    } else if (asked is GoalActing) {
      _awaitGoal(request);
    }
  }

  /// A lead that never got going again: the goal reads as the host has it.
  void _awaitGoal(int request) {
    late final Timer timer;
    timer = Timer(actPatience, () {
      _answerTimers.remove(timer);
      final now = _state.mutations[request];
      if (now is GoalActing && now.sent && now.failure == null) {
        _update(_state.copyWith(mutations: _state.mutations.drop(request)));
      }
    });
    _answerTimers.add(timer);
  }

  void _markCanvas(int request, CanvasMutation Function(CanvasMutation) change) {
    _update(_state.copyWith(
      mutations: _state.mutations.update(request, (now) => now is CanvasMutation ? change(now) : now),
    ));
  }

  Future<void> _deliverNote(PendingNote note) async {
    final gateway = _gateway;
    try {
      for (final item in note.media) {
        final bytes = await item.read();
        if (!identical(gateway, _gateway)) return;
        await _upload(item.name, bytes, (_) {}, file: item.kind == MediaKind.file);
      }
      if (!identical(gateway, _gateway) || _state.mutations[note.id] == null) return;
      if (!(_gateway?.send(note.message()) ?? false)) throw UploadError('the link to ${_state.host} dropped');
    } on Object catch (error) {
      if (!identical(gateway, _gateway)) return;
      final reason = error is UploadError ? error.reason : '$error';
      debugPrint('upload for a note in ${note.channel} failed: $reason');
      _markCanvas(note.id, (now) => now.copy(delivery: Delivery.failed, reason: reason));
    }
  }

  /// What a note asked for once the host has it.
  void _afterNote(NoteAdd note, String? id) {
    if (id == null) return;
    if (note.fileInto case final goal?) noteAct(note.channel, [id], FileNotes(goal));
  }

  /// Lifts [task]'s hold with no words. False when the link cannot carry it.
  bool resumeHold(String channel, String task) {
    if (_gateway == null || _state.connection != Connection.live) return false;
    final request = ++_mutationId;
    final sent =
        _gateway?.send(ResumeMsg(request: request, channel: channel, task: task)) ?? false;
    _update(resumeSent(
      _state,
      HoldResume(
        request: request,
        channel: channel,
        task: task,
        failure: sent ? null : 'the link to ${_state.host} is not open',
      ),
    ));
    return sent;
  }

  /// Asks the host what [channel]'s roles start on (decision BO).
  void readChannelSettings(String channel) {
    if (_gateway?.send(ReadChannelSettingsMsg(channel)) ?? false) _update(settingsReadSent(_state, channel));
  }

  /// Asks the host for the models [harness] offers.
  void readModels(String harness) => _gateway?.send(ReadModelsMsg(harness));

  /// Sets what [role] of [channel] starts on from its next goal; a null
  /// [choice] goes back to the host default. False when the link cannot carry it.
  bool setChannelRole(String channel, AgentRole role, RoleChoice? choice) {
    if (_gateway == null || _state.connection != Connection.live) return false;
    final request = ++_mutationId;
    final sent =
        _gateway?.send(SetChannelSettingsMsg(request: request, channel: channel, role: role, choice: choice)) ?? false;
    _update(roleSetSent(
      _state,
      RoleSet(
        request: request,
        channel: channel,
        role: role,
        choice: choice,
        failure: sent ? null : 'the link to ${_state.host} is not open',
      ),
    ));
    return sent;
  }

  /// A goal's head folds: a refusal that was read is gone.
  void clearGoalClose(String goal) => _update(goalCloseCleared(_state, goal));

  /// Closes [goal] as the person (decision BO). False when the link cannot carry it.
  bool closeGoal(String channel, String goal) {
    if (_gateway == null || _state.connection != Connection.live) return false;
    final request = ++_mutationId;
    final sent = _gateway?.send(CloseGoalMsg(request: request, channel: channel, goal: goal)) ?? false;
    _update(closeGoalSent(
      _state,
      GoalClose(
        request: request,
        channel: channel,
        goal: goal,
        failure: sent ? null : 'the link to ${_state.host} is not open',
      ),
    ));
    return sent;
  }

  void answer(String paneId, Answer answer) {
    final msg = answerMessage(_state, paneId, answer);
    if (msg != null) _sendAnswer(msg);
  }

  bool _sendAnswer(AnswerMsg msg) {
    if (!(_gateway?.send(msg) ?? false)) return false;
    final id = ++_mutationId;
    _update(answerSent(_state, msg, id: id));
    _lapseUnanswered(id);
    return true;
  }

  /// Drops [id] once [answerPatience] runs out with the host still not showing it.
  void _lapseUnanswered(int id) {
    late final Timer timer;
    timer = Timer(answerPatience, () {
      _answerTimers.remove(timer);
      _update(patienceLapsed(_state, id));
    });
    _answerTimers.add(timer);
  }

  /// A decision from the canvas: sent now, or held while devbox is away and
  /// sent in order when it is back. False when it did neither.
  bool decide(Decision decision) {
    switch (decision) {
      case GoalDecision(:final channel, :final goal, :final act):
        return goalAct(channel, goal, act);
      case AnswerDecision():
        if (_gateway == null) return false;
        if (_state.connection == Connection.live) return _send(decision);
        _update(_state.copyWith(mutations: _state.mutations.add(Held(id: ++_mutationId, decision: decision))));
        return true;
    }
  }

  bool _send(AnswerDecision decision) => switch (decision) {
        HardLineDecision(:final channel, :final task, :final answer, :final words) =>
          post(channel, words, thread: task, hardline: answer),
        LiftDecision(:final channel, :final task, words: null) => resumeHold(channel, task),
        LiftDecision(:final channel, :final task, :final words?) => post(channel, words, thread: task, resume: true),
        PaneDecision(:final pane, :final episode, :final answer) =>
          _sendAnswer(AnswerMsg(pane: pane, episode: episode, answer: answer)),
      };

  /// Sends the answers and goal acts that waited while devbox was away,
  /// oldest first. What answers a question that is no longer the one asked
  /// stays unsent.
  void _sendWaiting() {
    if (_state.connection != Connection.live) return;
    final waiting = <Mutation>[
      ..._state.mutations.of<Held>(),
      ..._state.mutations.of<GoalActing>().where((act) => act.queued),
    ]..sort((a, b) => a.id.compareTo(b.id));
    var sent = 0;
    var stale = 0;
    for (final each in waiting) {
      if (each is Held) {
        final fresh = stillAsked(_state, each.decision);
        final went = fresh && _send(each.decision);
        // A post that did not go leaves its own failed block to send again.
        if (fresh && !went && each.decision is PaneDecision) break;
        _update(_state.copyWith(mutations: _state.mutations.drop(each.id)));
        if (went) sent++;
        if (!fresh) stale++;
      } else {
        _sendCanvas(each.id);
        if (_state.mutations[each.id] case GoalActing(queued: true)) break;
        sent++;
      }
    }
    if (sent + stale > 0) {
      _update(_state.copyWith(sentBack: SentBack(seq: ++_mutationId, sent: sent, stale: stale)));
    }
  }

  void stop(String paneId) {
    if (!(_gateway?.send(StopMsg(paneId)) ?? false)) return;
    final id = ++_mutationId;
    _update(stopSent(_state, paneId, id: id));
    _lapseUnanswered(id);
  }

  /// Tell a goal's lead again about a notice that failed (decision CN); the
  /// worker is sent nothing. False when there is no link to ask over.
  bool tellLead(String notice) {
    if (!(_gateway?.send(TellLeadMsg(notice)) ?? false)) return false;
    final id = ++_mutationId;
    _update(tellSent(_state, notice, id: id));
    _lapseUnanswered(id);
    return true;
  }

  /// False when the prompt never left the phone, so the composer can keep it.
  bool sendPrompt(String paneId, String text) {
    if (text.trim().isEmpty) return false;
    final at = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final id = ++_mutationId;
    if (!_sendAs(id, paneId, text)) return false;
    _update(promptSent(_state, paneId, text, at, id: id));
    return true;
  }

  /// Sends [text] to [paneId] as request [id], the prompt's mutation id, so a
  /// `SendFailed` finds it in the queue.
  bool _sendAs(int id, String paneId, String text, {List<String> media = const [], List<SentFile> files = const []}) =>
      _gateway?.send(SendMsg(pane: paneId, text: text, media: media, files: files, request: id)) ?? false;

  void _sendFailed(SendFailedMsg msg) {
    debugPrint('send ${msg.request} failed: ${msg.reason}');
    _update(sendFailed(_state, msg.request, msg.reason));
  }

  /// A message with photos, videos or files: shown at once, uploaded, then sent.
  /// False when there is no link to send it down.
  bool sendMedia(String paneId, String text, List<Attachment> media) {
    if (_gateway == null || _state.connection != Connection.live) return false;
    _rememberMedia(media);
    final at = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final id = ++_mutationId;
    _update(promptSent(_state, paneId, text, at, media: media, id: id));
    unawaited(_deliver(id, paneId, text, media));
    return true;
  }

  Future<void> _deliver(int id, String paneId, String text, List<Attachment> media) async {
    final gateway = _gateway;
    try {
      final total = media.fold<int>(0, (sum, item) => sum + item.size);
      var done = 0;
      for (final item in media) {
        final before = done;
        final bytes = await item.read();
        if (!identical(gateway, _gateway)) return;
        await _upload(item.name, bytes, (acked) {
          if (total == 0) return;
          _update(updatePending(_state, id, (p) => p.withUploaded((before + acked) / total)));
        }, file: item.kind == MediaKind.file);
        done += item.size;
      }
      if (!identical(gateway, _gateway) || _state.mutations[id] == null) return;
      final files = [
        for (final m in media)
          if (m.file case final file?) SentFile(upload: m.name, name: file.name),
      ];
      if (!_sendAs(id, paneId, text, media: [for (final m in media) m.name], files: files)) {
        throw UploadError('the link to ${_state.host} dropped');
      }
    } on Object catch (error) {
      if (!identical(gateway, _gateway)) return;
      // Anything else (a video gone from the gallery) would leave it sending forever.
      final reason = error is UploadError ? error.reason : '$error';
      debugPrint('upload for $paneId failed: $reason');
      _update(updatePending(_state, id, (p) => p.failed(reason)));
    }
  }

  /// Chunks go out a few at a time and wait for the host's count, so a slow
  /// link holds the next chunk on the phone instead of in the socket's buffer.
  Future<void> _upload(String name, Uint8List bytes, void Function(int acked) onAcked, {bool file = false}) async {
    if (file && bytes.isEmpty) throw const UploadError('a file is empty');
    if (file && bytes.length > fileMax) throw UploadError('limit ${fileMax ~/ 1000000} MB');
    if (!file && (bytes.isEmpty || bytes.length > uploadMax)) {
      throw UploadError('videos up to ${uploadMax ~/ 1024 ~/ 1024} MB');
    }
    final upload = _uploads[name] = _Upload(onAcked);
    try {
      var offset = 0;
      while (offset < bytes.length || upload.received < bytes.length) {
        if (offset < bytes.length && offset - upload.received < _uploadWindow * uploadChunk) {
          final end = math.min(offset + uploadChunk, bytes.length);
          final chunk = UploadMsg(
            name: name,
            offset: offset,
            data: base64Encode(Uint8List.sublistView(bytes, offset, end)),
            last: end == bytes.length,
          );
          if (!(_gateway?.send(chunk) ?? false)) throw UploadError('the link to ${_state.host} dropped');
          offset = end;
          continue;
        }
        await upload.next().timeout(
          uploadPatience,
          onTimeout: () => throw UploadError('${_state.host} stopped answering'),
        );
      }
    } finally {
      if (identical(_uploads[name], upload)) _uploads.remove(name);
    }
  }

  static const _uploadWindow = 4;
  static const _rawSizeWait = Duration(seconds: 1);

  /// Sends an unconfirmed prompt again, in place of the old one.
  void resendPrompt(String paneId, PendingPrompt prompt) {
    if (prompt.media.isNotEmpty) {
      if (_gateway == null || _state.connection != Connection.live) return;
      _state = dropPending(_state, prompt);
      sendMedia(paneId, prompt.text, prompt.media);
      return;
    }
    final at = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final id = ++_mutationId;
    if (!_sendAs(id, paneId, prompt.text)) return;
    _update(promptSent(dropPending(_state, prompt), paneId, prompt.text, at, id: id));
  }

  /// Deletes a stuck prompt from this phone only (decision CF): the agent keeps
  /// it if it already has it.
  void deletePrompt(PendingPrompt prompt) => _update(dropPending(_state, prompt));

  /// The raw view's osewa session: the mirror command with this pane filled in.
  Future<RawSession> openRaw(Pane pane) async {
    final link = _link;
    if (link == null) throw StateError('no link');
    final phoneSizing = _state.phoneSizing;
    final argv = [
      for (final arg in _state.mirrorArgv) arg.replaceAll('{pane}', pane.id),
      if (phoneSizing) '--phone-size',
    ];
    final size = pane.size;
    final pairing = _pairing;
    // Pane ids repeat across sessions; the paired session keeps the tag raw
    // views had before sessions could be switched, so those reattach.
    final tag = pairing == null || _state.session == pairing.session
        ? 'pane:${pane.id}'
        : 'pane:${_state.session}/${pane.id}';
    final session = await link.openSession(
      argv: argv,
      tag: phoneSizing ? 'phone:$tag:${DateTime.now().microsecondsSinceEpoch}' : tag,
      cols: size?.cols ?? 100,
      rows: size?.rows ?? 40,
    );
    if (phoneSizing) return PhoneSizedSession(session);
    // herdr's layout rect is not the pane's grid; the mirror asks for the grid
    // on its first read. Waiting for that keeps the view from drawing at one
    // size and jumping to another. A host that never asks costs one wait.
    await session.sized.timeout(_rawSizeWait, onTimeout: () {});
    return session;
  }

  bool get hasRawPath => _state.mirrorArgv.isNotEmpty;

  Future<PairOutcome> pairFromLink(String link) async {
    if (_changingHost) return const PairFailed(PairProblemKind.unreachable);
    _changingHost = true;
    try {
      final outcome = await _pairingService.pairFromLink(link);
      if (outcome is PairSucceeded) {
        final pairing = outcome.pairing;
        _hosts = [pairing, ..._hosts.where((host) => host.id != pairing.id)];
        _settings = _settings.withLastSession(pairing.id, null);
        unawaited(settingsStore.write(_settings));
        _resetHost();
      }
      return outcome;
    } finally {
      _changingHost = false;
    }
  }

  /// Saves a manually verified SSH host and activates it as the current host.
  Future<SavedPairing?> pairManualSsh({
    required String sshHost,
    required int sshPort,
    required String sshUser,
    required String session,
    required int gatewayPort,
    required String hostKeyFingerprint,
    String? hostKeyType,
    SshKexPolicy kexPolicy = SshKexPolicy.postQuantumOnly,
    String? displayHost,
  }) async {
    if (_changingHost) return null;
    _changingHost = true;
    try {
      final pairing = await _pairingService.saveManualSsh(
        sshHost: sshHost,
        sshPort: sshPort,
        sshUser: sshUser,
        session: session,
        gatewayPort: gatewayPort,
        hostKeyFingerprint: hostKeyFingerprint,
        hostKeyType: hostKeyType,
        kexPolicy: kexPolicy,
        displayHost: displayHost,
      );
      _hosts = [pairing, ..._hosts.where((host) => host.id != pairing.id)];
      _settings = _settings.withLastSession(pairing.id, null);
      unawaited(settingsStore.write(_settings));
      _resetHost();
      return pairing;
    } finally {
      _changingHost = false;
    }
  }

  /// Brings the host and session a tapped note came from to the front: the
  /// phone redials the host when another is open, and asks it for that session
  /// when another is served. False when this phone is no longer paired with
  /// the host, which a note posted before it left may still name.
  Future<bool> showNoteOrigin({String? host, String? session}) async {
    if (host == null) return true;
    await _booted.future;
    SavedPairing? target;
    for (final paired in _hosts) {
      if (paired.host == host) {
        target = paired;
        break;
      }
    }
    if (target == null) return false;
    if (target.id != _pairing?.id) {
      if (session != null) {
        _settings = _settings.withLastSession(target.id, session);
        await settingsStore.write(_settings);
      }
      await switchHost(target);
    } else if (session != null && session != _state.session) {
      switchSession(session);
    }
    return true;
  }

  Future<void> switchHost(SavedPairing host) async {
    if (_changingHost || host.id == _pairing?.id) return;
    _changingHost = true;
    try {
      final reordered = [host, ..._hosts.where((other) => other.id != host.id)];
      await pairStore.writeHosts(reordered);
      _hosts = reordered;
      _resetHost();
    } finally {
      _changingHost = false;
    }
  }

  void _resetHost() {
    _watched.clear();
    _channels.clear();
    _syncAsked.clear();
    _syncRetried.clear();
    _syncRedialed = false;
    for (final upload in _uploads.values) {
      upload.fail('the link to ${_state.host} dropped');
    }
    _uploads.clear();
    mediaPreviews.clear();
    _previews.clear();
    final active = _pairing;
    if (active != null) _push.resetHost(active.id);
    _state = const AppState();
    if (isPaired) {
      start();
    } else {
      _teardownLink();
      _notify();
    }
  }

  Future<void> setLabels({required bool on}) async {
    _settings = _settings.copyWith(labelsOn: on);
    _notify();
    await settingsStore.write(_settings);
  }

  Future<void> setTheme(ThemeChoice theme) async {
    if (_settings.theme == theme) return;
    _settings = _settings.copyWith(theme: theme);
    _notify();
    await settingsStore.write(_settings);
  }

  Future<void> setTerminalView(TerminalView view) async {
    _settings = _settings.copyWith(terminalView: view);
    _notify();
    await settingsStore.write(_settings);
  }

  /// Turns the recording of voice sessions on or off.
  Future<void> setCaptureArmed({required bool on}) async {
    if (_settings.captureArmed == on) return;
    _settings = _settings.copyWith(captureArmed: on);
    _notify();
    await settingsStore.write(_settings);
  }

  Future<void> setCaptureRaw({required bool on}) async {
    _settings = _settings.copyWith(captureRaw: on);
    _notify();
    await settingsStore.write(_settings);
  }

  /// Sends the recordings still on the phone to the recording host.
  Future<void> uploadCaptures() async {
    final connect = _captureConnect;
    final captures = this.captures;
    if (captures == null) return;
    if (connect == null) {
      await captures.refresh();
      return;
    }
    await captures.upload(connect);
  }

  Future<void> setKeepAwake({required bool on}) async {
    _settings = _settings.copyWith(keepAwake: on);
    _notify();
    await settingsStore.write(_settings);
  }

  Future<void> setDictation({required bool on}) async {
    _settings = _settings.copyWith(dictation: on);
    _notify();
    await settingsStore.write(_settings);
  }

  /// When [place] (or, with [thread], one of its threads) was last open
  /// (decision BK); null when never.
  DateTime? channelReadAt(ChannelPlace place, {String? thread}) {
    final at = _settings.channelReads[channelReadKey(place, thread: thread)];
    return at == null ? null : DateTime.fromMillisecondsSinceEpoch(at * 1000);
  }

  /// [place] (or one of its threads) was read up to [at]. Nothing on screen
  /// reads it until the channel opens again, so no listener is told.
  Future<void> markChannelRead(ChannelPlace place, {String? thread, required DateTime at}) async {
    final key = channelReadKey(place, thread: thread);
    _settings = _settings.copyWith(
      channelReads: withChannelRead(_settings.channelReads, key, at.millisecondsSinceEpoch ~/ 1000),
    );
    await settingsStore.write(_settings);
  }

  /// The goal terms [channel]'s next goal starts on (decision BX).
  Future<void> setGoalTerms(String channel, TermsChoice choice) async {
    if (_settings.goalTerms[channel] == choice) return;
    _settings = _settings.copyWith(goalTerms: {..._settings.goalTerms, channel: choice});
    _notify();
    await settingsStore.write(_settings);
  }

  /// The canvas said its gestures: it does not say them again on this phone.
  Future<void> setCanvasTaught() async {
    if (_settings.canvasTaught) return;
    _settings = _settings.copyWith(canvasTaught: true);
    _notify();
    await settingsStore.write(_settings);
  }

  Future<void> setDeskRail(DeskRailMode mode) async {
    if (_settings.deskRail == mode) return;
    _settings = _settings.copyWith(deskRail: mode);
    _notify();
    await settingsStore.write(_settings);
  }

  /// The desk's pane width; null goes back to the default.
  Future<void> setDeskPaneWidth(double? width) async {
    if (_settings.deskPaneWidth == width) return;
    _settings = _settings.copyWith(deskPaneWidth: () => width);
    _notify();
    await settingsStore.write(_settings);
  }

  Future<void> setDeskWorkspace(String? workspaceId) async {
    if (_settings.deskWorkspace == workspaceId) return;
    _settings = _settings.copyWith(deskWorkspace: () => workspaceId);
    _notify();
    await settingsStore.write(_settings);
  }

  /// The pane switcher's filter (decision AZ), which it opens on next time.
  Future<void> setSwitcherActive({required bool on}) async {
    if (_settings.switcherActive == on) return;
    _settings = _settings.copyWith(switcherActive: on);
    _notify();
    await settingsStore.write(_settings);
  }

  /// One notification kind on or off on this phone (decision AL). The host
  /// filters before sending, so it hears about every change.
  Future<void> setNotifyKind(NotifyKind kind, {required bool on}) async {
    final kinds = {..._settings.notifyKinds};
    if (!(on ? kinds.add(kind) : kinds.remove(kind))) return;
    _settings = _settings.copyWith(notifyKinds: kinds);
    _notify();
    await settingsStore.write(_settings);
    unawaited(_registerPushIfDue());
  }

  Future<void> setAnswerWhileLocked({required bool on}) async {
    if (_settings.answerWhileLocked == on) return;
    _settings = _settings.copyWith(answerWhileLocked: on);
    _notify();
    await settingsStore.write(_settings);
  }

  /// New worktree's last pick, which its form opens on next time.
  Future<void> setWorktreeStart(String kind) async {
    if (_settings.worktreeStart == kind) return;
    _settings = _settings.copyWith(worktreeStart: kind);
    _notify();
    await settingsStore.write(_settings);
  }

  Future<void> usedCommand(String harness, String name) async {
    _settings = _settings.usedCommand(harness, name);
    _notify();
    await settingsStore.write(_settings);
  }

  /// Tells the host what this phone takes, when it has not been told: on a
  /// live link with a push token and a key, and again whenever the kinds change.
  Future<void> _registerPushIfDue() async {
    if (_disposed) return;
    // A change that lands while a registration is being worked out (a token
    // read, the key) must not be lost: run once more after it.
    if (_registeringPush) {
      _registerPushAgain = true;
      return;
    }
    _registeringPush = true;
    try {
      do {
        _registerPushAgain = false;
        await _registerPushOnce();
      } while (_registerPushAgain && !_disposed);
    } finally {
      _registeringPush = false;
    }
  }

  Future<void> _registerPushOnce() async {
    final token = await pushTokens.token();
    if (token == null || token.isEmpty) {
      _push.reset();
      return;
    }
    final keys = notificationKeys;
    if (keys == null) return;
    final NotificationKeyPair key;
    try {
      key = await keys.read();
    } on NotificationKeyError catch (error) {
      debugPrint('notification key: ${error.reason}');
      return;
    }
    final active = _pairing;
    if (active != null) {
      final message = _push.due(
        hostId: active.id,
        state: _state,
        token: token,
        key: key,
        device: active.devicePublicKey,
        kinds: _settings.notifyKinds,
        platform: _pushPlatform,
      );
      if (message != null) {
        if (!(_gateway?.send(message) ?? false)) {
          _push.resetHost(active.id);
          _update(_state.copyWith(push: const PushUnregistered()));
        } else {
          _update(_state.copyWith(push: PushRegistering(message.request)));
        }
      }
    }
    _registerOtherHosts(token: token, key: key);
  }

  /// Every other paired host hears about this phone too, over a link opened
  /// for the purpose: a note from a host the app is not connected to needs the
  /// host to know where to send it. A host that cannot be reached is tried again
  /// at the next connection, resume or change.
  void _registerOtherHosts({required String token, required NotificationKeyPair key}) {
    for (final host in _hosts.skip(1)) {
      final message = _push.dueOffline(
        hostId: host.id,
        token: token,
        key: key,
        device: host.devicePublicKey,
        kinds: _settings.notifyKinds,
        platform: _pushPlatform,
      );
      if (message == null) continue;
      unawaited(() async {
        final outcome = await registerOffline(pairing: host, message: message, native: native);
        final why = outcome.failure;
        if (why == null) return;
        debugPrint('push registration with ${host.host}: $why');
        _push.resetHost(host.id);
      }());
    }
  }

  static PushPlatform get _pushPlatform => pushPlatformFor(defaultTargetPlatform);

  Future<void> forget() async {
    if (_changingHost) return;
    _changingHost = true;
    try {
      final gone = _pairing;
      final remaining = _hosts.skip(1).toList();
      await pairStore.writeHosts(remaining);
      _hosts = remaining;
      if (gone != null) {
        _push.forgetHost(gone.id);
        unawaited(_unregisterPush(gone));
      }
      _resetHost();
    } finally {
      _changingHost = false;
    }
  }

  /// Tells a host this phone has left that it need not notify it: the host
  /// would drop the registration anyway once the device is unenrolled, but not
  /// until then. Best effort, and nobody waits on it.
  Future<void> _unregisterPush(SavedPairing host) async {
    final keys = notificationKeys;
    if (keys == null) return;
    try {
      final key = await keys.read();
      await unregisterOffline(pairing: host, key: key.publicKeyB64, native: native);
    } on Object catch (error) {
      debugPrint('push unregistration with ${host.host}: $error');
    }
  }

  void _teardownLink() {
    _stopSyncTimer();
    _messages?.cancel();
    _statuses?.cancel();
    _linkStates?.cancel();
    _messages = null;
    _statuses = null;
    _linkStates = null;
    _gateway?.dispose();
    _gateway = null;
    _voice?.dispose();
    _voice = null;
    _captureConnect = null;
    _link?.close();
    _link = null;
  }

  /// How the listeners are told. The app holds a change raised mid-frame until
  /// the frame is drawn: a listener's setState there would be lost.
  void Function(VoidCallback tell) deliver = (tell) => tell();

  void _notify() => deliver(_tell);

  void _tell() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    for (final timer in [..._answerTimers, ..._postTimers]) {
      timer.cancel();
    }
    if (mediaPreviews.fetcher == _fetchPreview) mediaPreviews.fetcher = null;
    _teardownLink();
    unawaited(_tokenRefreshes?.cancel() ?? Future<void>.value());
    _tokenRefreshes = null;
    unawaited(_pushedNotes.close());
    super.dispose();
  }
}

final class UploadError implements Exception {
  const UploadError(this.reason);

  final String reason;

  @override
  String toString() => 'UploadError: $reason';
}

/// One upload in flight: the host's count so far, and a wake-up for each change.
final class _Upload {
  _Upload(this._onAcked);

  final void Function(int acked) _onAcked;
  int received = 0;
  String? _failure;
  Completer<void>? _wake;

  void acked(int bytes) {
    received = math.max(received, bytes);
    _onAcked(received);
    _wake?.complete();
    _wake = null;
  }

  void fail(String reason) {
    _failure ??= reason;
    _wake?.complete();
    _wake = null;
  }

  /// Completes on the next count; throws once the upload failed.
  Future<void> next() async {
    final failure = _failure;
    if (failure != null) throw UploadError(failure);
    await (_wake ??= Completer<void>()).future;
    final after = _failure;
    if (after != null) throw UploadError(after);
  }
}

/// The chunks of one preview, in order.
final class _PreviewParts {
  final List<Uint8List> _chunks = [];
  int length = 0;

  void add(Uint8List chunk) {
    _chunks.add(chunk);
    length += chunk.length;
  }

  Uint8List bytes() => Uint8List.fromList([for (final chunk in _chunks) ...chunk]);
}
