/// Manual SSH setup form and TOFU host-key confirmation sheet for [ConnectScreen].
library;

import 'dart:async';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../design/pane.dart';
import '../design/style.dart';
import '../design/tokens.dart';
import '../ssh/ssh_key.dart';
import '../ssh/ssh_key_store.dart';
import '../ssh/ssh_link.dart';
import '../ssh/ssh_policy.dart';

typedef SshProbeFn = Future<SshProbeOutcome> Function({
  required String sshHost,
  required int sshPort,
  required String sshUser,
  required String privateKeyPem,
  String? pinnedFingerprint,
  String? pinnedKeyType,
  SshKexPolicy kexPolicy,
});

typedef SaveManualSshFn = Future<void> Function({
  required String sshHost,
  required int sshPort,
  required String sshUser,
  required String session,
  required int gatewayPort,
  required String hostKeyFingerprint,
  String? hostKeyType,
  SshKexPolicy kexPolicy,
});

Future<SshProbeOutcome> defaultSshProbe({
  required String sshHost,
  required int sshPort,
  required String sshUser,
  required String privateKeyPem,
  String? pinnedFingerprint,
  String? pinnedKeyType,
  SshKexPolicy kexPolicy = SshKexPolicy.postQuantumOnly,
}) =>
    probeSshHost(
      sshHost: sshHost,
      sshPort: sshPort,
      sshUser: sshUser,
      privateKeyPem: privateKeyPem,
      pinnedFingerprint: pinnedFingerprint,
      pinnedKeyType: pinnedKeyType,
      kexPolicy: kexPolicy,
    );

class ManualSshPanel extends StatefulWidget {
  const ManualSshPanel({
    required this.sshKeys,
    required this.onBackToQr,
    required this.onSave,
    this.probe = defaultSshProbe,
    super.key,
  });

  final SshKeyStore sshKeys;
  final VoidCallback onBackToQr;
  final SaveManualSshFn onSave;
  final SshProbeFn probe;

  @override
  State<ManualSshPanel> createState() => _ManualSshPanelState();
}

class _ManualSshPanelState extends State<ManualSshPanel> {
  final _host = TextEditingController();
  final _port = TextEditingController(text: '22');
  final _user = TextEditingController();
  final _session = TextEditingController(text: 'default');
  final _gatewayPort = TextEditingController(text: '7461');

  SshKeyPair? _key;
  bool _advanced = false;
  bool _busy = false;
  bool _copied = false;
  String? _errHead;
  String? _errBody;
  String? _errFingerprint;
  bool _offerClassicalFallback = false;

  @override
  void initState() {
    super.initState();
    unawaited(_loadKey());
  }

  Future<void> _loadKey() async {
    final key = await widget.sshKeys.getOrCreate();
    if (mounted) setState(() => _key = key);
  }

  @override
  void dispose() {
    _host.dispose();
    _port.dispose();
    _user.dispose();
    _session.dispose();
    _gatewayPort.dispose();
    super.dispose();
  }

  Future<void> _copyKey() async {
    final pub = _key?.publicKeyOpenSsh;
    if (pub == null) return;
    await Clipboard.setData(ClipboardData(text: pub));
    if (!mounted) return;
    setState(() => _copied = true);
    Future<void>.delayed(const Duration(seconds: 2), () {
      if (mounted) setState(() => _copied = false);
    });
  }

