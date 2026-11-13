/// Pair: one scan, or a pasted link while there is no camera in this build.
library;

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../design/style.dart';
import '../design/tokens.dart';
import '../pairing/pairing_service.dart';

enum ConnectState { scan, pairing, expired, unreachable, notcode, lost }

class ConnectScreen extends StatefulWidget {
  const ConnectScreen({
    required this.pair,
    required this.initial,
    this.lastHost,
    this.lastSession,
    this.fromSettings = false,
    this.onBack,
    this.autoLink,
    super.key,
  });

  final Future<PairOutcome> Function(String link) pair;

  /// A pairing link the system handed to the app (the camera opened it); paired at once.
  final String? autoLink;
  final ConnectState initial;
  final String? lastHost;
  final String? lastSession;

  /// Pair again was reached from Settings, so Back returns there.
  final bool fromSettings;
  final VoidCallback? onBack;

  @override
  State<ConnectScreen> createState() => _ConnectScreenState();
}

class _ConnectScreenState extends State<ConnectScreen> {
  late ConnectState _view = widget.initial;
  final _link = TextEditingController();
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    final link = widget.autoLink;
    if (link != null) {
      _link.text = link;
      WidgetsBinding.instance.addPostFrameCallback((_) => _submit());
    }
  }

  @override
  void dispose() {
    _link.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    final link = _link.text.trim();
    if (link.isEmpty || _busy) return;
    setState(() {
      _busy = true;
      _view = ConnectState.pairing;
    });
    final outcome = await widget.pair(link);
    if (!mounted) return;
    // A pushed Connect (pair again, or a link while paired) leaves once Home has the new host.
    if (outcome is PairSucceeded && widget.onBack != null) {
      widget.onBack!();
      return;
    }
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
  }

  @override
  Widget build(BuildContext context) {
    return ColoredBox(
      color: AtColors.bg,
      child: SafeArea(
        child: SingleChildScrollView(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              _head(),
              ?_note(),
              _viewfinder(),
              _how(),
              _pasteField(),
              if (_view == ConnectState.lost && widget.onBack != null)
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
    );
  }

  Widget _head() {
    final lost = _view == ConnectState.lost;
    final pairing = _view == ConnectState.pairing;
    final title = lost
        ? 'Pair again'
        : pairing
        ? 'Pairing'
        : 'Pair with your machine';
    final lead = lost
        ? widget.fromSettings
              ? 'Scan a fresh code from ${widget.lastHost ?? 'your machine'}, or from another machine.'
              : 'The app cannot reach ${widget.lastHost ?? 'your machine'}. Scan a fresh code from it.'
        : pairing
        ? ''
        : 'Scan the code your machine shows with your phone\'s camera app.';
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
          Row(
            children: [
              Container(
                width: 24,
                height: 24,
                alignment: Alignment.center,
                color: AtColors.acc,
                child: Text(
                  '//',
                  style: AtText.label.copyWith(
                    color: AtColors.accInk,
                    fontWeight: FontWeight.w500,
                    fontSize: 10.5,
                  ),
                ),
              ),
              const SizedBox(width: 8),
              if (lost)
                Lbl(
                  widget.fromSettings ? '// settings' : '// lost host',
                  color: AtColors.accText,
                )
              else
                Lbl('agent terminal', color: AtColors.accText),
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
            ),
          ],
        ],
      ),
    );
  }

  Widget? _note() => switch (_view) {
    ConnectState.expired => const _Note(
      head: '// code expired',
      body: 'Codes last 2 min. Run the command again.',
    ),
    ConnectState.unreachable => const _Note(
      head: "// can't reach the host",
      body: "The code is fine, but the host didn't answer. Check this phone's network, then pair again.",
    ),
    ConnectState.notcode => const _Note(
      head: '// not a pairing code',
      body: "That link isn't from Agent Terminal. Use the one the command prints.",
    ),
    _ => null,
  };

  Widget _viewfinder() {
    final pairing = _view == ConnectState.pairing;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: AtSpace.edgeSheet),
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
                            const _Pulse(child: StatusDot(hollow: true)),
                            const SizedBox(height: 12),
                          ],
                          Text(
                            pairing ? '// pairing' : '// looking for a code',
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
    );
  }

  static const _corners = [
    (true, true),
    (true, false),
    (false, true),
    (false, false),
  ];

  Widget _how() => Padding(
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
          'Run this in the herdr session you want on the phone. The code works once.',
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
                  child: Text('agent-terminal-host pair', style: AtText.mono),
                ),
              ),
              Pressable(
                onTap: () => Clipboard.setData(
                  const ClipboardData(text: 'agent-terminal-host pair'),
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
            textInputAction: TextInputAction.go,
            style: AtText.mono.copyWith(fontSize: 16),
            cursorColor: AtColors.ink,
            cursorWidth: 1.5,
            cursorRadius: Radius.zero,
            autocorrect: false,
            enableSuggestions: false,
            decoration: InputDecoration.collapsed(
              hintText: 'agentterminal://pair?d=…',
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
