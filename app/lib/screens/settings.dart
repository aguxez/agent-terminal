/// Settings: the paired machine, the labels toggle, which view Terminal opens
/// in, keep screen on, voice input and its model, and what osewa build the app is running.
library;

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:material_ui/material_ui.dart' show showModalBottomSheet;

import '../design/style.dart';
import '../design/tokens.dart';
import '../pairing/saved_pairing.dart';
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
    required this.onKeepAwake,
    this.onDictation,
    this.models,
    this.captures,
    this.onCaptureArmed,
    this.onCaptureRaw,
    this.onCaptureUpload,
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
  final ValueChanged<bool> onKeepAwake;

  /// Voice input on or off; without it Settings has no `// voice`.
  final ValueChanged<bool>? onDictation;

  /// The transcription models on the phone, listed under the switch.
  final ModelShelf? models;

  /// Recorded voice sessions still on the phone; without it Settings has no
  /// `// diagnostics`.
  final ValueListenable<CaptureStatus>? captures;
  final ValueChanged<bool>? onCaptureArmed;
  final ValueChanged<bool>? onCaptureRaw;
  final VoidCallback? onCaptureUpload;

  @override
  State<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends State<SettingsScreen> {
  /// A sheet like every other one: it slides, the scrim and a drag down cancel.
  Future<void> _confirmForget(String host) async {
    final forget = await showModalBottomSheet<bool>(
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
                                              decoration: const BoxDecoration(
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
                                  Lbl(_pairedWhen(pairing.pairedAt)),
                                ],
                              ),
                            ),
                            Row(
                              children: [
                                Expanded(
                                  child: AtButton(
                                    label: 'Pair again',
                                    look: ButtonLook.ghost,
                                    onPressed: widget.onPairAgain,
                                  ),
                                ),
                                const SizedBox(width: AtSpace.space2),
                                Expanded(
                                  child: AtButton(
                                    label: 'Forget this machine',
                                    look: ButtonLook.ghost,
                                    onPressed: () => _confirmForget(pairing.host),
                                  ),
                                ),
                              ],
                            ),
                            const SizedBox(height: 16),
                          ],
                        ],
                      ),
                      _section(
                        label: '// display',
                        children: [
                          _row(
                            name: 'Labels',
                            help: 'Names under agent icons on Home.',
                            control: AtSwitch(
                              label: 'Labels',
                              value: widget.settings.labelsOn,
                              onChanged: widget.onLabels,
                            ),
                          ),
                          _row(
                            name: 'Terminal opens in',
                            help: 'Shells always open raw.',
                            control: _Segmented(
                              value: widget.settings.terminalView,
                              onChanged: widget.onTerminalView,
                            ),
                          ),
                          _row(
                            name: 'Keep screen on',
                            help: 'While a terminal is open, zen or raw.',
                            control: AtSwitch(
                              label: 'Keep screen on',
                              value: widget.settings.keepAwake,
                              onChanged: widget.onKeepAwake,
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
                              help: 'A mic in the tray beside Enter. Swipe left on the message box to reach it.',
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
                                duration: MediaQuery.disableAnimationsOf(context) ? Duration.zero : AtMotion.tEnter,
                                curve: AtMotion.easeOut,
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
                              help: 'While on, voice talks to the recording host, not your fleet. Each session uploads when voice goes off.',
                              control: AtSwitch(
                                label: 'Record voice sessions',
                                value: widget.settings.captureArmed,
                                onChanged: widget.onCaptureArmed ?? (_) {},
                              ),
                            ),
                            _row(
                              name: 'Unprocessed twin',
                              help: 'Also record the mic without call processing, if the phone opens both.',
                              control: AtSwitch(
                                label: 'Unprocessed twin',
                                value: widget.settings.captureRaw,
                                onChanged: widget.onCaptureRaw ?? (_) {},
                              ),
                            ),
                            GestureDetector(
                              behavior: HitTestBehavior.opaque,
                              onTap: widget.onCaptureUpload,
                              child: Padding(
                                padding: const EdgeInsets.symmetric(vertical: 16),
                                child: ValueListenableBuilder<CaptureStatus>(
                                  valueListenable: captures,
                                  builder: (context, status, _) => Text(status.line, style: AtText.monoSmall),
                                ),
                              ),
                            ),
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
              decoration: const BoxDecoration(
                border: Border(bottom: BorderSide(color: AtColors.line)),
              ),
              child: Lbl(label),
            ),
            ...children,
          ],
        ),
      );

  Widget _row({
    required String name,
    required String help,
    required Widget control,
    bool rule = true,
  }) =>
      Container(
        constraints: const BoxConstraints(minHeight: 64),
        padding: const EdgeInsets.symmetric(vertical: 12),
        decoration: BoxDecoration(
          border: rule ? const Border(bottom: BorderSide(color: AtColors.line)) : null,
        ),
        child: Row(
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(name, style: AtText.ui),
                  const SizedBox(height: 4),
                  Text(help, style: AtText.small.copyWith(color: AtColors.mu)),
                ],
              ),
            ),
            const SizedBox(width: 16),
            control,
          ],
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
              decoration: const BoxDecoration(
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
  late final _checkScale = Tween(begin: 0.6, end: 1.0).animate(_checkIn);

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
          decoration: const BoxDecoration(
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
                  excludeSemantics: true,
                  // A quiet control: no press scale, so nothing on the row moves.
                  child: GestureDetector(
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
                  ),
                ),
              ),
              const SizedBox(width: 16),
              Semantics(
                button: true,
                label: actionLabel,
                excludeSemantics: true,
                child: Pressable(
                  onTap: onAction,
                  child: AnimatedContainer(
                    duration: AtMotion.tFade,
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
                duration: AtMotion.tExit,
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
          duration: MediaQuery.disableAnimationsOf(context)
              ? Duration.zero
              : const Duration(milliseconds: 240),
          builder: (context, value, _) => FractionallySizedBox(
            alignment: Alignment.centerLeft,
            widthFactor: value,
            child: ColoredBox(color: stopped ? AtColors.mu : AtColors.ink),
          ),
        ),
      );
}

class _Segmented extends StatelessWidget {
  const _Segmented({required this.value, required this.onChanged});

  final TerminalView value;
  final ValueChanged<TerminalView> onChanged;

  @override
  Widget build(BuildContext context) => Container(
        decoration: BoxDecoration(border: Border.all(color: AtColors.line)),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            for (final view in TerminalView.values)
              Pressable(
                onTap: () => onChanged(view),
                child: Container(
                  constraints: const BoxConstraints(minWidth: 56, minHeight: 44),
                  alignment: Alignment.center,
                  color: view == value ? AtColors.ink : null,
                  padding: const EdgeInsets.symmetric(horizontal: 12),
                  child: Text(
                    view.name,
                    style: AtText.mono.copyWith(
                      color: view == value ? AtColors.paper : AtColors.ink,
                    ),
                  ),
                ),
              ),
          ],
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
              'This phone drops the pairing and returns to setup. Nothing changes on $host.',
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
