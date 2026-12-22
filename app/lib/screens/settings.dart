/// Settings: the paired machine, the labels toggle, which view Terminal opens
/// in, keep screen on, which notifications reach this phone, voice input and its model, and
/// what osewa build the app is running.
library;

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../design/pane.dart';
import '../design/focus_ring.dart';
import '../design/style.dart';
import '../design/tokens.dart';
import '../notify/actions.dart';
import '../notify/permission.dart';
import '../pairing/saved_pairing.dart';
import '../proto/messages.dart';
import '../ssh/ssh_key.dart';
import '../ssh/ssh_key_store.dart';
import '../ssh/ssh_policy.dart';
import '../state/app_state.dart';
import '../state/settings.dart';
import '../voice/model_shelf.dart';
import '../voice/voice_capture.dart';
import '../voice/voice_model.dart';

class SettingsScreen extends StatefulWidget {
  const SettingsScreen({
    required this.pairing,
    required this.connection,
    required this.settings,
    required this.buildInfo,
    required this.onBack,
    required this.onPairAgain,
    required this.onForget,
    required this.onLabels,
    required this.onTerminalView,
    required this.onTheme,
    required this.onKeepAwake,
    required this.onNotifyKind,
    required this.onAnswerWhileLocked,
    this.onDictation,
    this.models,
    this.notification = const AllowedNotifications(),
    this.captures,
    this.onCaptureArmed,
    this.onCaptureRaw,
    this.onCaptureUpload,
    this.sshKeys,
    super.key,
  });

  final SavedPairing? pairing;
  final Connection connection;
  final Settings settings;
  final String buildInfo;
  final VoidCallback onBack;
  final VoidCallback onPairAgain;
  final VoidCallback onForget;
  final ValueChanged<bool> onLabels;
  final ValueChanged<TerminalView> onTerminalView;

  /// Appearance (decision BZ): System, Light or Dark.
  final ValueChanged<ThemeChoice> onTheme;
  final ValueChanged<bool> onKeepAwake;
  final void Function(NotifyKind kind, bool on) onNotifyKind;
  final ValueChanged<bool> onAnswerWhileLocked;

  /// Voice input on or off; without it Settings has no `// voice`.
  final ValueChanged<bool>? onDictation;

  /// The transcription models on the phone, listed under the switch.
  final ModelShelf? models;

  /// The OS's notification permission; blocked folds `// notifications` to one row.
  final NotificationPermission notification;

  /// Recorded voice sessions still on the phone; without it Settings has no
  /// `// diagnostics`.
  final ValueListenable<CaptureStatus>? captures;
  final ValueChanged<bool>? onCaptureArmed;
  final ValueChanged<bool>? onCaptureRaw;
  final VoidCallback? onCaptureUpload;

  /// Device Ed25519 SSH keypair store; shown under `// ssh key` for SSH hosts.
  final SshKeyStore? sshKeys;

