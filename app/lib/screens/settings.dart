/// Settings: the paired machine, the labels toggle, which view Terminal opens
/// in, and what osewa build the app is running.
library;

import 'package:flutter/widgets.dart';

import '../design/style.dart';
import '../design/tokens.dart';
import '../pairing/saved_pairing.dart';
import '../state/app_state.dart';
import '../state/settings.dart';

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

  @override
  State<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends State<SettingsScreen> {
  bool _confirming = false;

  @override
  Widget build(BuildContext context) {
    final pairing = widget.pairing;
    final reachable = widget.connection == Connection.live;
    return ColoredBox(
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
                                  onPressed: () => setState(() => _confirming = true),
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
                          control: _Switch(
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
            if (_confirming && pairing != null)
              _ForgetSheet(
                host: pairing.host,
                onCancel: () => setState(() => _confirming = false),
                onConfirm: () {
                  setState(() => _confirming = false);
                  widget.onForget();
                },
              ),
          ],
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

  Widget _row({required String name, required String help, required Widget control}) => Container(
        constraints: const BoxConstraints(minHeight: 64),
        padding: const EdgeInsets.symmetric(vertical: 12),
        decoration: const BoxDecoration(
          border: Border(bottom: BorderSide(color: AtColors.line)),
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

class _Switch extends StatelessWidget {
  const _Switch({required this.value, required this.onChanged});

  final bool value;
  final ValueChanged<bool> onChanged;

  @override
  Widget build(BuildContext context) => SizedBox(
        width: 52,
        height: 44,
        child: Pressable(
          onTap: () => onChanged(!value),
          child: Center(
            child: AnimatedContainer(
              duration: const Duration(milliseconds: 200),
              curve: Curves.easeInOut,
              width: 48,
              height: 28,
              decoration: BoxDecoration(
                color: value ? AtColors.acc : AtColors.tile,
                border: value ? null : Border.all(color: AtColors.line),
              ),
              child: AnimatedAlign(
                duration: const Duration(milliseconds: 200),
                curve: AtMotion.easeOut,
                alignment: value ? Alignment.centerRight : Alignment.centerLeft,
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 4),
                  child: SizedBox(
                    width: 20,
                    height: 20,
                    child: ColoredBox(
                      color: value ? AtColors.accInk : AtColors.mu,
                    ),
                  ),
                ),
              ),
            ),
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
  Widget build(BuildContext context) => Stack(
        children: [
          const Positioned.fill(child: ColoredBox(color: AtColors.scrim)),
          Align(
            alignment: Alignment.bottomCenter,
            child: SheetSurface(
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
            ),
          ),
        ],
      );
}
