/// The app: Home, Workspace, Goal, the agent peek, Terminal, Connect and
/// Settings, wired to one controller. Every screen is a plain widget so it can be screenshot-tested.
library;

import 'dart:async';
import 'dart:io';

import 'package:app_links/app_links.dart';
import 'package:at_native/at_native.dart';
import 'package:flutter/services.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path_provider/path_provider.dart';

import 'app_controller.dart';
import 'design/layout.dart';
import 'diag/desk_diag.dart';
import 'diag/frame_watch.dart';
import 'design/pane.dart';
import 'design/style.dart';
import 'design/theme.dart';
import 'design/tokens.dart';
import 'notify/actions.dart';
import 'notify/background.dart';
import 'notify/inbox.dart';
import 'notify/key.dart';
import 'notify/permission.dart';
import 'notify/post.dart';
import 'notify/registrar.dart';
import 'pairing/pair_store.dart';
import 'pairing/pairing_service.dart';
import 'pairing/saved_pairing.dart';
import 'proto/messages.dart';
import 'screen_awake.dart';
import 'ssh/ssh_policy.dart';
import 'screens/agent_peek.dart';
import 'screens/agent_peek_of.dart';
import 'screens/canvas/canvas_desk.dart' show CanvasAsks;
import 'screens/canvas/goal_beside.dart';
import 'screens/conversation.dart' show SlowSends;
import 'screens/connect.dart';
import 'screens/desktop/desk_model.dart';
import 'screens/desktop/desk_shell.dart';
import 'screens/frame_safe.dart';
import 'screens/goal_menu.dart';
import 'screens/goal_view.dart';
import 'screens/home.dart';
import 'screens/home_menu.dart';
import 'screens/level_route.dart';
import 'screens/menu_parts.dart';
import 'screens/pending_post.dart';
import 'screens/question_block.dart';
import 'screens/sessions_sheet.dart';
import 'screens/settings.dart';
import 'screens/terminal.dart';
import 'screens/workspace_menu.dart';
import 'screens/workspace_view.dart';
import 'share/share_in.dart';
import 'share/share_inbox.dart';
import 'state/app_state.dart';
import 'state/canvas_camera.dart';
import 'state/channel_reads.dart';
import 'state/derive.dart';
import 'state/media.dart';
import 'state/preview_cache.dart';
import 'state/settings.dart';
import 'state/workspace_goals.dart';
import 'voice/model_shelf.dart';
import 'voice/voice_engine.dart';
import 'voice/voice_input.dart';
import 'voice/voice_model.dart';
import 'voice/voice_native.dart';

class RedilApp extends StatefulWidget {
  const RedilApp({
    required this.native,
    required this.pairStore,
    required this.settingsStore,
    this.deviceName = 'Phone',
    this.screenLight,
    this.shares,
    this.notificationKeys,
    this.pushTokens = const NoPushTokens(),
    this.pushNotes = const Stream.empty(),
    this.poster,
    this.diag,
    super.key,
  });

  /// Records whether changes get drawn, on a desktop.
  final DeskDiag? diag;

  final AtNative native;
  final PairStore pairStore;
  final SettingsStore settingsStore;
  final String deviceName;
  final NotificationKeyStore? notificationKeys;
  final PushTokenSource pushTokens;

  /// The sealed envelopes the push service hands over while the app is open.
  final Stream<String> pushNotes;

  /// The shade; the platform's unless a test hands in its own.
  final NotificationPoster? poster;

  /// Keeps the screen on; the platform's unless a test hands in its own.
  final ScreenLight? screenLight;

  /// What other apps share in; Android's own unless a test hands in its own.
  final ShareSource? shares;

  @override
  State<RedilApp> createState() => _RedilAppState();
}

class _RedilAppState extends State<RedilApp> with FrameSafeState<RedilApp> {
  late final AppController _controller = AppController(
    native: widget.native,
    pairStore: widget.pairStore,
    settingsStore: widget.settingsStore,
    deviceName: widget.deviceName,
    onReceived: (msg) => widget.diag?.changed('host ${describeMessage(msg)}'),
    voiceEngine: Platform.isAndroid
        ? (connect, device) => VoiceEngine(
              connect: connect,
              platform: AndroidVoicePlatform(),
              mic: RecordMic(),
              detector: sileroDetector(),
              device: device,
              arm: _controller.captures,
              probe: AndroidAudioProbe(),
            )
        : null,
    captureRoot: Platform.isAndroid ? () async => Directory('${(await getApplicationCacheDirectory()).path}/voice-capture') : null,
    previewCache: DiskPreviewCache(
      () async => Directory('${(await getApplicationSupportDirectory()).path}/media-previews'),
    ),
    notificationKeys: widget.notificationKeys,
    pushTokens: widget.pushTokens,
  );
  final _navigator = GlobalKey<NavigatorState>();

  /// The goal open beside a workspace's canvas on an expanded window (BD).
  final _beside = ValueNotifier<({String workspace, String goal, String? asked})?>(null);

  /// Where each workspace's canvas was left, while the app runs.
  final _canvases = <String, CanvasMemory>{};

  /// The route each workspace's canvas is on.
  final _workspaceRoutes = <String, Route<void>>{};

  /// Each raw view's text size while the app runs (decision BB), by session
  /// and pane, since pane ids repeat across herdr sessions.
  final _rawZooms = <String, TerminalZoom>{};
  bool _settingsOpen = false;

  /// What the desk has open (decision CQ), kept while the window is narrower.
  final _desk = DeskController();

  /// The host and session [_desk] holds things of; pane ids repeat across them.
  (String?, String)? _deskOf;

  /// The panes of the terminal routes on the stack, and the one the desk's
  /// pane shows: a pane stops streaming when neither has it.
  final _routeWatches = <String>[];
  String? _deskWatch;

  bool _isDesk(Size size) => _controller.ready && _controller.isPaired && atIsDesktop(size.width, size.height);

  bool get _onDesk {
    final context = _navigator.currentContext;
    return context != null && _isDesk(MediaQuery.sizeOf(context));
  }

  final _appLinks = AppLinks();
  StreamSubscription<Uri>? _links;
  String? _incomingLink;
  late final AppLifecycleListener _lifecycle;
  final _pages = PageWatch();
  late final _awake = ScreenAwake(widget.screenLight ?? PlatformScreenLight());
  ShareInbox? _shares;

  /// A line about a share, for the canvas it lands on to say.
  final _shareNote = ValueNotifier<String?>(null);