  @override
  State<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends State<SettingsScreen> {
  SshKeyPair? _sshKey;
  bool _copiedSshKey = false;

  @override
  void initState() {
    super.initState();
    if (widget.pairing?.transport == HostTransport.ssh && widget.sshKeys != null) {
      unawaited(_loadSshKey());
    }
  }

  @override
  void didUpdateWidget(SettingsScreen old) {
    super.didUpdateWidget(old);
    if (widget.pairing?.transport == HostTransport.ssh &&
        widget.sshKeys != null &&
        _sshKey == null) {
      unawaited(_loadSshKey());
    }
  }

  Future<void> _loadSshKey() async {
    final keys = widget.sshKeys;
    if (keys == null) return;
    final pair = await keys.getOrCreate();
    if (mounted) setState(() => _sshKey = pair);
  }

  Future<void> _copySshKey() async {
    final pub = _sshKey?.publicKeyOpenSsh;
    if (pub == null) return;
    await Clipboard.setData(ClipboardData(text: pub));
    if (!mounted) return;
    setState(() => _copiedSshKey = true);
    Future<void>.delayed(const Duration(seconds: 2), () {
      if (mounted) setState(() => _copiedSshKey = false);
    });
  }

  Future<void> _confirmRotateSshKey() async {
    final keys = widget.sshKeys;
    if (keys == null) return;
    final rotate = await atSheet<bool>(
      context: context,
      backgroundColor: const Color(0x00000000),
      barrierColor: AtColors.scrim,
      isScrollControlled: true,
      sheetAnimationStyle: sheetMotion(context),
      builder: (sheet) => _RotateKeySheet(
        onCancel: () => Navigator.of(sheet).pop(false),
        onConfirm: () => Navigator.of(sheet).pop(true),
      ),
    );
    if (rotate == true && mounted) {
      final fresh = await keys.rotate();
      if (mounted) setState(() => _sshKey = fresh);
    }
  }

  /// A sheet like every other one: it slides, the scrim and a drag down cancel.
  Future<void> _confirmForget(String host) async {
    final forget = await atSheet<bool>(
      context: context,
      backgroundColor: const Color(0x00000000),
      barrierColor: AtColors.scrim,
      isScrollControlled: true,
      sheetAnimationStyle: sheetMotion(context),
      builder: (sheet) => _ForgetSheet(
        host: host,
        onCancel: () => Navigator.of(sheet).pop(false),
        onConfirm: () => Navigator.of(sheet).pop(true),
      ),
    );
    if (forget == true && mounted) widget.onForget();
  }

  @override
  Widget build(BuildContext context) {
    final pairing = widget.pairing;
    final reachable = widget.connection == Connection.live;
    // Shown in place of Home, Settings is the root route, so the system's
    // Back would leave the app; it goes through onBack like the ← does.
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) widget.onBack();
      },
      child: ColoredBox(
        color: AtColors.bg,
        child: SafeArea(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              SizedBox(
                height: 44,
                child: Row(
                  children: [
                    SizedBox(
                      width: 44,
                      height: 44,
                      child: Pressable(
                        onTap: widget.onBack,
                        child: const Center(child: Glyph(GlyphShape.back, size: 20)),
                      ),
                    ),
                  ],
                ),
              ),
              Expanded(
                child: SingleChildScrollView(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Padding(
                        padding: const EdgeInsets.fromLTRB(AtSpace.edgeSheet, 4, AtSpace.edgeSheet, 24),
                        child: Text('Settings', style: AtText.display),
                      ),
                      _section(
                        label: '// machine',
                        children: [
                          if (pairing == null)
                            Padding(
                              padding: const EdgeInsets.symmetric(vertical: 16),
                              child: Text('Not paired.', style: AtText.bodySoft),
                            )
                          else ...[
                            Padding(
                              padding: const EdgeInsets.symmetric(vertical: 16),
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    '// ${pairing.host} [ ${pairing.session} ]',
                                    style: AtText.mono.copyWith(color: AtColors.accText),
                                  ),
                                  const SizedBox(height: 12),
                                  Row(
                                    children: [
                                      reachable
                                          ? Container(
                                              width: AtSizes.dot,
                                              height: AtSizes.dot,
                                              decoration: BoxDecoration(
                                                color: AtColors.ink,
                                                shape: BoxShape.circle,
                                              ),
                                            )
                                          : const StatusDot(hollow: true),
                                      const SizedBox(width: 8),
                                      Text(
                                        reachable ? 'CONNECTED' : 'NOT REACHABLE',
                                        style: AtText.label.copyWith(
                                          color: AtColors.ink,
                                          letterSpacing: 0.21,
                                        ),
                                      ),
                                    ],
                                  ),
                                  const SizedBox(height: 8),
                                  if (pairing.transport == HostTransport.ssh && pairing.ssh != null) ...[
                                    Text(
                                      'SSH · ${pairing.ssh!.sshUser}@${pairing.ssh!.sshHost}:${pairing.ssh!.sshPort}\n'
                                      '${pairing.ssh!.kexPolicy == SshKexPolicy.postQuantumOnly ? 'mlkem768x25519' : 'x25519'} · '
                                      '${_shortFingerprint(pairing.ssh!.hostKeyFingerprint)}',
                                      style: AtText.mono.copyWith(fontSize: 11.5, color: AtColors.ink2),
                                    ),
                                    const SizedBox(height: 8),
                                  ],
                                  Lbl(_pairedWhen(pairing.pairedAt)),
                                ],
                              ),
                            ),
                            ButtonPair(
                              first: AtButton(
                                label: 'Pair again',
                                look: ButtonLook.ghost,
                                onPressed: widget.onPairAgain,
                              ),
                              second: AtButton(
                                label: 'Forget this machine',
                                look: ButtonLook.ghost,
                                onPressed: () => _confirmForget(pairing.host),
                              ),
                            ),
                            const SizedBox(height: 16),
                          ],
                        ],
                      ),
                      if (pairing?.transport == HostTransport.ssh && widget.sshKeys != null)
                        _section(
                          label: '// ssh key',
                          children: [
                            _row(
                              name: 'Device key · Ed25519',
                              help: _sshKey?.fingerprint ?? 'Loading…',
                              control: _RowAction(
                                label: _copiedSshKey ? 'Copied' : 'Copy pubkey',
                                onTap: _sshKey == null ? null : _copySshKey,
                              ),
                            ),
                            _row(
                              name: 'Rotate key',
                              help: "Replaces this phone's keypair.",
                              control: _RowAction(
                                label: 'Rotate',
                                onTap: _confirmRotateSshKey,
                              ),
                            ),
                          ],
                        ),
                      _section(
                        label: '// display',
                        children: [
                          _row(
                            name: 'Appearance',
                            wide: true,
                            control: AtSegmented<ThemeChoice>(
                              options: [
                                for (final theme in ThemeChoice.values)
                                  (value: theme, text: theme.name, label: 'Appearance ${theme.name}', enabled: true),
                              ],
                              value: widget.settings.theme,
                              onChanged: widget.onTheme,
                            ),
                          ),
                          _row(
                            name: 'Labels',
                            help: 'Names under agent icons.',
                            control: AtSwitch(
                              label: 'Labels',
                              value: widget.settings.labelsOn,
                              onChanged: widget.onLabels,
                            ),
                          ),
                          _row(
                            name: 'Terminal opens in',
                            help: 'Shells always open raw.',
                            control: AtSegmented<TerminalView>(
                              options: [
                                for (final view in TerminalView.values)
                                  (value: view, text: view.name, label: 'Open terminal in ${view.name}', enabled: true),
                              ],
                              value: widget.settings.terminalView,
                              onChanged: widget.onTerminalView,
                            ),
                          ),
                          _row(
                            name: 'Keep screen on',
                            help: 'While a terminal is open.',
                            control: AtSwitch(
                              label: 'Keep screen on',
                              value: widget.settings.keepAwake,
                              onChanged: widget.onKeepAwake,
                            ),
                          ),
                        ],
                      ),
                      _section(
                        label: '// notifications',
                        children: widget.notification.status == NotificationPermissionStatus.blocked
                            ? [
                                _row(
                                  name: 'Off for this app',
                                  help: "Blocked in the phone's settings.",
                                  control: _MonoButton(
                                    label: 'Open settings',
                                    semantics: "Open the phone's notification settings for Redil",
                                    onPressed: () => unawaited(widget.notification.openSettings()),
                                  ),
                                ),
                              ]
                            : [
                                for (final kind in settingsKindOrder) _kindRow(kind),
                                _row(
                                  name: 'Answer while locked',
                                  help: 'Passwords always open the app.',
                                  control: AtSwitch(
                                    label: 'Answer while locked',
                                    value: widget.settings.answerWhileLocked,
                                    onChanged: widget.onAnswerWhileLocked,
                                  ),
                                ),
                              ],
                      ),
                      if (widget.onDictation case final onDictation?)
                        _section(
                          label: '// voice',
                          children: [
                            _row(
                              name: 'Voice input',
                              help: 'Swipe left on the message box for the mic.',
                              control: AtSwitch(
                                label: 'Voice input',
                                value: widget.settings.dictation,
                                onChanged: onDictation,
                              ),
                              // with voice on, `// model` reads as part of the same block
                              rule: !widget.settings.dictation || widget.models == null,
                            ),
                            if (widget.models case final models?)
                              AnimatedSize(
                                duration: MediaQuery.disableAnimationsOf(context)
                                    ? Duration.zero
                                    : widget.settings.dictation
                                    ? AtMotion.tEnter
                                    : AtMotion.tClose,
                                curve: widget.settings.dictation ? AtMotion.easeOut : AtMotion.easeInOut,
                                alignment: Alignment.topCenter,
                                child: widget.settings.dictation
                                    ? _VoiceModels(shelf: models)
                                    : const SizedBox(width: double.infinity),
                              ),
                          ],
                        ),
                      if (widget.captures case final captures?)
                        _section(
                          label: '// diagnostics',
                          children: [
                            _row(
                              name: 'Record voice sessions',
                              help: 'Voice goes to the recording host, not your fleet.',
                              control: AtSwitch(
                                label: 'Record voice sessions',
                                value: widget.settings.captureArmed,
                                onChanged: widget.onCaptureArmed ?? (_) {},
                              ),
                            ),
                            _row(
                              name: 'Unprocessed twin',
                              help: 'Also record the raw mic.',
                              control: AtSwitch(
                                label: 'Unprocessed twin',
                                value: widget.settings.captureRaw,
                                onChanged: widget.onCaptureRaw ?? (_) {},
                              ),
                            ),
                            FocusRing(onActivate: widget.onCaptureUpload, child: GestureDetector(
                              behavior: HitTestBehavior.opaque,
                              onTap: widget.onCaptureUpload,
                              child: Padding(
                                padding: const EdgeInsets.symmetric(vertical: 16),
                                child: ValueListenableBuilder<CaptureStatus>(
                                  valueListenable: captures,
                                  builder: (context, status, _) => Text(status.line, style: AtText.monoSmall),
                                ),
                              ),
                            )),
                          ],
                        ),
                      _section(
                        label: '// osewa',
                        children: [
                          Padding(
                            padding: const EdgeInsets.symmetric(vertical: 16),
                            child: Text(widget.buildInfo, style: AtText.monoSmall),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  static String _pairedWhen(DateTime at) {
    final days = DateTime.now().difference(at).inDays;
    if (days <= 0) return 'paired today';
    return 'paired $days ${days == 1 ? 'day' : 'days'} ago';
  }

  Widget _section({required String label, required List<Widget> children}) => Padding(
        padding: const EdgeInsets.fromLTRB(AtSpace.edgeSheet, 0, AtSpace.edgeSheet, 32),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Container(
              padding: const EdgeInsets.only(bottom: 8),
              decoration: BoxDecoration(
                border: Border(bottom: BorderSide(color: AtColors.line)),
              ),
              child: Lbl(label),
            ),
            ...children,
          ],
        ),
      );

  /// [wide] is a control that large text pushes past a narrow row: it then
  /// stands under its name.
  Widget _row({
    required String name,
    String? help,
    required Widget control,
    bool rule = true,
    bool wide = false,
  }) {
    final words = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(name, style: AtText.ui),
        if (help != null && help.isNotEmpty) ...[
          const SizedBox(height: 4),
          Text(help, style: AtText.small.copyWith(color: AtColors.mu)),
        ],
      ],
    );
    return Container(
      constraints: const BoxConstraints(minHeight: 64),
      padding: const EdgeInsets.symmetric(vertical: 12),
      decoration: BoxDecoration(
        border: rule ? Border(bottom: BorderSide(color: AtColors.line)) : null,
      ),
      child: LayoutBuilder(
        builder: (context, box) => wide && box.maxWidth < MediaQuery.textScalerOf(context).scale(220)
            ? Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  words,
                  const SizedBox(height: AtSpace.space2),
                  FittedBox(fit: BoxFit.scaleDown, alignment: Alignment.centerLeft, child: control),
                ],
              )
            : Row(children: [Expanded(child: words), const SizedBox(width: 16), control]),
      ),
    );
  }

  /// One kind's row: the channel's name, and what its switch does.
  Widget _kindRow(NotifyKind kind) {
    final copy = settingsCopyFor(kind);
    return _row(
      name: copy.name,
      help: copy.help,
      control: AtSwitch(
        label: copy.name,
        value: widget.settings.notifyKinds.contains(kind),
        onChanged: (on) => widget.onNotifyKind(kind, on),
      ),
    );
  }
}

