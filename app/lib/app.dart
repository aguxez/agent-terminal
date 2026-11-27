/// The app: Home, the agent sheet, Terminal, Connect and Settings, wired to one
/// controller. Every screen is a plain widget so it can be screenshot-tested.
library;

import 'dart:async';
import 'dart:io';

import 'package:app_links/app_links.dart';
import 'package:at_native/at_native.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path_provider/path_provider.dart';

import 'app_controller.dart';
import 'design/layout.dart';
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
import 'pairing/saved_pairing.dart';
import 'pairing/pairing_service.dart';
import 'proto/messages.dart';
import 'screen_awake.dart';
import 'state/preview_cache.dart';
import 'screens/agent_menu.dart';
import 'screens/agent_sheet.dart';
import 'screens/channel.dart';
import 'screens/connect.dart';
import 'screens/goal_menu.dart';
import 'screens/home.dart';
import 'screens/home_menu.dart';
import 'screens/menu_parts.dart';
import 'screens/sessions_sheet.dart';
import 'screens/settings.dart';
import 'screens/surface.dart';
import 'screens/terminal.dart';
import 'screens/workspace_drawer.dart';
import 'screens/workspace_menu.dart';
import 'state/app_state.dart';
import 'state/derive.dart';
import 'state/settings.dart';
import 'voice/model_shelf.dart';
import 'voice/voice_engine.dart';
import 'voice/voice_input.dart';
import 'voice/voice_model.dart';
import 'voice/voice_native.dart';

class AgentTerminalApp extends StatefulWidget {
  const AgentTerminalApp({
    required this.native,
    required this.pairStore,
    required this.settingsStore,
    this.deviceName = 'Phone',
    this.screenLight,
    this.notificationKeys,
    this.pushTokens = const NoPushTokens(),
    this.pushNotes = const Stream.empty(),
    super.key,
  });

  final AtNative native;
  final PairStore pairStore;
  final SettingsStore settingsStore;
  final String deviceName;
  final NotificationKeyStore? notificationKeys;
  final PushTokenSource pushTokens;

  /// The sealed envelopes the push service hands over while the app is open.
  final Stream<String> pushNotes;

  /// Keeps the screen on; the platform's unless a test hands in its own.
  final ScreenLight? screenLight;

  @override
  State<AgentTerminalApp> createState() => _AgentTerminalAppState();
}