  Future<void> _connect({
    SshKexPolicy policy = SshKexPolicy.postQuantumOnly,
    String? trustedFingerprint,
    String? trustedKeyType,
  }) async {
    if (_busy) return;
    final sshHost = _host.text.trim();
    final sshUser = _user.text.trim();
    final sshPort = int.tryParse(_port.text.trim()) ?? 22;
    final session = _session.text.trim().isEmpty ? 'pi' : _session.text.trim();
    final gatewayPort = int.tryParse(_gatewayPort.text.trim()) ?? 7461;
    if (sshHost.isEmpty || sshUser.isEmpty) {
      setState(() {
        _errHead = 'MISSING DETAILS';
        _errBody = 'Enter the host address and SSH username.';
        _errFingerprint = null;
        _offerClassicalFallback = false;
      });
      return;
    }

    setState(() {
      _busy = true;
      _errHead = null;
      _errBody = null;
      _errFingerprint = null;
      _offerClassicalFallback = false;
    });

    final key = _key ?? await widget.sshKeys.getOrCreate();
    if (!mounted) return;
    _key = key;

    final outcome = await widget.probe(
      sshHost: sshHost,
      sshPort: sshPort,
      sshUser: sshUser,
      privateKeyPem: key.privateKeyPem,
      pinnedFingerprint: trustedFingerprint,
      pinnedKeyType: trustedKeyType,
      kexPolicy: policy,
    );
    if (!mounted) return;

    switch (outcome) {
      case SshProbeReady(:final keyType, :final fingerprint):
        await widget.onSave(
          sshHost: sshHost,
          sshPort: sshPort,
          sshUser: sshUser,
          session: session,
          gatewayPort: gatewayPort,
          hostKeyFingerprint: fingerprint,
          hostKeyType: keyType.isEmpty ? trustedKeyType : keyType,
          kexPolicy: policy,
        );
        if (mounted) setState(() => _busy = false);
      case SshProbeHostKeyUnknown(:final keyType, :final fingerprint):
        setState(() => _busy = false);
        final trusted = await _confirmTrust(
          host: '$sshHost:$sshPort',
          keyType: keyType,
          fingerprint: fingerprint,
          policy: policy,
        );
        if (trusted == true && mounted) {
          await _connect(
            policy: policy,
            trustedFingerprint: fingerprint,
            trustedKeyType: keyType,
          );
        }
      case SshProbeHostKeyChanged(
          :final expectedFingerprint,
          :final actualFingerprint,
        ):
        setState(() {
          _busy = false;
          _errHead = 'HOST KEY CHANGED';
          _errBody =
              'The host key for $sshHost:$sshPort no longer matches the pinned key. Connection refused.';
          _errFingerprint =
              'expected: $expectedFingerprint\nreceived: $actualFingerprint';
        });
      case SshProbePostQuantumUnsupported():
        setState(() {
          _busy = false;
          _errHead = 'POST-QUANTUM KEX REQUIRED';
          _errBody =
              'This host does not support mlkem768x25519-sha256 (OpenSSH 9.9+). Upgrade OpenSSH, or opt in to classical X25519.';
          _offerClassicalFallback = true;
        });
      case SshProbeAuthFailed():
        setState(() {
          _busy = false;
          _errHead = 'KEY NOT AUTHORIZED';
          _errBody =
              '$sshUser@$sshHost refused this phone\'s Ed25519 key. Re-run redil pair --ssh or check ~/.ssh/authorized_keys.';
        });
      case SshProbeUnreachable():
        setState(() {
          _busy = false;
          _errHead = 'HOST UNREACHABLE';
          _errBody = 'Could not reach $sshHost:$sshPort.';
        });
    }
  }

  Future<bool?> _confirmTrust({
    required String host,
    required String keyType,
    required String fingerprint,
    required SshKexPolicy policy,
  }) =>
      atSheet<bool>(
        context: context,
        backgroundColor: const Color(0x00000000),
        barrierColor: AtColors.scrim,
        isScrollControlled: true,
        sheetAnimationStyle: sheetMotion(context),
        builder: (sheet) => _TrustHostSheet(
          host: host,
          keyType: keyType,
          fingerprint: fingerprint,
          kexLabel: policy == SshKexPolicy.postQuantumOnly
              ? 'mlkem768x25519'
              : 'x25519 fallback',
          onCancel: () => Navigator.of(sheet).pop(false),
          onTrust: () => Navigator.of(sheet).pop(true),
        ),
      );