/// `.mbtn`: one mono word in a hairline box, 44px tall, as Open Design draws
/// the small row actions.
class _MonoButton extends StatelessWidget {
  const _MonoButton({required this.label, required this.semantics, required this.onPressed});

  final String label;
  final String semantics;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) => Semantics(
        button: true,
        label: semantics,
        onTap: onPressed,
        excludeSemantics: true,
        child: Pressable(
          onTap: onPressed,
          child: Container(
            constraints: const BoxConstraints(minWidth: AtSizes.hit, minHeight: AtSizes.hit),
            alignment: Alignment.center,
            padding: const EdgeInsets.symmetric(horizontal: 14),
            decoration: BoxDecoration(border: Border.all(color: AtColors.line)),
            child: Text(label, style: AtText.mono),
          ),
        ),
      );
}

/// `// model`: the downloadable transcription models, one lean row each.
class _VoiceModels extends StatelessWidget {
  const _VoiceModels({required this.shelf});

  final ModelShelf shelf;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: shelf,
        builder: (context, _) => Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Container(
              padding: const EdgeInsets.only(top: 4, bottom: 8),
              decoration: BoxDecoration(
                border: Border(bottom: BorderSide(color: AtColors.line)),
              ),
              child: const Lbl('// model'),
            ),
            for (final model in shelf.models)
              ModelRow(
                model: model,
                state: shelf.stateOf(model),
                onDownload: () => unawaited(shelf.download(model)),
                onCancel: () => shelf.cancel(model),
                onRemove: () => unawaited(shelf.remove(model)),
              ),
          ],
        ),
      );
}