class _AgentTerminalAppState extends State<AgentTerminalApp> {
  late final AppController _controller = AppController(
    native: widget.native,
    pairStore: widget.pairStore,
    settingsStore: widget.settingsStore,
    deviceName: widget.deviceName,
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
      () async => Directory('${(await getApplicationCacheDirectory()).path}/media-previews'),
    ),
    notificationKeys: widget.notificationKeys,
    pushTokens: widget.pushTokens,
  );
  final _navigator = GlobalKey<NavigatorState>();

  /// Each raw view's text size while the app runs (decision BB), by session
  /// and pane, since pane ids repeat across herdr sessions.
  final _rawZooms = <String, TerminalZoom>{};
  bool _settingsOpen = false;
  final _appLinks = AppLinks();
  StreamSubscription<Uri>? _links;
  String? _incomingLink;
  late final AppLifecycleListener _lifecycle;
  final _pages = PageWatch();
  late final _awake = ScreenAwake(widget.screenLight ?? PlatformScreenLight());

  /// The shade: one plugin behind the poster and the OS's permission, and the
  /// one consumer every push receiver (FCM today, APNs later) hands a note to.
  final _plugin = FlutterLocalNotificationsPlugin();
  late final _poster = PluginPoster(plugin: _plugin, answerHandler: notifyActionMain);
  late final _notifications = AppNotifications(plugin: _plugin);
  late final _inbox = NotifyInbox(
    keys: widget.notificationKeys ?? SecureNotificationKeyStore(),
    poster: _poster,
    answerWhileLocked: () => _controller.settings.answerWhileLocked,
  );
  StreamSubscription<NotifyPayload>? _taps;
  StreamSubscription<String>? _pushes;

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
    _controller.addListener(_onChange);
    _pages.front.addListener(_syncAwake);
    _controller.boot();
    unawaited(_models.load());
    // uriLinkStream also replays the link that launched the app.
    _links = _appLinks.uriLinkStream.listen(_onLink);
    _lifecycle = AppLifecycleListener(onResume: _resumed);
    // Subscribed before the plugin is initialised: the launch tap is one of its
    // first events, and it is the one that opened this window.
    _taps = _poster.taps.listen(_openNotified);
    _pushes = widget.pushNotes.listen((envelope) => unawaited(_inbox.receive(envelope)));
    _notifications.addListener(_onChange);
    unawaited(_startNotifications());
  }

  /// The channels exist and the OS's answer is known before any note arrives.
  /// Nothing here asks for permission: the OS asks after a pairing.
  Future<void> _startNotifications() async {
    await _poster.init();
    await _poster.ensureChannels();
    await _notifications.refresh();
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

  /// A tapped notification opens Home on that agent's sheet (the design's
  /// `open=<pane id>`), whether the app was running or the tap launched it.
  void _openNotified(NotifyPayload tapped) => unawaited(_openNotifiedPane(tapped));

  Future<void> _openNotifiedPane(NotifyPayload tapped) async {
    final paneId = tapped.pane;
    // The note's host and session first: its pane id means nothing on another.
    if (!await _controller.showNoteOrigin(host: tapped.host, session: tapped.session)) return;
    bool here() =>
        (tapped.host == null || _controller.state.host == tapped.host) &&
        (tapped.session == null || _controller.state.session == tapped.session) &&
        _controller.state.connection == Connection.live;
    // A hold or a failed goal opens its channel at the task, as Next does.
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
      _openChannel(workspace, focusTask: tapped.task);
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
    await _openAgent(pane);
  }

  void _onLink(Uri uri) {
    if (uri.scheme != 'agentterminal' || uri.host != 'pair') return;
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
        autoLink: link,
        onBack: () => _navigator.currentState?.maybePop(),
        onPaired: _returnHome,
      ),
    );
  }

  void _onChange() {
    _syncAwake();
    if (mounted) setState(() {});
  }

  void _syncAwake() =>
      _awake.update(setting: _controller.settings.keepAwake, frontPage: _pages.front.value);

  @override
  void dispose() {
    _links?.cancel();
    _taps?.cancel();
    _pushes?.cancel();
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
    final state = _controller.state;
    return AtTheme(
      choice: _controller.settings.theme,
      builder: (context) => MaterialApp(
      title: 'Redil',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        useMaterial3: false,
        scaffoldBackgroundColor: AtColors.bg,
        fontFamily: AtFonts.sans,
        splashFactory: NoSplash.splashFactory,
        highlightColor: const Color(0x00000000),
      ),
      navigatorKey: _navigator,
      navigatorObservers: [_pages],
      home: SurfaceBeside(
        child: Builder(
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
                    autoLink: _incomingLink,
                  )
                : _settingsOpen
                ? _settingsScreen(onBack: () => setState(() => _settingsOpen = false))
                : HomeScreen(
                    key: ValueKey(_controller.pairing?.id),
                    state: state,
                    settings: _controller.settings,
                    onOpenAgent: _openAgent,
                    onOpenWorkspace: _openWorkspaceMenu,
                    onOpenDrawer: _openWorkspaceDrawer,
                    onAgentMenu: _openAgentMenu,
                    onHomeMenu: _openHomeMenu,
                    onSessions: _openSessions,
                    onHosts: _openHosts,
                    onNext: _openNext,
                    freshWorkspace: _freshWorkspace,
                    priority: _controller.priority,
                    voice: _controller.voice,
                    onSettings: () => setState(() => _settingsOpen = true),
                    channelSwipe: ChannelSwipe(
                      begin: _swipeIntoChannel,
                      open: (workspace) => _openChannel(workspace),
                      nudge: !_controller.settings.channelNudged,
                      onNudged: () => unawaited(_controller.setChannelNudged()),
                    ),
                    onRetry: _controller.retry,
                    onPairAgain: () {
                      _push(
                        ConnectScreen(
                          pair: _pair,
                          initial: ConnectState.lost,
                          lastHost: _controller.pairing?.host,
                          lastSession: _controller.pairing?.session,
                          onBack: () => _navigator.currentState?.maybePop(),
                          onPaired: _returnHome,
                        ),
                      );
                    },
                  ),
          ),
        ),
        ),
      ),
      ),
    );
  }

  /// Shown in place of Home, or [pushed] over a terminal (its voice note links here).
  Widget _settingsScreen({required VoidCallback onBack, bool pushed = false}) => SettingsScreen(
        pairing: _controller.pairing,
        connection: _controller.state.connection,
        settings: _controller.settings,
        buildInfo: widget.native.buildInfo(),
        onBack: onBack,
        onPairAgain: () {
          setState(() => _settingsOpen = false);
          _push(
            ConnectScreen(
              pair: _pair,
              initial: ConnectState.lost,
              fromSettings: true,
              lastHost: _controller.pairing?.host,
              lastSession: _controller.pairing?.session,
              onBack: () => _navigator.currentState?.maybePop(),
              onPaired: _returnHome,
            ),
          );
        },
        onForget: () async {
          setState(() => _settingsOpen = false);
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

  void _openSettingsOver() => _push(
        ListenableBuilder(
          listenable: _controller,
          builder: (_, _) => _settingsScreen(
            onBack: () => _navigator.currentState?.pop(),
            pushed: true,
          ),
        ),
      );

  Route<void> _push(Widget screen, {bool replace = false, bool fade = true, String? name}) {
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
      // After Next the new terminal turns its own page in (decision AI).
      transitionDuration: fade ? duration : Duration.zero,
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

  /// Channels with a screen in the stack: opening one again goes back to it,
  /// because a second screen's unwatch would stop the first one's log.
  final Set<String> _channelRoutes = {};

  Future<void> _openAgent(Pane pane) async {
    _controller.setOpenPane(pane.id);
    _controller.noteOpened(pane);
    await atSheet<void>(
      context: _navigator.currentContext!,
      backgroundColor: const Color(0x00000000),
      barrierColor: AtColors.scrim,
      isScrollControlled: true,
      sheetAnimationStyle: sheetMotion(_navigator.currentContext!),
      builder: (_) => ListenableBuilder(
        listenable: _controller,
        builder: (_, _) {
          final current = _controller.state.paneById(pane.id);
          if (current == null) return const SizedBox.shrink();
          return AgentSheet(
            state: _controller.state,
            pane: current,
            onAnswer: (answer) => _controller.answer(pane.id, answer),
            onOpenTerminal: () {
              Navigator.of(_navigator.currentContext!).pop();
              _openTerminal(current, since: isReady(pane));
            },
          );
        },
      ),
    );
    _controller.setOpenPane(null);
  }

  /// Tapping a workspace row: its agents and shells by name. A row's
  /// terminal opens once the drawer is gone.
  Future<void> _openWorkspaceDrawer(Workspace workspace) async {
    final context = _navigator.currentContext!;
    final terminal = await atSheet<Pane>(
      context: context,
      backgroundColor: const Color(0x00000000),
      barrierColor: AtColors.scrim,
      isScrollControlled: true,
      sheetAnimationStyle: sheetMotion(context),
      builder: (sheet) => ListenableBuilder(
        listenable: _controller,
        builder: (_, _) {
          final current = _controller.state.workspaceById(workspace.id);
          if (current == null) {
            // Closed while open, on the desk or from another phone.
            WidgetsBinding.instance.addPostFrameCallback((_) {
              if (sheet.mounted && (ModalRoute.of(sheet)?.isCurrent ?? false)) Navigator.of(sheet).pop();
            });
          }
          return WorkspaceDrawer(
            state: _controller.state,
            workspace: current ?? workspace,
            onOpenTerminal: (pane) => Navigator.of(sheet).pop(pane),
            onAgentMenu: _openAgentMenu,
            priority: isPriority(_controller.priority, current ?? workspace),
          );
        },
      ),
    );
    if (terminal == null || !mounted) return;
    final pane = _controller.state.paneById(terminal.id) ?? terminal;
    _controller.noteOpened(pane);
    _openTerminal(pane, since: isReady(pane));
  }

  /// Holding a workspace name: what the host can start there, and starting it.
  /// Held from the pane switcher of [from]'s terminal, the new agent's
  /// terminal takes that one's place.
  Future<void> _openWorkspaceMenu(Workspace workspace, {String? from}) async {
    _controller.clearStartNotes();
    _controller.clearWorkspaceClosure();
    _controller.clearWorktree();
    var channel = false;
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
            onChannel: shown.channel == null
                ? null
                : () {
                    channel = true;
                    Navigator.of(sheet).pop();
                  },
            onStart: (launcher) => _controller.startAgent(shown.id, launcher),
            startedPane: _controller.state.startedPane,
            onCreateWorktree: (branch, base, start) =>
                _controller.createWorktree(shown, branch, base: base, start: start),
            worktreeStart: _controller.settings.worktreeStart,
            onWorktreeStart: (kind) => unawaited(_controller.setWorktreeStart(kind)),
            priority: isPriority(_controller.priority, shown),
            onPriority: () => unawaited(_controller.togglePriority(shown)),
          );
        },
      ),
    );
    if (channel && mounted) {
      _openChannel(_controller.state.workspaceById(workspace.id) ?? workspace);
      return;
    }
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

  /// The workspace's channel (decision BG): its agents' log, the holds waiting
  /// on you, and zen's box. The host streams it only while it is open.
  ///
  /// [focusTask] is the hold Next opened on: the log brings that task's
  /// question into view instead of landing at the end.
  void _openChannel(Workspace workspace, {String? focusTask}) {
    final channel = _controller.state.channelOf(workspace.id);
    if (channel == null) return;
    final name = 'channel:${channel.id}';
    if (focusTask == null && _channelRoutes.contains(channel.id)) {
      _navigator.currentState?.popUntil((route) => route.settings.name == name || route.isFirst);
      return;
    }
    final route = _channelRoute(workspace, focusTask: focusTask);
    if (route != null) unawaited(_navigator.currentState?.push(route));
  }

  /// A swipe left on Home's row (decision BU): the channel comes in under the
  /// finger. A channel already on the stack is not brought in twice.
  SurfaceGesture? _swipeIntoChannel(Workspace workspace) {
    final navigator = _navigator.currentState;
    final channel = _controller.state.channelOf(workspace.id);
    if (navigator == null || channel == null || _channelRoutes.contains(channel.id)) return null;
    final route = _channelRoute(workspace);
    return route == null ? null : SurfacePeek.enter(navigator, route, onGone: () => _channelRoutes.remove(channel.id));
  }

  SurfaceRoute? _channelRoute(Workspace workspace, {String? focusTask}) {
    final channel = _controller.state.channelOf(workspace.id);
    if (channel == null) return null;
    final id = channel.id;
    final place = (host: _controller.state.host, session: _controller.state.session, channel: id);
    final context = _navigator.currentContext!;
    final size = MediaQuery.sizeOf(context);
    final docked = atDocksBeside(size.width, size.height);
    _channelRoutes.add(id);
    // One key for the page wherever it sits: the overlay that carries it in, then its route.
    final pageKey = GlobalKey();
    final screen = ListenableBuilder(
      listenable: _controller,
      builder: (_, _) => ChannelScreen(
        state: _controller.state,
        workspaceId: workspace.id,
        focusTask: focusTask,
        onBack: () => _navigator.currentState?.maybePop(),
        onOpenAgent: (pane) {
          final current = _controller.state.paneById(pane.id) ?? pane;
          _controller.noteOpened(current);
          _openTerminal(current, since: isReady(current));
        },
        onWatch: () => _controller.watchChannel(id),
        onUnwatch: () => _controller.unwatchChannel(id),
        onPost: (text, {thread, mentions = const [], media = const [], resume = false, terms, agrees}) => _controller
            .post(id, text, thread: thread, mentions: mentions, media: media, resume: resume, terms: terms, agrees: agrees),
        terms: _controller.settings.termsFor(id),
        onTerms: (choice) => unawaited(_controller.setGoalTerms(id, choice)),
        onResume: (task) => _controller.resumeHold(id, task),
        onRetryPost: _controller.retryPost,
        onRetry: _controller.retry,
        skipped: _controller.skipped,
        priority: _controller.priority,
        // The channel stays under the terminal Next opens, so Back comes here.
        onNext: (next) {
          final since = isReady(next);
          _controller.noteOpened(next);
          _openTerminal(next, since: since, turned: true);
        },
        voice: _controller.settings.dictation ? _voice : null,
        onVoiceSettings: _openSettingsOver,
        onWorkspaceMenu: _openWorkspaceMenu,
        onAgentMenu: _openAgentMenu,
        switcherActive: _controller.settings.switcherActive,
        onSwitcherActive: (on) => _controller.setSwitcherActive(on: on),
        readAt: (thread) => _controller.channelReadAt(place, thread: thread),
        onRead: (thread, at) => unawaited(_controller.markChannelRead(place, thread: thread, at: at)),
        onReadOlder: () => _controller.readOlder(id),
        onRetryOlder: () => _controller.retryOlder(id),
        onGoalMenu: (goal) => _openGoalMenu(id, goal),
        onSettings: () => _openChannelSettings(workspace.id),
      ),
    );
    final route = SurfaceRoute(
      settings: RouteSettings(name: 'channel:$id'),
      docked: docked,
      width: docked ? atPaneWidth(size.width) : size.width,
      still: MediaQuery.disableAnimationsOf(context),
      // No Scaffold here, so lift the screen above the keyboard ourselves.
      page: (context) => KeyedSubtree(
        key: pageKey,
        child: Material(
          color: AtColors.bg,
          child: Padding(padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom), child: screen),
        ),
      ),
    );
    unawaited(route.popped.then((_) => _channelRoutes.remove(id)));
    return route;
  }

  /// The channel head's control (decision BU): the settings sheet over the
  /// channel, which closes back to it.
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

  /// Holding an agent icon: its options, for now only Terminate.
  Future<void> _openAgentMenu(Pane pane) async {
    _controller.clearTermination();
    final state = _controller.state;
    final agent = pane.agent;
    if (agent == null) return;
    final name = '${agent.harness.name} ${agentNumbers(state)[pane.id] ?? '01'}';
    final path = panePath(state, pane);
    await atSheet<void>(
      context: _navigator.currentContext!,
      backgroundColor: const Color(0x00000000),
      barrierColor: AtColors.scrim,
      isScrollControlled: true,
      sheetAnimationStyle: sheetMotion(_navigator.currentContext!),
      builder: (_) => ListenableBuilder(
        listenable: _controller,
        builder: (_, _) => AgentMenu(
          state: _controller.state,
          // once terminated the pane leaves the fleet; the menu keeps the one it opened on
          pane: _controller.state.paneById(pane.id) ?? pane,
          name: name,
          path: path,
          onTerminate: () => _controller.terminate(pane.id, name),
        ),
      ),
    );
    if (_controller.state.termination is! TerminateSent) _controller.clearTermination();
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
    var replace = false;
    if (from != null && _controller.watches(from)) {
      replace = true;
      _controller.unwatch(from);
      _controller.noteOpened(pane);
    }
    _openTerminal(
      pane,
      since: isReady(pane),
      replace: replace,
      startedIn: path == null ? null : shortFolder(path),
    );
  }

  /// Next on Home (decision AG): the first agent waiting's terminal at once,
  /// never its sheet — unless what waits on you is a task on hold, which lives
  /// in its channel (decision BG).
  void _openNext(Pane pane) {
    final current = _controller.state.paneById(pane.id) ?? pane;
    final since = isReady(current);
    _controller.noteOpened(current);
    switch (nextTarget(_controller.state, current)) {
      case NextChannel(:final workspace):
        _openChannel(workspace, focusTask: current.member?.hold);
      case NextTerminal():
        _openTerminal(current, since: since);
    }
  }

  void _openTerminal(Pane pane, {required bool since, bool replace = false, String? startedIn, bool turned = false}) {
    final agent = pane.agent;
    final view = agent == null
        ? TerminalView.raw
        : _controller.settings.terminalView;
    _controller.watch(pane.id);
    _push(
      ListenableBuilder(
        listenable: _controller,
        builder: (_, _) => TerminalScreen(
          state: _controller.state,
          paneId: pane.id,
          native: widget.native,
          initialView: view,
          turned: turned,
          skipped: _controller.skipped,
          priority: _controller.priority,
          switcherActive: _controller.settings.switcherActive,
          onSwitcherActive: (on) => _controller.setSwitcherActive(on: on),
          sinceLeft: since,
          hasRawPath: _controller.hasRawPath,
          openRaw: _controller.openRaw,
          zoomFor: (id) => _rawZooms.putIfAbsent('${_controller.state.session}/$id', TerminalZoom.new),
          onSend: (text) => _controller.sendPrompt(pane.id, text),
          onSendMedia: (text, media) => _controller.sendMedia(pane.id, text, media),
          onResend: (prompt) => _controller.resendPrompt(pane.id, prompt),
          onAnswer: (answer) => _controller.answer(pane.id, answer),
          onStop: () => _controller.stop(pane.id),
          onBack: () {
            _controller.unwatch(pane.id);
            _navigator.currentState?.maybePop();
          },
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
            _controller.unwatch(pane.id);
            // The copy the switcher handed over, before noteOpened marks it seen.
            final since = isReady(next);
            _controller.noteOpened(next);
            _openTerminal(next, since: since, replace: true);
          },
          onNext: (next) {
            _controller.skip(pane.id);
            _controller.unwatch(pane.id);
            final since = isReady(next);
            _controller.noteOpened(next);
            _openTerminal(next, since: since, replace: true, turned: true);
          },
          onWorkspaceMenu: (workspace) => _openWorkspaceMenu(workspace, from: pane.id),
          onAgentMenu: _openAgentMenu,
          startedIn: startedIn,
          voice: _controller.settings.dictation ? _voice : null,
          onVoiceSettings: _openSettingsOver,
        ),
      ),
      replace: replace,
      fade: !turned,
      name: terminalRoute,
    );
  }
}

/// Kept for the pair-again flow: the screen needs only the outcome kinds.
typedef PairFn = Future<PairOutcome> Function(String link);