  @override
  Widget build(BuildContext context) {
    final key = _key;
    return Padding(
      padding: const EdgeInsets.fromLTRB(
        AtSpace.edgeSheet,
        8,
        AtSpace.edgeSheet,
        24,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Align(
            alignment: Alignment.centerLeft,
            child: Pressable(
              onTap: _busy ? null : widget.onBackToQr,
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 10),
                child: Lbl('← back to QR', color: AtColors.ink),
              ),
            ),
          ),
          const SizedBox(height: 6),
          Text('Manual SSH', style: AtText.display),
          const SizedBox(height: 16),
          if (_errHead != null) ...[
            _SshTroubleBanner(
              head: _errHead!,
              body: _errBody ?? '',
              fingerprint: _errFingerprint,
              onAllowFallback: _offerClassicalFallback && !_busy
                  ? () => _connect(policy: SshKexPolicy.preferPostQuantum)
                  : null,
            ),
            const SizedBox(height: 16),
          ],
          Row(
            children: [
              Expanded(
                child: _Field(
                  label: '// host',
                  controller: _host,
                  hint: '100.64.0.12',
                  enabled: !_busy,
                ),
              ),
              const SizedBox(width: 10),
              SizedBox(
                width: 84,
                child: _Field(
                  label: '// port',
                  controller: _port,
                  hint: '22',
                  enabled: !_busy,
                  keyboardType: TextInputType.number,
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          Row(
            children: [
              Expanded(
                child: _Field(
                  label: '// user',
                  controller: _user,
                  hint: 'user',
                  enabled: !_busy,
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: _Field(
                  label: '// session',
                  controller: _session,
                  hint: 'default',
                  enabled: !_busy,
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          Pressable(
            onTap: () => setState(() => _advanced = !_advanced),
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 6),
              child: Lbl(
                '${_advanced ? '▾' : '▸'} advanced · gateway port ${_gatewayPort.text.trim().isEmpty ? '7461' : _gatewayPort.text.trim()}',
              ),
            ),
          ),
          if (_advanced) ...[
            const SizedBox(height: 8),
            _Field(
              label: '// gateway port',
              controller: _gatewayPort,
              hint: '7461',
              enabled: !_busy,
              keyboardType: TextInputType.number,
            ),
          ],
          const SizedBox(height: 16),
          Container(height: 1, color: AtColors.line),
          const SizedBox(height: 12),
          const Lbl("// this phone's key · ed25519"),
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
                    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                    child: Text(
                      key?.publicKeyOpenSsh ?? 'Generating key…',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: AtText.mono,
                    ),
                  ),
                ),
                Pressable(
                  onTap: key == null ? null : _copyKey,
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
                    child: Lbl(_copied ? 'copied' : 'copy', color: AtColors.ink),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 8),
          Text(
            'Add to ~/.ssh/authorized_keys on your host before connecting.',
            style: AtText.small.copyWith(color: AtColors.mu),
          ),
          const SizedBox(height: 20),
          AtButton(
            label: _busy ? 'Connecting…' : 'Connect',
            look: ButtonLook.primary,
            onPressed: _busy ? null : _connect,
          ),
        ],
      ),
    );
  }
}

class _Field extends StatelessWidget {
  const _Field({
    required this.label,
    required this.controller,
    required this.hint,
    required this.enabled,
    this.keyboardType = TextInputType.text,
  });

  final String label;
  final TextEditingController controller;
  final String hint;
  final bool enabled;
  final TextInputType keyboardType;

  @override
  Widget build(BuildContext context) => Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Lbl(label),
          const SizedBox(height: 6),
          Container(
            constraints: const BoxConstraints(minHeight: 44),
            decoration: BoxDecoration(
              color: AtColors.tile,
              border: Border.all(color: AtColors.line),
            ),
            padding: const EdgeInsets.symmetric(horizontal: 12),
            alignment: Alignment.centerLeft,
            child: TextField(
              controller: controller,
              enabled: enabled,
              keyboardType: keyboardType,
              autocorrect: false,
              enableSuggestions: false,
              style: AtText.mono.copyWith(fontSize: 16),
              cursorColor: AtColors.ink,
              cursorWidth: 1.5,
              cursorRadius: Radius.zero,
              decoration: InputDecoration.collapsed(
                hintText: hint,
                hintStyle: AtText.mono.copyWith(fontSize: 16, color: AtColors.mu),
              ),
            ),
          ),
        ],
      );
}

class _SshTroubleBanner extends StatelessWidget {
  const _SshTroubleBanner({
    required this.head,
    required this.body,
    this.fingerprint,
    this.onAllowFallback,
  });

  final String head;
  final String body;
  final String? fingerprint;
  final VoidCallback? onAllowFallback;

  @override
  Widget build(BuildContext context) => Container(
        padding: const EdgeInsets.all(12),
        decoration: BoxDecoration(
          color: AtColors.paper,
          border: Border.all(color: AtColors.ink),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Lbl(head, color: AtColors.ink, letterSpacing: 0.21),
            const SizedBox(height: 6),
            Text(body, style: AtText.small.copyWith(color: AtColors.ink2)),
            if (fingerprint != null) ...[
              const SizedBox(height: 8),
              Container(
                padding: const EdgeInsets.all(8),
                decoration: BoxDecoration(
                  color: AtColors.tile,
                  border: Border.all(color: AtColors.line),
                ),
                child: Text(fingerprint!, style: AtText.mono.copyWith(fontSize: 11.5)),
              ),
            ],
            if (onAllowFallback != null) ...[
              const SizedBox(height: 10),
              AtButton(
                label: 'Allow X25519 fallback for this host',
                look: ButtonLook.ghost,
                onPressed: onAllowFallback,
              ),
            ],
          ],
        ),
      );
}

class _TrustHostSheet extends StatelessWidget {
  const _TrustHostSheet({
    required this.host,
    required this.keyType,
    required this.fingerprint,
    required this.kexLabel,
    required this.onCancel,
    required this.onTrust,
  });

  final String host;
  final String keyType;
  final String fingerprint;
  final String kexLabel;
  final VoidCallback onCancel;
  final VoidCallback onTrust;

  @override
  Widget build(BuildContext context) => SheetSurface(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            const Lbl('// verify host key'),
            const SizedBox(height: 8),
            Text('Trust this host?', style: AtText.display),
            const SizedBox(height: 12),
            Container(
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: AtColors.tile,
                border: Border.all(color: AtColors.line),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Lbl('$host · $keyType · $kexLabel'),
                  const SizedBox(height: 6),
                  Text(fingerprint, style: AtText.mono),
                ],
              ),
            ),
            const SizedBox(height: 12),
            Text(
              'Check this matches ssh-keygen -lf on your host. Redil pins this key and refuses silent changes.',
              style: AtText.bodySoft,
            ),
            const SizedBox(height: 16),
            ButtonPair(
              first: AtButton(
                label: 'Cancel',
                look: ButtonLook.ghost,
                onPressed: onCancel,
              ),
              second: AtButton(
                label: 'Trust & connect',
                look: ButtonLook.primary,
                onPressed: onTrust,
              ),
            ),
          ],
        ),
      );
}
