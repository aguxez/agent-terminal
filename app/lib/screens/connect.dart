/// Pair from the viewfinder, a deep link, or a pasted link.
library;

import 'dart:async';

import 'package:app_settings/app_settings.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:mobile_scanner/mobile_scanner.dart';
import 'package:material_ui/material_ui.dart';

import '../design/style.dart';
import '../design/tokens.dart';
import '../pairing/pairing_service.dart';
import '../ssh/ssh_key_store.dart';
import '../ssh/ssh_policy.dart';
import 'connect_ssh.dart';

enum ConnectState { scan, pairing, expired, unreachable, notcode, lost }

enum ConnectTransport { osewa, ssh }

class ConnectScreen extends StatefulWidget {
  const ConnectScreen({
    required this.pair,
    required this.initial,
    this.initialTransport = ConnectTransport.osewa,
    this.sshKeys,
    this.probeSsh,
    this.onSaveManualSsh,
    this.lastHost,
    this.lastSession,
    this.fromSettings = false,
    this.onBack,
    this.onPaired,
    this.autoLink,
    super.key,
  });

  final Future<PairOutcome> Function(String link) pair;

  /// A pairing link the system handed to the app (the camera opened it); paired at once.
  final String? autoLink;
  final ConnectState initial;
  final ConnectTransport initialTransport;
  final SshKeyStore? sshKeys;
  final SshProbeFn? probeSsh;
  final SaveManualSshFn? onSaveManualSsh;
  final String? lastHost;
  final String? lastSession;

  /// Pair again was reached from Settings, so Back returns there.
  final bool fromSettings;
  final VoidCallback? onBack;
  final VoidCallback? onPaired;

  @override
  State<ConnectScreen> createState() => _ConnectScreenState();
}

class _ConnectScreenState extends State<ConnectScreen> with WidgetsBindingObserver {
  late ConnectState _view = widget.initial;
  late ConnectTransport _transport = widget.initialTransport;
  bool _manualSsh = false;
  final _link = TextEditingController();
  bool _busy = false;
  late final _camera = !kIsWeb &&
          (defaultTargetPlatform == TargetPlatform.android ||
              defaultTargetPlatform == TargetPlatform.iOS)
      ? MobileScannerController(autoStart: false, formats: const [BarcodeFormat.qrCode])
      : null;
  bool _front = false;
  bool _openingSettings = false;
  Future<void> _cameraUpdate = Future.value();
  final _scanGap = Stopwatch();
  String? _lastScan;