/// One model: its name and one mono line on the left, one action on the
/// right, and while it downloads a 2px ink line filling under the row. A tap
/// on the name swaps the line for the details, in place; nothing moves.
class ModelRow extends StatefulWidget {
  const ModelRow({
    required this.model,
    required this.state,
    required this.onDownload,
    required this.onCancel,
    required this.onRemove,
    super.key,
  });

  final VoiceModel model;
  final ModelState state;
  final VoidCallback onDownload;
  final VoidCallback onCancel;
  final VoidCallback onRemove;

  @override
  State<ModelRow> createState() => _ModelRowState();
}

class _ModelRowState extends State<ModelRow> with SingleTickerProviderStateMixin {
  bool _details = false;

  /// Remove asks twice: the first tap arms it for a few seconds.
  Timer? _armed;

  /// A download just finished: the full line holds, fades, then the row
  /// settles into ready and the check scales in.
  Timer? _finishing;
  late final _check = AnimationController(vsync: this, duration: AtMotion.tEnter, value: 1);
  late final _checkIn = CurvedAnimation(parent: _check, curve: AtMotion.easeOut);
  late final _checkScale = Tween(begin: 0.94, end: 1.0).animate(_checkIn);

  static const _armFor = Duration(seconds: 3);
  static const _hold = Duration(milliseconds: 380);