  /// The shade: one plugin behind the poster and the OS's permission, and the
  /// one consumer every push receiver (FCM today, APNs later) hands a note to.
  final _plugin = FlutterLocalNotificationsPlugin();
  late final NotificationPoster _poster = widget.poster ?? PluginPoster(plugin: _plugin, answerHandler: notifyActionMain);
  late final _notifications = AppNotifications(plugin: _plugin);
  late final _inbox = NotifyInbox(
    keys: widget.notificationKeys ?? SecureNotificationKeyStore(),
    poster: _poster,
    answerWhileLocked: () => _controller.settings.answerWhileLocked,
  );
  StreamSubscription<NotifyPayload>? _taps;
  StreamSubscription<String>? _pushes;
  StreamSubscription<String>? _linkPushes;

  /// Voice input's models and the loaded one (decision AF); they outlive any
  /// one screen, so a download keeps going after Settings closes.
  final _models = ModelShelf(
    root: () async => Directory('${(await getApplicationSupportDirectory()).path}/voice'),
    models: voiceModels,
  );
  final _transcriber = Transcriber();
  late final _voice = OnDeviceVoice(shelf: _models, model: parakeet, transcriber: _transcriber);

  @override
  void initState() {
    super.initState();
    widget.diag?.inState = (pane) => (
          turns: _controller.state.turns[pane]?.length ?? 0,
          pending: _controller.state.pending[pane]?.length ?? 0,
        );
    _controller
      ..deliver = _deliver
      ..addListener(_onChange);
    _pages.front.addListener(_syncAwake);
    _controller.boot();
    final source = widget.shares ?? (Platform.isAndroid ? PlatformShareSource() : null);
    if (source != null) {
      _shares = ShareInbox(source: source, controller: _controller, onShown: _showShared, onSaid: (line) => _shareNote.value = line)
        ..start();
    }
    unawaited(_models.load());
    // uriLinkStream also replays the link that launched the app.
    _links = _appLinks.uriLinkStream.listen(_onLink);
    // A desktop window out of sight keeps its network, so it keeps redialling.
    _lifecycle = AppLifecycleListener(
      onResume: _resumed,
      onHide: Platform.isAndroid || Platform.isIOS ? _controller.backgrounded : null,
      // Split screen can show the app again without focusing it.
      onShow: Platform.isAndroid || Platform.isIOS ? _controller.shown : null,
    );
    // Subscribed before the plugin is initialised: the launch tap is one of its
    // first events, and it is the one that opened this window.
    _taps = _poster.taps.listen(_openNotified);
    _pushes = widget.pushNotes.listen((envelope) => unawaited(_inbox.receive(envelope)));
    _linkPushes = _controller.pushedNotes.listen((envelope) => unawaited(_inbox.receive(envelope)));
    _notifications.addListener(_onChange);
    unawaited(_startNotifications());
  }

  /// The channels exist and the OS's answer is known before any note arrives.
  /// Nothing here asks for permission: the OS asks after a pairing.
  Future<void> _startNotifications() async {
    try {
      await _poster.init();
      await _poster.ensureChannels();
      await _notifications.refresh();
    } on Object catch (error) {
      debugPrint('notify: shade did not start: $error');
    }
  }

  void _resumed() {
    _controller.resumed();
    unawaited(_notifications.refresh());
  }

  /// Pairing asks the OS for notifications (exec plan: after pairing, not at
  /// launch), and drops the notes the last host left.
  Future<PairOutcome> _pair(String link) async {
    final outcome = await _controller.pairFromLink(link);
    if (outcome is PairSucceeded) {
      await _inbox.forgetHost(outcome.pairing.host);
      await _notifications.request();
    }
    return outcome;
  }

  Future<void> _saveManualSsh({
    required String sshHost,
    required int sshPort,
    required String sshUser,
    required String session,
    required int gatewayPort,
    required String hostKeyFingerprint,
    String? hostKeyType,
    SshKexPolicy kexPolicy = SshKexPolicy.postQuantumOnly,
  }) async {
    final pairing = await _controller.pairManualSsh(
      sshHost: sshHost,
      sshPort: sshPort,
      sshUser: sshUser,
      session: session,
      gatewayPort: gatewayPort,
      hostKeyFingerprint: hostKeyFingerprint,
      hostKeyType: hostKeyType,
      kexPolicy: kexPolicy,
    );
    if (pairing != null) {
      await _inbox.forgetHost(pairing.host);
      await _notifications.request();
    }
  }

  /// A tapped notification opens what it is about, whether the app was running
  /// or the tap launched it: a goal's question on that goal with the question
  /// docked (decision CK), an agent's own on Home with its peek.
  void _openNotified(NotifyPayload tapped) => unawaited(_openNotifiedPane(tapped));