  @override
  void initState() {
    super.initState();
    if (_camera != null) WidgetsBinding.instance.addObserver(this);
    final link = widget.autoLink;
    if (link != null) {
      _link.text = link;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) unawaited(_submit());
      });
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _front = ModalRoute.isCurrentOf(context) ?? true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _syncCamera();
    });
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final retry = state == AppLifecycleState.resumed && _openingSettings;
    if (retry) _openingSettings = false;
    _syncCamera(retry: retry);
  }

  void _syncCamera({bool retry = false}) {
    final camera = _camera;
    if (camera == null) return;
    _cameraUpdate = _cameraUpdate.then((_) async {
      if (!mounted) return;
      final lifecycle = WidgetsBinding.instance.lifecycleState;
      if (!_front || _view == ConnectState.pairing || _manualSsh ||
          (lifecycle != null && lifecycle != AppLifecycleState.resumed)) {
        await camera.stop();
      } else if (!camera.value.isRunning && (camera.value.error == null || retry)) {
        await camera.start();
      }
    });
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    final camera = _camera;
    if (camera != null) unawaited(camera.dispose());
    _link.dispose();
    super.dispose();
  }

  Future<void> _allowCamera() async {
    _openingSettings = true;
    await AppSettings.openAppSettings();
  }

  void _onScan(BarcodeCapture capture) {
    if (!mounted || !_front || _camera?.value.isRunning != true ||
        _view == ConnectState.pairing) {
      return;
    }
    for (final barcode in capture.barcodes) {
      final link = barcode.rawValue?.trim();
      if (link == null || link.isEmpty) continue;
      final repeated = link == _lastScan &&
          _scanGap.elapsed < const Duration(seconds: 1);
      _lastScan = link;
      _scanGap
        ..reset()
        ..start();
      // A code still in view after a failure must not keep submitting itself.
      if (repeated) return;
      unawaited(_pair(link));
      return;
    }
  }

  Future<void> _submit() => _pair(_link.text.trim());

  Future<void> _pair(String link) async {
    if (link.isEmpty || _busy) return;
    setState(() {
      _busy = true;
      _view = ConnectState.pairing;
    });
    _syncCamera();
    final outcome = await widget.pair(link);
    if (!mounted) return;
    // A pushed Connect (pair again, or a link while paired) leaves once Home has the new host.
    final onPaired = widget.onPaired ?? widget.onBack;
    if (outcome is PairSucceeded && onPaired != null) {
      onPaired();
      return;
    }
    if (outcome is PairFailed && _lastScan == link) _scanGap.reset();
    setState(() {
      _busy = false;
      _view = switch (outcome) {
        PairSucceeded() => ConnectState.pairing,
        PairFailed(:final kind) => switch (kind) {
          PairProblemKind.expired => ConnectState.expired,
          PairProblemKind.refused => ConnectState.expired,
          PairProblemKind.notACode ||
          PairProblemKind.badPayload => ConnectState.notcode,
          PairProblemKind.unreachable => ConnectState.unreachable,
        },
      };
    });
    _syncCamera();
  }

  @override
  Widget build(BuildContext context) {
    final camera = _camera;
    return camera == null
        ? _content()
        : ValueListenableBuilder(
            valueListenable: camera,
            builder: (context, state, _) => _content(camera: state),
          );
  }

  Widget _content({MobileScannerState? camera}) {
    final cameraOff = _view != ConnectState.pairing && camera?.error != null;
    if (_manualSsh && widget.sshKeys != null && widget.onSaveManualSsh != null) {
      return ColoredBox(
        color: AtColors.bg,
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: AtSizes.colMax),
            child: SafeArea(
              child: SingleChildScrollView(
                child: ManualSshPanel(
                  sshKeys: widget.sshKeys!,
                  probe: widget.probeSsh ?? defaultSshProbe,
                  onBackToQr: () {
                    setState(() => _manualSsh = false);
                    _syncCamera();
                  },
                  onSave: ({
                    required String sshHost,
                    required int sshPort,
                    required String sshUser,
                    required String session,
                    required int gatewayPort,
                    required String hostKeyFingerprint,
                    String? hostKeyType,
                    SshKexPolicy kexPolicy = SshKexPolicy.postQuantumOnly,
                  }) async {
                    await widget.onSaveManualSsh!(
                      sshHost: sshHost,
                      sshPort: sshPort,
                      sshUser: sshUser,
                      session: session,
                      gatewayPort: gatewayPort,
                      hostKeyFingerprint: hostKeyFingerprint,
                      hostKeyType: hostKeyType,
                      kexPolicy: kexPolicy,
                    );
                    if (!mounted) return;
                    final onPaired = widget.onPaired ?? widget.onBack;
                    onPaired?.call();
                  },
                ),
              ),
            ),
          ),
        ),
      );
    }
    return ColoredBox(
      color: AtColors.bg,
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: AtSizes.colMax),
          child: SafeArea(
            child: SingleChildScrollView(
              child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              _head(cameraOff: cameraOff),
              if (_view != ConnectState.pairing)
                Padding(
                  padding: const EdgeInsets.fromLTRB(
                    AtSpace.edgeSheet,
                    0,
                    AtSpace.edgeSheet,
                    16,
                  ),
                  child: AtSegmented<ConnectTransport>(
                    options: const [
                      (
                        value: ConnectTransport.osewa,
                        text: 'Osewa',
                        label: 'Pair with Osewa',
                        enabled: true,
                      ),
                      (
                        value: ConnectTransport.ssh,
                        text: 'SSH',
                        label: 'Pair with SSH',
                        enabled: true,
                      ),
                    ],
                    value: _transport,
                    onChanged: (next) => setState(() => _transport = next),
                  ),
                ),
              if (cameraOff)
                const _Note(
                  head: '// camera is off',
                  body: 'Only used to scan the pairing code.',
                )
              else
                ?_note(),
              _viewfinder(camera),
              _how(),
              _pasteField(),
              if (_transport == ConnectTransport.ssh &&
                  _view != ConnectState.pairing &&
                  widget.sshKeys != null &&
                  widget.onSaveManualSsh != null)
                Padding(
                  padding: const EdgeInsets.fromLTRB(
                    AtSpace.edgeSheet,
                    0,
                    AtSpace.edgeSheet,
                    20,
                  ),
                  child: Center(
                    child: Pressable(
                      onTap: () {
                        setState(() => _manualSsh = true);
                        _syncCamera();
                      },
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 12,
                          vertical: 10,
                        ),
                        child: Text(
                          'Enter SSH details manually',
                          style: AtText.mono.copyWith(
                            fontSize: 11.5,
                            color: AtColors.ink2,
                            decoration: TextDecoration.underline,
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              if (cameraOff)
                Padding(
                  padding: const EdgeInsets.fromLTRB(
                    AtSpace.edgeSheet, 0, AtSpace.edgeSheet, 24,
                  ),
                  child: AtButton(
                    label: 'Allow camera',
                    look: ButtonLook.ghost,
                    onPressed: _allowCamera,
                  ),
                ),
              if (_view != ConnectState.pairing && widget.onBack != null)
                Padding(
                  padding: const EdgeInsets.fromLTRB(
                    AtSpace.edgeSheet,
                    0,
                    AtSpace.edgeSheet,
                    24,
                  ),
                  child: AtButton(
                    label: 'Back',
                    look: ButtonLook.ghost,
                    onPressed: widget.onBack,
                  ),
                ),
              ],
            ),
          ),
        ),
        ),
      ),
    );
  }

  Widget _head({required bool cameraOff}) {
    final lost = _view == ConnectState.lost;
    final pairing = _view == ConnectState.pairing;
    final title = lost
        ? 'Pair again'
        : pairing
        ? 'Pairing'
        : 'Pair with your machine';
    final lead = lost
        ? widget.fromSettings
              ? 'Scan a new code.'
              : "Can't reach ${widget.lastHost ?? 'your machine'}. Scan a new code."
        : pairing || cameraOff
        ? ''
        : _camera != null
        ? 'Point the camera at the code your machine shows.'
        : "Scan your machine's code with the camera app.";
    return Padding(
      padding: const EdgeInsets.fromLTRB(
        AtSpace.edgeSheet,
        32,
        AtSpace.edgeSheet,
        20,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (lost)
            Lbl(widget.fromSettings ? '// settings' : '// lost host')
          else
            Row(
              children: [
                const AppMark(),
                const SizedBox(width: 8),
                Lbl('redil', color: AtColors.accText),
              ],
            ),
          const SizedBox(height: 12),
          Text(title, style: AtText.display),
          if (lead.isNotEmpty) ...[
            const SizedBox(height: 12),
            Text(lead, style: AtText.bodySoft),
          ],
          if (lost && widget.lastHost != null) ...[
            const SizedBox(height: 12),
            Lbl(
              widget.fromSettings
                  ? '// paired · ${widget.lastHost} [ ${widget.lastSession} ]'
                  : '// last seen · ${widget.lastHost} [ ${widget.lastSession} ]',
              maxLines: null,
            ),
          ],
        ],
      ),
    );
  }

  Widget? _note() => switch (_view) {
    ConnectState.expired => const _Note(
      head: '// code expired',
      body: 'Run the command again.',
    ),
    ConnectState.unreachable => const _Note(
      head: "// can't reach the host",
      body: "The host didn't answer. Check your network.",
    ),
    ConnectState.notcode => const _Note(
      head: '// not a pairing code',
      body: 'Use the link the command prints.',
    ),
    _ => null,
  };

  Widget _viewfinder(MobileScannerState? camera) {
    final pairing = _view == ConnectState.pairing;
    // connect.html bounds the viewfinder to `--vf: min(100%, 300px)`, centered.
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: AtSpace.edgeSheet),
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 300),
          child: AspectRatio(
            aspectRatio: 1,
            child: Stack(
          children: [
            Positioned.fill(
              child: ColoredBox(
                color: AtColors.tile,
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    border: Border.all(color: AtColors.line),
                  ),
                  child: Center(
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 48),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          if (pairing) ...[
                            const _Pulse(child: StatusDot(hollow: true, ringWidth: 2)),
                            const SizedBox(height: 12),
                          ],
                          if (!pairing && camera?.error != null)
                            SvgPicture.string(
                              '<svg viewBox="0 0 24 24" fill="none" stroke="#000" stroke-width="1.5">'
                              '<path d="M3 7h3l2-3h8l2 3h3v12H3z"/><circle cx="12" cy="13" r="3.5"/>'
                              '<path d="M2 2l20 20"/></svg>',
                              width: 28,
                              height: 28,
                              colorFilter: ColorFilter.mode(AtColors.ink, BlendMode.srcIn),
                              semanticsLabel: 'Camera off',
                            )
                          else
                            Text(
                              pairing
                                  ? '// pairing'
                                  : _transport == ConnectTransport.ssh
                                      ? '// looking for an SSH code'
                                      : '// looking for a code',
                              textAlign: TextAlign.center,
                              style: AtText.label.copyWith(
                                color: pairing ? AtColors.ink : AtColors.mu,
                              ),
                            ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
            if (_camera case final controller?)
              Positioned.fill(
                child: Offstage(
                  offstage: pairing || camera?.isRunning != true,
                  child: MobileScanner(
                    controller: controller,
                    onDetect: _onScan,
                    placeholderBuilder: (_) => const SizedBox.shrink(),
                    errorBuilder: (_, _) => const SizedBox.shrink(),
                  ),
                ),
              ),
            for (final corner in _corners)
              Positioned(
                top: corner.$1 ? 16 : null,
                bottom: corner.$1 ? null : 16,
                left: corner.$2 ? 16 : null,
                right: corner.$2 ? null : 16,
                child: CustomPaint(
                  size: const Size(28, 28),
                  painter: _CornerMark(corner.$1, corner.$2),
                ),
              ),
          ],
        ),
          ),
        ),
      ),
    );
  }

  static const _corners = [
    (true, true),
    (true, false),
    (false, true),
    (false, false),
  ];

  Widget _how() {
    final command = _transport == ConnectTransport.ssh ? 'redil pair --ssh' : 'redil pair';
    return Padding(
      padding: const EdgeInsets.fromLTRB(
        AtSpace.edgeSheet,
        24,
        AtSpace.edgeSheet,
        8,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Lbl('// on your machine'),
          const SizedBox(height: 8),
          Text(
            _transport == ConnectTransport.ssh
                ? "Pins the host key and enrolls this phone's Ed25519 key over mlkem768x25519."
                : 'Run it in the herdr session you want.',
            style: AtText.small.copyWith(color: AtColors.ink2),
          ),
          const SizedBox(height: 8),
          Container(
            decoration: BoxDecoration(
              color: AtColors.tile,
              border: Border.all(color: AtColors.line),
            ),
            child: Row(
              children: [
                Expanded(
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 10,
                    ),
                    child: Text(command, style: AtText.mono),
                  ),
                ),
                Pressable(
                  onTap: () => Clipboard.setData(
                    ClipboardData(text: command),
                  ),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 14,
                      vertical: 12,
                    ),
                    child: Lbl('copy', color: AtColors.ink),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _pasteField() => Padding(
    padding: const EdgeInsets.fromLTRB(
      AtSpace.edgeSheet,
      16,
      AtSpace.edgeSheet,
      24,
    ),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const Lbl('// or paste the link'),
        const SizedBox(height: 8),
        Container(
          constraints: const BoxConstraints(minHeight: 44),
          decoration: BoxDecoration(
            color: AtColors.tile,
            border: Border.all(color: AtColors.line),
          ),
          padding: const EdgeInsets.symmetric(horizontal: 12),
          alignment: Alignment.centerLeft,
          child: TextField(
            controller: _link,
            enabled: !_busy,
            onSubmitted: (_) => _submit(),
            keyboardType: TextInputType.url,
            textInputAction: TextInputAction.go,
            style: AtText.mono.copyWith(fontSize: 16),
            cursorColor: AtColors.ink,
            cursorWidth: 1.5,
            cursorRadius: Radius.zero,
            autocorrect: false,
            enableSuggestions: false,
            decoration: InputDecoration.collapsed(
              hintText: 'redil://pair?d=…',
              hintStyle: AtText.mono.copyWith(fontSize: 16, color: AtColors.mu),
            ),
          ),
        ),
        const SizedBox(height: AtSpace.space2),
        AtButton(
          label: 'Pair',
          look: ButtonLook.ghost,
          onPressed: _busy ? null : _submit,
        ),
      ],
    ),
  );
}

class _Note extends StatelessWidget {
  const _Note({required this.head, required this.body});

  final String head;
  final String body;

  @override
  Widget build(BuildContext context) => Container(
    margin: const EdgeInsets.fromLTRB(
      AtSpace.edgeSheet,
      0,
      AtSpace.edgeSheet,
      16,
    ),
    padding: const EdgeInsets.all(12),
    decoration: BoxDecoration(
      color: AtColors.paper,
      border: Border.all(color: AtColors.ink),
    ),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Lbl(head, color: AtColors.ink, letterSpacing: 0.21),
        const SizedBox(height: 4),
        Text(body, style: AtText.small.copyWith(color: AtColors.ink2)),
      ],
    ),
  );
}