  @override
  void didUpdateWidget(ModelRow old) {
    super.didUpdateWidget(old);
    if (old.state is ModelDownloading && widget.state is ModelReady && !MediaQuery.disableAnimationsOf(context)) {
      _check.value = 0;
      _finishing?.cancel();
      _finishing = Timer(_hold, () {
        if (!mounted) return;
        setState(() => _finishing = null);
        unawaited(_check.forward());
      });
    }
    if (widget.state is! ModelReady) _disarm();
  }

  @override
  void dispose() {
    _armed?.cancel();
    _finishing?.cancel();
    _checkIn.dispose();
    _check.dispose();
    super.dispose();
  }

  void _disarm() {
    _armed?.cancel();
    _armed = null;
  }

  void _remove() {
    if (_armed == null) {
      setState(() => _armed = Timer(_armFor, () {
            if (mounted) setState(() => _armed = null);
          }));
      return;
    }
    setState(_disarm);
    widget.onRemove();
  }

  static String _mb(int bytes) => '${(bytes / 1e6).round()} MB';

  @override
  Widget build(BuildContext context) {
    final model = widget.model;
    final finishing = _finishing != null;
    // While it finishes, the row still reads as the full download.
    final state = finishing ? ModelDownloading(model.bytes, model.bytes) : widget.state;
    final (line, strong) = switch (state) {
      ModelAbsent() => (_mb(model.bytes), false),
      ModelDownloading(:final received, :final progress) =>
        ('${(progress * 100).floor()}% · ${(received / 1e6).round()} of ${_mb(model.bytes)}', false),
      ModelStopped(:final progress) => ('stopped at ${(progress * 100).floor()}%', true),
      ModelReady() => (_mb(model.bytes), true),
    };
    final armed = _armed != null;
    final (action, onAction, actionLabel) = switch (state) {
      ModelAbsent() => ('Download', widget.onDownload, 'Download ${model.name}'),
      ModelDownloading() =>
        ('Cancel', finishing ? null : widget.onCancel, 'Cancel the ${model.name} download'),
      ModelStopped() => ('Retry', widget.onDownload, 'Retry the ${model.name} download'),
      ModelReady() => armed
          ? ('Remove?', _remove, 'Tap again to remove ${model.name}')
          : ('Remove', _remove, 'Remove ${model.name} from this phone'),
    };
    final progress = switch (state) {
      ModelDownloading(:final progress) || ModelStopped(:final progress) => progress,
      _ => null,
    };
    return Stack(
      children: [
        Container(
          constraints: const BoxConstraints(minHeight: 64),
          padding: const EdgeInsets.symmetric(vertical: 10),
          decoration: BoxDecoration(
            border: Border(bottom: BorderSide(color: AtColors.line)),
          ),
          child: Row(
            children: [
              Expanded(
                child: Semantics(
                  button: true,
                  toggled: _details,
                  label: '${model.name}, ${_details ? 'hide' : 'show'} details',
                  value: _details ? model.detail : line,
                  onTap: () => setState(() => _details = !_details),
                  excludeSemantics: true,
                  // A quiet control: no press scale, so nothing on the row moves.
                  child: FocusRing(onActivate: () => setState(() => _details = !_details), child: GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTap: () => setState(() => _details = !_details),
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(minHeight: AtSizes.hit),
                      child: Column(
                        mainAxisAlignment: MainAxisAlignment.center,
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            children: [
                              Text(model.name, style: AtText.ui),
                              if (state is ModelReady) ...[
                                const SizedBox(width: 8),
                                FadeTransition(
                                  opacity: _checkIn,
                                  child: ScaleTransition(
                                    scale: _checkScale,
                                    child: const Glyph(GlyphShape.check, size: 16),
                                  ),
                                ),
                              ],
                            ],
                          ),
                          const SizedBox(height: 4),
                          Text(
                            _details ? model.detail : line,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: AtText.mono.copyWith(
                              color: strong && !_details ? AtColors.ink : AtColors.mu,
                              fontFeatures: const [FontFeature.tabularFigures()],
                            ),
                          ),
                        ],
                      ),
                    ),
                  )),
                ),
              ),
              const SizedBox(width: 16),
              Semantics(
                button: true,
                label: actionLabel,
                onTap: onAction,
                excludeSemantics: true,
                child: Pressable(
                  onTap: onAction,
                  child: AnimatedContainer(
                    duration: MediaQuery.disableAnimationsOf(context) ? Duration.zero : AtMotion.tFade,
                    curve: Curves.ease,
                    constraints: const BoxConstraints(minWidth: AtSizes.hit, minHeight: AtSizes.hit),
                    alignment: Alignment.center,
                    padding: const EdgeInsets.symmetric(horizontal: 14),
                    decoration: BoxDecoration(
                      color: armed ? AtColors.ink : AtColors.ink.withValues(alpha: 0),
                      border: Border.all(color: armed ? AtColors.ink : AtColors.line),
                    ),
                    child: Text(
                      action,
                      style: AtText.mono.copyWith(color: armed ? AtColors.paper : AtColors.ink),
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
        if (progress != null)
          Positioned(
            left: 0,
            right: 0,
            bottom: 0,
            height: 2,
            child: Semantics(
              label: '${model.name} download',
              value: '${(progress * 100).floor()}%',
              child: AnimatedOpacity(
                opacity: finishing ? 0 : 1,
                duration: MediaQuery.disableAnimationsOf(context) ? Duration.zero : AtMotion.tExit,
                curve: AtMotion.easeOut,
                child: _ProgressLine(progress: progress, stopped: state is ModelStopped),
              ),
            ),
          ),
      ],
    );
  }
}

/// The 2px line under a downloading row: ink filling a hairline, left to right.
class _ProgressLine extends StatelessWidget {
  const _ProgressLine({required this.progress, required this.stopped});

  final double progress;
  final bool stopped;

  @override
  Widget build(BuildContext context) => ColoredBox(
        color: AtColors.line,
        child: TweenAnimationBuilder<double>(
          tween: Tween(end: progress.clamp(0.0, 1.0)),
          duration: MediaQuery.disableAnimationsOf(context) ? Duration.zero : AtMotion.tFlip,
          builder: (context, value, fill) => Transform(
            alignment: Alignment.centerLeft,
            transform: Matrix4.diagonal3Values(value, 1, 1),
            child: fill,
          ),
          child: ColoredBox(color: stopped ? AtColors.mu : AtColors.ink, child: const SizedBox.expand()),
        ),
      );
}

class _ForgetSheet extends StatelessWidget {
  const _ForgetSheet({required this.host, required this.onCancel, required this.onConfirm});

  final String host;
  final VoidCallback onCancel;
  final VoidCallback onConfirm;

  @override
  Widget build(BuildContext context) => SheetSurface(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text('Forget $host?', style: AtText.display),
            const SizedBox(height: 12),
            Text(
              'Nothing changes on $host.',
              style: AtText.bodySoft,
            ),
            const SizedBox(height: AtSpace.space5),
            Row(
              children: [
                Expanded(
                  child: AtButton(label: 'Cancel', look: ButtonLook.ghost, onPressed: onCancel),
                ),
                const SizedBox(width: AtSpace.space2),
                Expanded(
                  child: AtButton(label: 'Forget', look: ButtonLook.ink, onPressed: onConfirm),
                ),
              ],
            ),
          ],
        ),
      );
}

String _shortFingerprint(String fingerprint) {
  if (fingerprint.length <= 22) return fingerprint;
  return '${fingerprint.substring(0, 14)}…${fingerprint.substring(fingerprint.length - 4)}';
}

class _RowAction extends StatelessWidget {
  const _RowAction({required this.label, required this.onTap});