  Future<void> _openNotifiedPane(NotifyPayload tapped) async {
    final paneId = tapped.pane;
    // The note's host and session first: its pane id means nothing on another.
    if (!await _controller.showNoteOrigin(host: tapped.host, session: tapped.session)) return;
    bool here() =>
        (tapped.host == null || _controller.state.host == tapped.host) &&
        (tapped.session == null || _controller.state.session == tapped.session) &&
        _controller.state.connection == Connection.live;
    // A hold or a failed goal opens its goal.
    if (tapped.channel case final channel?) {
      Workspace? owner() => here()
          ? _controller.state.workspaces.where((workspace) => workspace.channel?.id == channel).firstOrNull
          : null;
      var workspace = owner();
      for (var attempt = 0; workspace == null && attempt < 50; attempt++) {
        await Future<void>.delayed(const Duration(milliseconds: 100));
        if (!mounted) return;
        workspace = owner();
      }
      if (workspace == null || !mounted) return;
      _navigator.currentState?.popUntil((route) => route.isFirst);
      if (_settingsOpen) setState(() => _settingsOpen = false);
      switch (tapped.task) {
        // A failed goal is no longer among the open ones; its note names it.
        case final goal? when tapped.kind == NotifyKind.failed:
          _openGoal(workspace.id, goal);
        case final task?:
          _openQuestion(workspace, task);
        case null:
          _openWorkspace(workspace);
      }
      return;
    }
    var pane = here() ? _controller.state.paneById(paneId) : null;
    // The tap can arrive before the fleet that holds the pane does.
    for (var attempt = 0; pane == null && attempt < 50; attempt++) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
      if (!mounted) return;
      pane = here() ? _controller.state.paneById(paneId) : null;
    }
    if (pane == null || !mounted) return;
    // Home, not whatever terminal was open when the phone was put down.
    _navigator.currentState?.popUntil((route) => route.isFirst);
    if (_settingsOpen) setState(() => _settingsOpen = false);
    await _showAgent(pane);
  }

  void _onLink(Uri uri) {
    if (uri.scheme != 'redil' || uri.host != 'pair') return;
    final link = uri.toString();
    if (!_controller.isPaired) {
      setState(() => _incomingLink = link);
      return;
    }
    setState(() => _settingsOpen = false);
    _push(
      ConnectScreen(
        key: ValueKey(link),
        pair: _pair,
        initial: ConnectState.scan,
        sshKeys: _controller.sshKeys,
        onSaveManualSsh: _saveManualSsh,
        autoLink: link,
        onBack: () => _navigator.currentState?.maybePop(),
        onPaired: _returnHome,
      ),
    );
  }

  void _onChange() {
    _syncAwake();
    final of = (_controller.pairing?.id, _controller.state.session);
    if (_deskOf != null && _deskOf != of) _desk.reset();
    _deskOf = of;
    _logMutations();
    redraw();
  }

  var _tellOwed = false;

  /// [AppController.deliver]: a change raised mid-frame is told after it.
  void _deliver(VoidCallback tell) {
    if (!midFrame) return tell();
    widget.diag?.notifiedMidFrame(StackTrace.current);
    if (_tellOwed) return;
    _tellOwed = true;
    afterThisFrame(() {
      _tellOwed = false;
      tell();
    });
  }

  Mutations _logged = Mutations.empty;

  void _logMutations() {
    final diag = widget.diag;
    if (diag == null) return;
    final state = _controller.state;
    for (final line in mutationLines(_logged, state)) {
      diag.changed(line);
    }
    _logged = state.mutations;
  }

  void _syncAwake() =>
      _awake.update(setting: _controller.settings.keepAwake, frontPage: _pages.front.value);

  @override
  void dispose() {
    _links?.cancel();
    _taps?.cancel();
    _pushes?.cancel();
    _linkPushes?.cancel();
    _shares?.close();
    _shareNote.dispose();
    _desk.dispose();
    _notifications.removeListener(_onChange);
    _notifications.dispose();
    _lifecycle.dispose();
    _pages.front.removeListener(_syncAwake);
    _pages.front.dispose();
    _controller.removeListener(_onChange);
    _controller.dispose();
    _models.dispose();
    unawaited(_transcriber.dispose());
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    widget.diag?.appBuilt();
    final state = _controller.state;
    return AtTheme(
      choice: _controller.settings.theme,
      builder: (context) => MaterialApp(
      title: 'Redil',
      debugShowCheckedModeBanner: false,
      theme: atThemeData(AtColors.current),
      // The palette switches at once; a theme still fading would lag behind it.
      themeAnimationStyle: AnimationStyle.noAnimation,
      scrollBehavior: const AtScrollBehavior(),
      navigatorKey: _navigator,
      navigatorObservers: [_pages, ?widget.diag],
      builder: (context, child) => AtDeskScope(
        active: _isDesk(MediaQuery.sizeOf(context)),
        child: child!,
      ),
      home: Builder(
        builder: (context) => Material(
          color: AtColors.bg,
          child: Padding(
            padding: EdgeInsets.only(
              bottom: MediaQuery.viewInsetsOf(context).bottom,
            ),
            child: !_controller.ready
                ? ColoredBox(color: AtColors.bg)
                : !_controller.isPaired
                ? ConnectScreen(
                    key: ValueKey(_incomingLink),
                    pair: _pair,
                    initial: ConnectState.scan,
                    sshKeys: _controller.sshKeys,
                    onSaveManualSsh: _saveManualSsh,
                    autoLink: _incomingLink,
                  )
                : _isDesk(MediaQuery.sizeOf(context))
                ? _deskShell()
                : _settingsOpen
                ? _settingsScreen(onBack: () => setState(() => _settingsOpen = false))
                : LevelUnder(
                    child: HomeScreen(
                      key: ValueKey(_controller.pairing?.id),
                      state: state,
                      onOpenWorkspace: _openWorkspace,
                      onWorkspaceMenu: _openWorkspaceMenu,
                      onOpenQuestion: _openQuestion,
                      onOpenAgent: _showAgent,
                      onHomeMenu: _openHomeMenu,
                      onSessions: _openSessions,
                      onHosts: _openHosts,
                      freshWorkspace: _freshWorkspace,
                      voice: _controller.voice,
                      onSettings: () => setState(() => _settingsOpen = true),
                      onRetry: _controller.retry,
                      onPairAgain: () => _push(_pairAgainScreen(onBack: () => _navigator.currentState?.maybePop())),
                    ),
                  ),
          ),
        ),
        ),
      ),
    );
  }

  Widget _pairAgainScreen({required VoidCallback onBack, bool lost = true, bool fromSettings = false}) => ConnectScreen(
        pair: _pair,
        initial: lost ? ConnectState.lost : ConnectState.scan,
        initialTransport: _controller.pairing?.transport == HostTransport.ssh ? ConnectTransport.ssh : ConnectTransport.osewa,
        sshKeys: _controller.sshKeys,
        onSaveManualSsh: _saveManualSsh,
        fromSettings: fromSettings,
        lastHost: _controller.pairing?.host,
        lastSession: _controller.pairing?.session,
        onBack: onBack,
        onPaired: _returnHome,
      );

  /// Home, from 1024 x 600 (decision CQ).
  Widget _deskShell() => DeskShell(
        key: ValueKey(_controller.pairing?.id),
        state: _controller.state,
        controller: _desk,
        railMode: _controller.settings.deskRail,
        paneWidth: _controller.settings.deskPaneWidth,
        lastWorkspaceId: _controller.settings.deskWorkspace,
        canvas: (_, id) => _workspaceScreen(id, onBack: _desk.escape, showBack: false),
        pane: (_, open) => _deskPane(open),
        onRailMode: (mode) => unawaited(_controller.setDeskRail(mode)),
        onPaneWidth: (width) => unawaited(_controller.setDeskPaneWidth(width)),
        onWorkspaceSelected: (id) => unawaited(_controller.setDeskWorkspace(id)),
        onOpenTerminal: (pane, {required pointer}) {
          // Read before opening clears it, so it starts at what you missed.
          final since = isReady(pane);
          _controller.noteOpened(pane);
          _desk.open(DeskTerminalPane(paneId: pane.id, since: since), pointer: pointer);
        },
        onPairAgain: () => _desk.open(const DeskConnectPane(lost: true), pointer: true),
      );

  /// A screen's own way back, in the pane. Escape steps out of full width
  /// first; the Back button closes. Neither moves.
  void _deskBack() =>
      HardwareKeyboard.instance.isLogicalKeyPressed(LogicalKeyboardKey.escape) ? _desk.escape() : _desk.close();

  Widget _deskPane(DeskPane open) => switch (open) {
        DeskGoalPane(:final workspaceId, :final goalId, :final askedTask) => KeyedSubtree(
            key: ValueKey('goal $workspaceId $goalId $askedTask'),
            child: _goalScreen(workspaceId, goalId, asked: askedTask, onBack: _deskBack),
          ),
        DeskTerminalPane(:final paneId, :final since, :final startedIn) => _Watching(
            paneId: paneId,
            onWatch: (id) {
              _deskWatch = id;
              _controller.watch(id);
            },
            onUnwatch: (id) {
              if (_deskWatch == id) _deskWatch = null;
              if (!_routeWatches.contains(id)) _controller.unwatch(id);
            },
            child: KeyedSubtree(
              key: ValueKey('terminal $paneId'),
              child: _terminalScreen(
                paneId,
                initialView: _viewFor(_controller.state.paneById(paneId)),
                since: since,
                startedIn: startedIn,
                onBack: _deskBack,
              ),
            ),
          ),
        DeskSettingsPane() => _settingsScreen(onBack: _desk.close),
        DeskConnectPane(:final lost) => _pairAgainScreen(onBack: _desk.close, lost: lost),
      };

  /// Shown in place of Home, or [pushed] over a terminal (its voice note links here).
  Widget _settingsScreen({required VoidCallback onBack, bool pushed = false}) => SettingsScreen(
        pairing: _controller.pairing,
        connection: _controller.state.connection,
        settings: _controller.settings,
        buildInfo: widget.native.buildInfo(),
        sshKeys: _controller.sshKeys,
        onBack: onBack,
        onPairAgain: () {
          if (_onDesk) {
            _desk.open(const DeskConnectPane(lost: true), pointer: true);
            return;
          }
          setState(() => _settingsOpen = false);
          _push(_pairAgainScreen(onBack: () => _navigator.currentState?.maybePop(), fromSettings: true));
        },
        onForget: () async {
          setState(() => _settingsOpen = false);
          _desk.close();
          if (pushed) _navigator.currentState?.popUntil((route) => route.isFirst);
          final leaving = _controller.pairing?.host;
          if (leaving != null) await _inbox.forgetHost(leaving);
          await _controller.forget();
        },
        onLabels: (on) => _controller.setLabels(on: on),
        onTerminalView: _controller.setTerminalView,
        onTheme: _controller.setTheme,
        onKeepAwake: (on) => _controller.setKeepAwake(on: on),
        onNotifyKind: (kind, on) => _controller.setNotifyKind(kind, on: on),
        onAnswerWhileLocked: (on) async {
          await _controller.setAnswerWhileLocked(on: on);
          // The buttons in the shade are what the switch is about: post again.
          await _inbox.answerWhileLockedChanged();
        },
        onDictation: (on) => _controller.setDictation(on: on),
        captures: _controller.captures?.status,
        onCaptureArmed: (on) => _controller.setCaptureArmed(on: on),
        onCaptureRaw: (on) => _controller.setCaptureRaw(on: on),
        onCaptureUpload: _controller.uploadCaptures,
        models: _models,
        notification: _notifications,
      );

  void _openSettingsOver() {
    if (_onDesk) {
      _navigator.currentState?.popUntil((route) => route.isFirst);
      _desk.open(const DeskSettingsPane(), pointer: !keyboardMove());
      return;
    }
    _push(
      ListenableBuilder(
        listenable: _controller,
        builder: (_, _) => _settingsScreen(
          onBack: () => _navigator.currentState?.pop(),
          pushed: true,
        ),
      ),
    );
  }

  Route<void> _push(Widget screen, {bool replace = false, String? name}) {
    final still = MediaQuery.disableAnimationsOf(_navigator.currentContext!);
    final duration = still ? Duration.zero : AtMotion.tExit;
    final route = PageRouteBuilder<void>(
      settings: RouteSettings(name: name),
      // No Scaffold here, so lift the screen above the keyboard ourselves.
      pageBuilder: (context, _, _) => Material(
        color: AtColors.bg,
        child: Padding(
          padding: EdgeInsets.only(
            bottom: MediaQuery.viewInsetsOf(context).bottom,
          ),
          child: screen,
        ),
      ),
      transitionDuration: duration,
      reverseTransitionDuration: duration,
      transitionsBuilder: (_, animation, _, child) =>
          RouteFade(animation: animation, child: child),
    );
    final navigator = _navigator.currentState;
    if (replace) {
      navigator?.pushReplacement(route);
    } else {
      navigator?.push(route);
    }
    return route;
  }

  /// An agent named outside its workspace's own screens: its peek. A shell
  /// has none, so it opens.
  Future<void> _showAgent(Pane pane) async {
    final workspace = _controller.state.workspaceOf(pane.id);
    if (workspace == null) return;
    if (pane.agent == null) {
      _openTerminal(pane, since: false);
      return;
    }
    await _openPeek(workspace.id, pane);
  }

  /// Tapping a workspace row (decision CH): its agents, its goals and the box
  /// that sends a new one. [under] puts it there with a goal about to cover it.
  void _openWorkspace(Workspace workspace, {bool under = false}) {
    final id = workspace.id;
    if (_onDesk) {
      _desk.select(id);
      unawaited(_controller.setDeskWorkspace(id));
      return;
    }
    void closeBeside() => _beside.value = null;
    final screen = ListenableBuilder(
      listenable: Listenable.merge([_controller, _beside]),
      builder: (_, _) {
        final open = _beside.value;
        final beside = open != null && open.workspace == id ? open : null;
        return GoalBeside(
          onClose: closeBeside,
          goal: beside == null
              ? null
              : KeyedSubtree(
                  key: ValueKey('goal ${beside.goal} ${beside.asked}'),
                  child: _goalScreen(id, beside.goal, asked: beside.asked, onBack: closeBeside),
                ),
          canvas: _workspaceScreen(
            id,
            // Home, whether or not a goal is open beside the canvas.
            onBack: () => beside == null ? _navigator.currentState?.maybePop() : _navigator.currentState?.pop(),
          ),
        );
      },
    );
    final route = LevelRoute(
      settings: RouteSettings(name: 'workspace:$id'),
      still: MediaQuery.disableAnimationsOf(_navigator.currentContext!),
      instant: under || keyboardMove(),
      page: (context) => _level(context, screen),
    );
    _workspaceRoutes[id] = route;
    unawaited(_navigator.currentState?.push(route).whenComplete(() {
      if (_workspaceRoutes[id] != route) return;
      _workspaceRoutes.remove(id);
      if (_beside.value?.workspace == id) _beside.value = null;
    }));
  }

  Widget _workspaceScreen(String id, {required VoidCallback onBack, bool showBack = true}) {
    ChannelPlace place(String channel) =>
        (host: _controller.state.host, session: _controller.state.session, channel: channel);
    final memory = _canvases.putIfAbsent(
        '${_controller.state.host}/${_controller.state.session}/$id', CanvasMemory.new);
    return WorkspaceScreen(
      state: _controller.state,
      workspaceId: id,
      onBack: onBack,
      showBack: showBack,
      onOpenGoal: (goal) => _openGoal(id, goal),
      onDecide: _controller.decide,
      onCorrect: (channel, goal, text) => _controller.post(channel, text, thread: goal),
      onOpenAgent: (pane) => unawaited(_openPeek(id, pane)),
      onCanvasAgent: (pane) {
        // Read before opening clears it, so it starts at what you missed.
        final since = isReady(pane);
        _controller.noteOpened(pane);
        _openTerminal(pane, since: since);
      },
      onTerminate: _controller.terminate,
      onOpenTerminal: (pane) => _openTerminal(pane, since: isReady(pane)),
      onSettings: () => _openChannelSettings(id),
      onStartLead: () => _controller.startLead(id),
      onOpenStarted: (pane) {
        _controller.takeStartedPane();
        unawaited(_openStarted(pane));
      },
      onClearStartNotes: _controller.clearStartNotes,
      memory: memory,
      shareNotes: _shareNote,
      teach: !_controller.settings.canvasTaught,
      onTaught: () => unawaited(_controller.setCanvasTaught()),
      onWatch: _controller.watchChannel,
      onUnwatch: _controller.unwatchChannel,
      asks: (channel) => _ChannelAsks(_controller, channel),
      onPost: (channel, text, {mentions = const [], terms, notes = const []}) =>
          _controller.post(channel, text, mentions: mentions, terms: terms, notes: notes),
      onRetryPost: _controller.retryPost,
      onDeletePost: _controller.deletePost,
      onRetry: _controller.retry,
      terms: (channel) => _controller.settings.goalTerms[channel],
      onTerms: (channel, choice) => unawaited(_controller.setGoalTerms(channel, choice)),
      voice: _controller.settings.dictation ? _voice : null,
      onVoiceSettings: _openSettingsOver,
      readAt: (channel, goal) => _controller.channelReadAt(place(channel), thread: goal),
      onRead: (channel, at) => unawaited(_controller.markChannelRead(place(channel), at: at)),
      onReadOlder: _controller.readOlder,
      onRetryOlder: _controller.retryOlder,
    );
  }

  /// Something was just shared in: its tray is on this workspace's canvas.
  void _showShared(String id) {
    final navigator = _navigator.currentState;
    final workspace = _controller.state.workspaceById(id);
    if (!mounted || navigator == null || workspace == null) return;
    if (_settingsOpen) setState(() => _settingsOpen = false);
    _beside.value = null;
    final open = _workspaceRoutes[id];
    if (open != null && open.isActive) {
      navigator.popUntil((route) => route == open);
    } else {
      navigator.popUntil((route) => route.isFirst);
      _openWorkspace(workspace);
    }
  }

  /// No Scaffold here, so a level is lifted above the keyboard by hand.
  static Widget _level(BuildContext context, Widget screen) => Material(
        color: AtColors.bg,
        child: Padding(padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom), child: screen),
      );

  /// The question a workspace's yellow square or a notification named: its
  /// goal, where it is docked, or for a task of no goal the peek of the agent
  /// that holds it; the workspace when neither is on the phone.
  void _openQuestion(Workspace workspace, String task) {
    final state = _controller.state;
    if (goalOfTask(state, workspace.id, task) case final goal?) {
      _openGoal(workspace.id, goal, asked: task);
      return;
    }
    final channel = workspace.channel?.id;
    for (final each in state.workspaces) {
      if (each.channel?.id != channel) continue;
      if (each.panes.where((pane) => pane.heldTask == task).firstOrNull case final holder?) {
        unawaited(_openPeek(each.id, holder));
        return;
      }
    }
    _openWorkspace(workspace);
  }

  /// A goal's view (decision CK). It always sits on its workspace, so Back
  /// leads there; another goal of the same workspace takes its place.
  void _openGoal(String workspaceId, String goal, {String? asked}) {
    final navigator = _navigator.currentState;
    final workspace = _controller.state.workspaceById(workspaceId);
    if (navigator == null || workspace == null) return;
    if (_onDesk) {
      navigator.popUntil((route) => route.isFirst);
      _desk.open(DeskGoalPane(workspaceId: workspaceId, goalId: goal, askedTask: asked), pointer: !keyboardMove());
      unawaited(_controller.setDeskWorkspace(workspaceId));
      return;
    }
    // A goal is a level above any terminal: Back from it leads to its
    // workspace, never to an agent's screen.
    navigator.popUntil((route) => route.settings.name != terminalRoute);
    String? top;
    navigator.popUntil((route) {
      top = route.settings.name;
      return true;
    });
    final window = MediaQuery.sizeOf(navigator.context);
    if (atDocksBeside(window.width, window.height)) {
      final canvas = _workspaceRoutes[workspaceId];
      if (canvas != null && canvas.isActive) {
        navigator.popUntil((route) => route == canvas);
      } else {
        _openWorkspace(workspace);
      }
      _beside.value = (workspace: workspaceId, goal: goal, asked: asked);
      return;
    }
    _beside.value = null;
    final name = 'goal:$workspaceId#$goal';
    if (top == name) return;
    final beside = top?.startsWith('goal:$workspaceId#') ?? false;
    if (!beside && top != 'workspace:$workspaceId') _openWorkspace(workspace, under: true);
    final route = _goalRoute(workspaceId, goal, name, asked: asked);
    unawaited(beside ? navigator.pushReplacement(route) : navigator.push(route));
  }

  LevelRoute _goalRoute(String workspaceId, String goal, String name, {String? asked}) {
    final screen = ListenableBuilder(
      listenable: _controller,
      builder: (_, _) => _goalScreen(workspaceId, goal, asked: asked, onBack: () => _navigator.currentState?.maybePop()),
    );
    return LevelRoute(
      settings: RouteSettings(name: name),
      still: MediaQuery.disableAnimationsOf(_navigator.currentContext!),
      instant: keyboardMove(),
      page: (context) => _level(context, screen),
    );
  }

  Widget _goalScreen(String workspaceId, String goal, {String? asked, required VoidCallback onBack}) {
    ChannelPlace place(String channel) =>
        (host: _controller.state.host, session: _controller.state.session, channel: channel);
    return GoalScreen(
      state: _controller.state,
      workspaceId: workspaceId,
      goalId: goal,
      asked: asked,
      onBack: onBack,
      onOpenAgent: (pane) => unawaited(_openPeek(workspaceId, pane)),
      onOpenTerminal: (pane) {
        _controller.noteOpened(pane);
        _openTerminal(pane, since: isReady(pane));
      },
      onWatch: _controller.watchChannel,
      onUnwatch: _controller.unwatchChannel,
      onPost: (channel, text,
              {required thread, mentions = const [], media = const [], resume = false, agrees, hardline}) =>
          _controller.post(channel, text,
              thread: thread, mentions: mentions, media: media, resume: resume, agrees: agrees, hardline: hardline),
      onResume: _controller.resumeHold,
      onRetryPost: _controller.retryPost,
      onDeletePost: _controller.deletePost,
      onRetry: _controller.retry,
      onGoalMenu: (held) {
        final channel = _controller.state.channelOf(workspaceId)?.id;
        return channel == null ? null : _openGoalMenu(channel, held);
      },
      onSettings: () => _openChannelSettings(workspaceId),
      voice: _controller.settings.dictation ? _voice : null,
      onVoiceSettings: _openSettingsOver,
      readAt: (channel, thread) => _controller.channelReadAt(place(channel), thread: thread),
      onRead: (channel, thread, at) => unawaited(_controller.markChannelRead(place(channel), thread: thread, at: at)),
      onReadOlder: _controller.readOlder,
      onRetryOlder: _controller.retryOlder,
    );
  }

  /// A tap on an agent's tile, row or name (decision CJ): its peek. Held in
  /// the pane switcher of [from]'s terminal, Open terminal takes that one's
  /// place; true when it asked for [from] itself.
  Future<bool> _openPeek(String workspaceId, Pane pane, {String? from}) async {
    var here = false;
    // A hold on a task of no goal is asked here, and only the log says what it asks.
    final held = pane.heldTask == null ? null : _controller.state.channelOf(workspaceId)?.id;
    if (held != null) _controller.watchChannel(held);
    final slow = SlowSends();
    _controller.setOpenPane(pane.id);
    _controller.noteOpened(pane);
    _controller.clearTermination();
    await showAgentPeek(
      context: _navigator.currentContext!,
      builder: (sheet) => ListenableBuilder(
        listenable: _controller,
        builder: (_, _) {
          final state = _controller.state;
          final workspace = state.workspaceById(workspaceId);
          final current = state.paneById(pane.id);
          if (workspace == null || current == null) {
            // Terminated, or its workspace closed, while open.
            WidgetsBinding.instance.addPostFrameCallback((_) {
              if (sheet.mounted && (ModalRoute.of(sheet)?.isCurrent ?? false)) Navigator.of(sheet).pop();
            });
            return const SizedBox.shrink();
          }
          final agent = peekAgent(state, workspace, workspaceModel(state, workspaceId), current);
          final termination = state.termination;
          if (held != null) _readBackTo(held, current.heldTask);
          final loose = looseHold(state, workspace, current);
          final task = current.heldTask;
          final replies = [
            if (held != null && task != null)
              for (final post in state.pendingPosts(held))
                if (post.thread == task) post,
          ];
          slow.keep({for (final post in replies) post.request});
          return AgentPeek(
            agent: agent,
            onOpenGoal: () {
              final goal = agent.goal;
              if (goal == null) return;
              Navigator.of(sheet).pop();
              _openGoal(workspaceId, goal.id);
            },
            onOpenTerminal: () {
              Navigator.of(sheet).pop();
              if (current.id == from) {
                here = true;
                return;
              }
              // Read before opening cleared it, so it starts at what you missed.
              _openTerminal(current, since: isReady(pane), replace: from != null);
            },
            onTerminate: () => _controller.terminate(current.id, agent.tile.name),
            terminating: termination?.pane == current.id && termination is TerminateSent,
            refused: switch (termination) {
              TerminateRefused(pane: final of, :final reason) when of == current.id => reason,
              _ => null,
            },
            onAnswer: (answer) {
              if (agent.question?.ask is! LooseHoldAsk) {
                _controller.answer(current.id, answer);
              } else if (loose != null && answer is ReplyAnswer) {
                _controller.post(loose.channel, answer.text, thread: loose.task.id, resume: true);
              }
            },
            onResume: loose == null ? null : () => _controller.resumeHold(loose.channel, loose.task.id),
            replies: [
              for (final post in replies)
                PendingPostBlock(
                  key: ValueKey('reply ${post.request}'),
                  state: state,
                  post: post,
                  slow: slow,
                  arriving: false,
                  onRetry: _controller.retryPost,
                  onDelete: _controller.deletePost,
                ),
            ],
          );
        },
      ),
    );
    if (held != null) _controller.unwatchChannel(held);
    slow.dispose();
    _controller.setOpenPane(null);
    // Terminated from over its own terminal: there is nothing left to show.
    if (from == pane.id && _controller.state.termination?.pane == pane.id && _controller.state.paneById(pane.id) == null) {
      _onDesk ? _desk.close() : _navigator.currentState?.pop();
    }
    if (_controller.state.termination is! TerminateSent) _controller.clearTermination();
    return here;
  }

  /// Reads older pages of [channel]'s log until it holds [task].
  void _readBackTo(String channel, String? task) {
    final log = _controller.state.channelById(channel);
    if (task == null || log == null || log.held.any((entry) => entry is ChannelTask && entry.id == task)) return;
    WidgetsBinding.instance.addPostFrameCallback((_) => _controller.readOlder(channel));
  }

  /// Holding a workspace name: what the host can start there, and starting it.
  /// Held from the pane switcher of [from]'s terminal, the new agent's
  /// terminal takes that one's place.
  Future<void> _openWorkspaceMenu(Workspace workspace, {String? from}) async {
    _controller.clearStartNotes();
    _controller.clearWorkspaceClosure();
    _controller.clearWorktree();
    final pane = await atSheet<String>(
      context: _navigator.currentContext!,
      backgroundColor: const Color(0x00000000),
      barrierColor: AtColors.scrim,
      isScrollControlled: true,
      sheetAnimationStyle: sheetMotion(_navigator.currentContext!),
      builder: (sheet) => ListenableBuilder(
        listenable: _controller,
        builder: (_, _) {
          final current = _controller.state.workspaceById(workspace.id);
          final shown = current ?? workspace;
          return WorkspaceMenu(
            state: _controller.state,
            workspace: shown,
            onClose: () => _controller.closeWorkspace(shown),
            onStart: (launcher) => _controller.startAgent(shown.id, launcher),
            startedPane: _controller.state.startedPane,
            onCreateWorktree: (branch, base, start) =>
                _controller.createWorktree(shown, branch, base: base, start: start),
            worktreeStart: _controller.settings.worktreeStart,
            onWorktreeStart: (kind) => unawaited(_controller.setWorktreeStart(kind)),
          );
        },
      ),
    );
    if (_controller.state.workspaceClosure is! CloseWorkspaceSent) _controller.clearWorkspaceClosure();
    final worktree = _controller.state.worktree;
    if (worktree is! WorktreeSent) _controller.clearWorktree();
    final started = _controller.takeStartedPane() ?? pane;
    if (started != null) {
      await _openStarted(started, from: from);
    } else if (worktree is WorktreeDone) {
      // only a shell, or its agent did not start: the new row lights up on Home
      await _light(worktree.made);
    }
  }

  /// The goal head's settings control (decision BU): the sheet over the goal,
  /// which closes back to it.
  Future<void> _openChannelSettings(String workspaceId) async {
    final workspace = _controller.state.workspaceById(workspaceId);
    final channel = workspace?.channel;
    if (workspace == null || channel == null) return;
    await atSheet<void>(
      context: _navigator.currentContext!,
      backgroundColor: const Color(0x00000000),
      barrierColor: AtColors.scrim,
      isScrollControlled: true,
      sheetAnimationStyle: sheetMotion(_navigator.currentContext!),
      builder: (_) => ListenableBuilder(
        listenable: _controller,
        builder: (_, _) => WorkspaceMenu(
          state: _controller.state,
          workspace: _controller.state.workspaceById(workspaceId) ?? workspace,
          startAt: 5,
          onClose: () {},
          onReadSettings: () => _controller.readChannelSettings(channel.id),
          onReadModels: _controller.readModels,
          onSetRole: (role, choice) => _controller.setChannelRole(channel.id, role, choice),
          onStart: (_) {},
        ),
      ),
    );
  }

  /// Holding a goal line (decision BP): the goal, and closing it.
  Future<void> _openGoalMenu(String channel, ChannelGoal goal) async {
    _controller.clearGoalClose(goal.id);
    await atSheet<void>(
      context: _navigator.currentContext!,
      backgroundColor: const Color(0x00000000),
      barrierColor: AtColors.scrim,
      isScrollControlled: true,
      sheetAnimationStyle: sheetMotion(_navigator.currentContext!),
      builder: (_) => ListenableBuilder(
        listenable: _controller,
        builder: (_, _) => GoalMenu(
          state: _controller.state,
          goal: goalIn(_controller.state, channel, goal.id) ?? goal,
          onClose: () => _controller.closeGoal(channel, goal.id),
          onTerminal: switch (goal.lead) {
            AgentAuthor(:final pane?) when !goalFinished(goal) => () {
                final lead = _controller.state.paneById(pane);
                if (lead == null) return;
                _navigator.currentState?.pop();
                _controller.noteOpened(lead);
                _openTerminal(lead, since: isReady(lead));
              },
            _ => null,
          },
        ),
      ),
    );
    _controller.clearGoalClose(goal.id);
  }

  /// The workspace a menu just made, until its row's light has settled.
  String? _freshWorkspace;

  Future<void> _light(String workspace) async {
    setState(() => _freshWorkspace = workspace);
    await Future<void>.delayed(RowLight.duration);
    if (mounted && _freshWorkspace == workspace) setState(() => _freshWorkspace = null);
  }

  /// Holding empty space on Home: the session's own options, for now only
  /// New workspace. It closes onto Home, not into the new shell (decision AA).
  Future<void> _openHomeMenu() async {
    _controller.clearCreation();
    final made = await atSheet<String>(
      context: _navigator.currentContext!,
      backgroundColor: const Color(0x00000000),
      barrierColor: AtColors.scrim,
      isScrollControlled: true,
      sheetAnimationStyle: sheetMotion(_navigator.currentContext!),
      builder: (_) => ListenableBuilder(
        listenable: _controller,
        builder: (_, _) => HomeMenu(
          state: _controller.state,
          folders: recentFolders(_controller.state),
          onCreate: _controller.createWorkspace,
        ),
      ),
    );
    if (_controller.state.creation is! CreateSent) _controller.clearCreation();
    if (made == null || !mounted) return;
    await _light(made);
  }

  void _returnHome() {
    setState(() => _settingsOpen = false);
    if (_desk.pane case DeskSettingsPane() || DeskConnectPane()) _desk.close();
    _navigator.currentState?.popUntil((route) => route.isFirst);
  }

  Future<void> _openHosts() async {
    final hosts = _controller.hosts;
    final current = hosts.firstOrNull;
    if (current == null) return;
    final others = hosts.skip(1).toList()..sort((a, b) => a.host.compareTo(b.host));
    final choice = await atSheet<({SavedPairing? host})>(
      context: _navigator.currentContext!,
      backgroundColor: const Color(0x00000000),
      barrierColor: AtColors.scrim,
      isScrollControlled: true,
      sheetAnimationStyle: sheetMotion(_navigator.currentContext!),
      builder: (sheet) => SheetSurface(
        padding: const EdgeInsets.fromLTRB(AtSpace.edgeSheet, 6, AtSpace.edgeSheet, AtSpace.space5),
        child: ConstrainedBox(
          constraints: BoxConstraints(maxHeight: MediaQuery.sizeOf(sheet).height * 0.7),
          child: SingleChildScrollView(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              mainAxisSize: MainAxisSize.min,
              children: [
                const Lbl('// hosts'),
                MenuRows(
                  children: [
                    MenuRow(
                      name: current.host,
                      action: 'current',
                      semanticsLabel: '${current.host}, current host',
                      onTap: () => Navigator.of(sheet).pop(),
                    ),
                    for (final host in others)
                      MenuRow(
                        name: host.host,
                        detail: hosts.where((other) => other.host == host.host).length > 1
                            ? host.addr
                            : null,
                        action: '›',
                        semanticsLabel: '${host.host}, ${host.addr}',
                        onTap: () => Navigator.of(sheet).pop((host: host)),
                      ),
                    MenuRow(
                      name: 'Add host',
                      action: '+',
                      semanticsLabel: 'Add host',
                      onTap: () => Navigator.of(sheet).pop((host: null)),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
    if (!mounted || choice == null) return;
    if (choice.host case final host?) {
      await _controller.switchHost(host);
      return;
    }
    _push(ConnectScreen(
      pair: _pair,
      initial: ConnectState.scan,
      sshKeys: _controller.sshKeys,
      onSaveManualSsh: _saveManualSsh,
      onBack: () => _navigator.currentState?.maybePop(),
      onPaired: _returnHome,
    ));
  }

  /// Tapping `[ session ]` on Home: the host's running sessions (decision AX).
  Future<void> _openSessions() async {
    _controller.clearSessionSwitch();
    _controller.listSessions();
    await atSheet<void>(
      context: _navigator.currentContext!,
      backgroundColor: const Color(0x00000000),
      barrierColor: AtColors.scrim,
      isScrollControlled: true,
      sheetAnimationStyle: sheetMotion(_navigator.currentContext!),
      builder: (_) => ListenableBuilder(
        listenable: _controller,
        builder: (_, _) => SessionsSheet(state: _controller.state, onSwitch: _controller.switchSession),
      ),
    );
  }

  /// Opens the terminal of an agent the host just started. The fleet that
  /// holds it comes first, but its change may still be on the way.
  Future<void> _openStarted(String paneId, {String? from}) async {
    var pane = _controller.state.paneById(paneId);
    for (var attempt = 0; pane == null && attempt < 50; attempt++) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
      if (!mounted) return;
      pane = _controller.state.paneById(paneId);
    }
    if (pane == null) return;
    final path = _controller.state.workspaceOf(paneId)?.path;
    // Left that terminal while waiting: replacing would replace Home instead.
    final replace = from != null && _controller.watches(from);
    if (replace) _controller.noteOpened(pane);
    _openTerminal(
      pane,
      since: isReady(pane),
      replace: replace,
      startedIn: path == null ? null : shortFolder(path),
    );
  }

  TerminalView _viewFor(Pane? pane) => pane?.agent == null ? TerminalView.raw : _controller.settings.terminalView;

  void _openTerminal(Pane pane, {required bool since, bool replace = false, String? startedIn}) {
    if (_onDesk) {
      _navigator.currentState?.popUntil((route) => route.isFirst);
      _desk.open(DeskTerminalPane(paneId: pane.id, since: since, startedIn: startedIn), pointer: !keyboardMove());
      return;
    }
    final view = _viewFor(pane);
    _routeWatches.add(pane.id);
    _controller.watch(pane.id);
    final route = _push(
      ListenableBuilder(
        listenable: _controller,
        builder: (_, _) => _terminalScreen(
          pane.id,
          initialView: view,
          since: since,
          startedIn: startedIn,
          onBack: () => _navigator.currentState?.maybePop(),
        ),
      ),
      replace: replace,
      name: terminalRoute,
    );
    // However the terminal goes (Back, another pane in its place, the way to
    // its goal), the host stops streaming it.
    unawaited(route.popped.then((_) {
      _routeWatches.remove(pane.id);
      if (_deskWatch != pane.id) _controller.unwatch(pane.id);
    }));
  }

  Widget _terminalScreen(
    String paneId, {
    required TerminalView initialView,
    required bool since,
    required VoidCallback onBack,
    String? startedIn,
  }) {
    final agent = _controller.state.paneById(paneId)?.agent;
    return TerminalScreen(
      diag: widget.diag,
      state: _controller.state,
      paneId: paneId,
      native: widget.native,
      initialView: initialView,
      switcherActive: _controller.settings.switcherActive,
      onSwitcherActive: (on) => _controller.setSwitcherActive(on: on),
      sinceLeft: since,
      hasRawPath: _controller.hasRawPath,
      openRaw: _controller.openRaw,
      zoomFor: (id) => _rawZooms.putIfAbsent('${_controller.state.session}/$id', TerminalZoom.new),
      onSend: (text) => _controller.sendPrompt(paneId, text),
      onSendMedia: (text, media) => _controller.sendMedia(paneId, text, media),
      onResend: (prompt) => _controller.resendPrompt(paneId, prompt),
      onDelete: _controller.deletePrompt,
      onAnswer: (answer) => _controller.answer(paneId, answer),
      onStop: () => _controller.stop(paneId),
      onBack: onBack,
      onRetry: _controller.retry,
      commands: agent == null
          ? const []
          : _controller.state.commands[agent.harness.name] ?? const [],
      recentCommands: agent == null
          ? const []
          : _controller.settings.recentCommands[agent.harness.name] ?? const [],
      onCommandUsed: (name) {
        if (agent != null) unawaited(_controller.usedCommand(agent.harness.name, name));
      },
      onSwitch: (next) {
        // The copy the switcher handed over, before noteOpened marks it seen.
        final since = isReady(next);
        _controller.noteOpened(next);
        _openTerminal(next, since: since, replace: true);
      },
      onWorkspaceMenu: (workspace) => _openWorkspaceMenu(workspace, from: paneId),
      onAgentPeek: (held) async {
        final workspace = _controller.state.workspaceOf(held.id);
        return workspace != null && await _openPeek(workspace.id, held, from: paneId);
      },
      onOpenGoal: (goal) {
        final workspace = _controller.state.workspaceOf(paneId);
        if (workspace != null) _openGoal(workspace.id, goal);
      },
      onTellLead: _controller.tellLead,
      startedIn: startedIn,
      voice: _controller.settings.dictation ? _voice : null,
      onVoiceSettings: _openSettingsOver,
    );
  }
}

/// Streams the desk pane's terminal while it is on screen: through a switch to
/// another pane, and until it closes or the window stops being a desk.
class _Watching extends StatefulWidget {
  const _Watching({required this.paneId, required this.onWatch, required this.onUnwatch, required this.child});

  final String paneId;
  final ValueChanged<String> onWatch;
  final ValueChanged<String> onUnwatch;
  final Widget child;

  @override
  State<_Watching> createState() => _WatchingState();
}

class _WatchingState extends State<_Watching> {
  @override
  void initState() {
    super.initState();
    _watchAfterFrame();
  }

  /// Watching marks the pane as syncing, which the app hears; initState runs
  /// mid-frame.
  void _watchAfterFrame() {
    final paneId = widget.paneId;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && widget.paneId == paneId) widget.onWatch(paneId);
    });
  }

  @override
  void didUpdateWidget(_Watching old) {
    super.didUpdateWidget(old);
    if (old.paneId == widget.paneId) return;
    old.onUnwatch(old.paneId);
    _watchAfterFrame();
  }

  @override
  void dispose() {
    widget.onUnwatch(widget.paneId);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.child;
}

/// What a workspace's canvas asks of the host, bound to its channel.
final class _ChannelAsks implements CanvasAsks {
  const _ChannelAsks(this.controller, this.channel);

  final AppController controller;
  final String channel;

  @override
  String? addNote(String text, {List<Attachment> media = const [], BroughtIn? brought, String? fileInto}) =>
      controller.addNote(channel, text, media: media, brought: brought, fileInto: fileInto);

  @override
  String? editNote(String note, String text, {List<Media> keep = const [], List<Attachment> media = const []}) =>
      controller.editNote(channel, note, text, keep: keep, media: media);

  @override
  void noteAct(List<String> notes, NoteAct act, {List<CanvasNote> kept = const []}) =>
      controller.noteAct(channel, notes, act, kept: kept);

  @override
  void forgetNote(String note) => controller.forgetNote(note);

  @override
  void retryNote(String note, {String? text, List<Attachment> more = const [], Set<int> without = const {}}) =>
      controller.retryNote(note, text: text, more: more, without: without);

  @override
  String? think(ThinkKind kind, List<String> notes) => controller.think(channel, kind, notes);

  @override
  String? retryThought(String thought, ThinkKind kind, List<String> notes) =>
      controller.retryThought(channel, thought, kind, notes);

  @override
  void replyThought(String thought, String text) => controller.replyThought(channel, thought, text);

  @override
  void goalAct(String goal, GoalAct act) => controller.goalAct(channel, goal, act);

  @override
  void linkGoals(String a, String b, {bool unlink = false}) => controller.linkGoals(channel, a, b, unlink: unlink);

  @override
  void dismissRefusal(int request) => controller.dismissRefusal(request);
}