class _CornerMark extends CustomPainter {
  _CornerMark(this.top, this.left);

  final bool top;
  final bool left;

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = AtColors.ink
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2;
    final path = Path();
    if (top && left) {
      path
        ..moveTo(0, size.height)
        ..lineTo(0, 0)
        ..lineTo(size.width, 0);
    } else if (top) {
      path
        ..moveTo(0, 0)
        ..lineTo(size.width, 0)
        ..lineTo(size.width, size.height);
    } else if (left) {
      path
        ..moveTo(0, 0)
        ..lineTo(0, size.height)
        ..lineTo(size.width, size.height);
    } else {
      path
        ..moveTo(size.width, 0)
        ..lineTo(size.width, size.height)
        ..lineTo(0, size.height);
    }
    canvas.drawPath(path, paint);
  }

  @override
  bool shouldRepaint(_CornerMark old) => old.top != top || old.left != left;
}

/// Pairing in flight: the screen's only motion, a slow breath that stops
/// when the system asks for less motion.
class _Pulse extends StatefulWidget {
  const _Pulse({required this.child});

  final Widget child;

  @override
  State<_Pulse> createState() => _PulseState();
}

class _PulseState extends State<_Pulse> with SingleTickerProviderStateMixin {
  late final _breath = AnimationController(vsync: this, duration: const Duration(milliseconds: 1400));
  late final _opacity = _breath.drive(
    Tween<double>(begin: 1, end: 0.35).chain(CurveTween(curve: Curves.easeInOut)),
  );

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (MediaQuery.disableAnimationsOf(context)) {
      _breath.value = 0;
    } else if (!_breath.isAnimating) {
      _breath.repeat(reverse: true);
    }
  }

  @override
  void dispose() {
    _breath.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => FadeTransition(opacity: _opacity, child: widget.child);
}