  final String label;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) => Pressable(
        onTap: onTap,
        child: Container(
          constraints: const BoxConstraints(minWidth: 44, minHeight: 44),
          padding: const EdgeInsets.symmetric(horizontal: 14),
          alignment: Alignment.center,
          decoration: BoxDecoration(
            border: Border.all(color: AtColors.line),
          ),
          child: Text(
            label,
            style: AtText.mono.copyWith(
              color: onTap == null ? AtColors.dim : AtColors.ink,
            ),
          ),
        ),
      );
}

class _RotateKeySheet extends StatelessWidget {
  const _RotateKeySheet({required this.onCancel, required this.onConfirm});

  final VoidCallback onCancel;
  final VoidCallback onConfirm;

  @override
  Widget build(BuildContext context) => SheetSurface(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text('Rotate SSH key?', style: AtText.display),
            const SizedBox(height: 12),
            Text(
              'Re-run redil pair --ssh or add the new public key to ~/.ssh/authorized_keys before reconnecting.',
              style: AtText.bodySoft,
            ),
            const SizedBox(height: AtSpace.space5),
            Row(
              children: [
                Expanded(
                  child: AtButton(label: 'Cancel', look: ButtonLook.ghost, onPressed: onCancel),
                ),
                const SizedBox(width: AtSpace.space2),
                Expanded(
                  child: AtButton(label: 'Rotate', look: ButtonLook.ink, onPressed: onConfirm),
                ),
              ],
            ),
          ],
        ),
      );
}
