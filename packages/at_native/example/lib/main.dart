import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:at_native/at_native.dart';
import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';

/// The osewa server on devbox (tailnet address, port 7322).
const String _addr = String.fromEnvironment(
  'AT_ADDR',
  defaultValue: '100.89.161.105:7322',
);

/// Base64 server key printed by `osewa enroll`.
const String _serverKey = String.fromEnvironment(
  'AT_SERVER_KEY',
  defaultValue: 'k4qDUOVAGX3xoOykwJQ2+Jc+kOuvNuCK+obw4QIrpMA=',
);

/// Base64 PKCS#8 device key whose public half was enrolled. Empty means the
/// key has to be generated and enrolled first.
const String _deviceKeyB64 = String.fromEnvironment('AT_DEVICE_KEY');

/// Remote loopback port the forward test reaches (the test HTTP server).
const String _forwardPort = String.fromEnvironment(
  'AT_FORWARD_PORT',
  defaultValue: '8731',
);

void main() {
  runApp(const SpikeApp());
}

/// The app surface: osewa's view of the link, one terminal, one forward.
class SpikeApp extends StatefulWidget {
  const SpikeApp({super.key});

  @override
  State<SpikeApp> createState() => _SpikeAppState();
}

class _SpikeAppState extends State<SpikeApp> {
  final TextEditingController _argv = TextEditingController(
    text: '["/bin/bash","-lc","htop || top"]',
  );
  final TextEditingController _input = TextEditingController();
  final TextEditingController _forwardHost = TextEditingController(
    text: '127.0.0.1',
  );
  final TextEditingController _forwardPortField =
      TextEditingController(text: _forwardPort);

  AtNative? _native;
  String _buildInfo = 'loading';
  String _status = '';
  DeviceKey? _key;
  String _publicKey = '';
  String _encodedKey = '';
  OsewaLink? _link;
  RawSession? _session;
  String _forwardResult = '';
  StreamSubscription<LinkState>? _linkStates;
  StreamSubscription<LinkState>? _sessionStates;

  @override
  void initState() {
    super.initState();
    _loadNative();
  }

  void _loadNative() {
    try {
      final native = AtNative.load();
      _native = native;
      _buildInfo = native.buildInfo();
      _log('build info: $_buildInfo');
      if (_deviceKeyB64.isNotEmpty) {
        _key = DeviceKey(
          pkcs8: base64Decode(_deviceKeyB64),
          publicKey: '',
        );
      }
    } catch (error) {
      _buildInfo = 'failed: $error';
      _log('load failed: $error');
    }
    setState(() {});
  }

  void _log(String message) {
    debugPrint('ATSPIKE $message');
  }

  void _refresh(String status) {
    setState(() => _status = status);
    _log(status);
  }

  Future<void> _generateKey() async {
    final native = _native;
    if (native == null) return;
    try {
      final key = native.generateKey();
      setState(() {
        _key = key;
        _publicKey = key.publicKey;
        _encodedKey = base64Encode(key.pkcs8);
      });
      _refresh('key generated; public ${key.publicKey}');
      _log('device key pkcs8 base64: ${base64Encode(key.pkcs8)}');
    } catch (error) {
      _refresh('generateKey failed: $error');
    }
  }

  Future<void> _connect() async {
    final native = _native;
    final key = _key;
    if (native == null) return;
    if (key == null) {
      _refresh('generate a key first');
      return;
    }
    final link = native.openLink(
      LinkOptions(
        addr: _addr,
        serverKey: _serverKey,
        deviceKey: key,
        clientId: 'at-native-spike',
        deviceName: 'at-dev-native',
      ),
    );
    _linkStates = link.states.listen((state) => _refresh('link: $state'));
    setState(() => _link = link);
    _refresh('link: ${link.state}');
  }

  Future<void> _openSession() async {
    final link = _link;
    if (link == null) {
      _refresh('connect first');
      return;
    }
    try {
      final argv = (jsonDecode(_argv.text) as List<Object?>)
          .map((item) => item! as String)
          .toList();
      final session = await link.openSession(
        argv: argv,
        tag: 'at-dev-native',
        cols: 110,
        rows: 44,
      );
      _sessionStates = session.states.listen((state) => _refresh('session: $state'));
      setState(() => _session = session);
      _refresh('session opened: ${argv.join(' ')}');
    } catch (error) {
      _refresh('openSession failed: $error');
    }
  }

  Future<void> _sendText() async {
    final session = _session;
    if (session == null) return;
    final text = _input.text;
    if (text.isEmpty) return;
    session.send(Uint8List.fromList(utf8.encode('$text\r')));
    _input.clear();
  }

  void _sendKey(RawKey key, {bool ctrl = false}) {
    final session = _session;
    if (session == null) return;
    final bytes = session.terminal.encodeKey(key, ctrl: ctrl);
    session.send(bytes);
    _log('key ${key.name} -> ${bytes.toList()}');
  }

  Future<void> _forwardAndFetch() async {
    final link = _link;
    if (link == null) {
      _refresh('connect first');
      return;
    }
    try {
      final port = int.parse(_forwardPortField.text);
      final local = await link.forward(_forwardHost.text, port);
      _log('forward ${_forwardHost.text}:$port -> 127.0.0.1:$local');
      final client = HttpClient();
      try {
        final request =
            await client.getUrl(Uri.parse('http://127.0.0.1:$local/'));
        final response = await request.close();
        final body = await response.transform(utf8.decoder).join();
        final excerpt = body.replaceAll('\n', ' ').trim();
        final shown =
            excerpt.length > 160 ? excerpt.substring(0, 160) : excerpt;
        setState(() {
          _forwardResult = 'HTTP ${response.statusCode}: $shown';
        });
        _log('forward fetch ok: $_forwardResult');
      } finally {
        client.close(force: true);
      }
    } catch (error) {
      setState(() => _forwardResult = 'forward failed: $error');
      _log('forward failed: $error');
    }
  }

  @override
  void dispose() {
    _linkStates?.cancel();
    _sessionStates?.cancel();
    _session?.close();
    _link?.close();
    _argv.dispose();
    _input.dispose();
    _forwardHost.dispose();
    _forwardPortField.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final session = _session;
    return MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        useMaterial3: true,
        scaffoldBackgroundColor: const Color(0xFFECEBE8),
        colorScheme: ColorScheme.fromSeed(seedColor: const Color(0xFFFF4A1C)),
      ),
      home: Scaffold(
        body: SafeArea(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              Padding(
                padding: const EdgeInsets.fromLTRB(12, 8, 12, 0),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Text('osewa $_buildInfo', style: _mono(11)),
                    if (_publicKey.isNotEmpty)
                      SelectableText('pub $_publicKey', style: _mono(11)),
                    if (_encodedKey.isNotEmpty)
                      SelectableText('der $_encodedKey',
                          style: _mono(9), maxLines: 2),
                    if (_status.isNotEmpty)
                      SelectableText(_status, style: _mono(11)),
                    Wrap(
                      spacing: 8,
                      runSpacing: 4,
                      children: <Widget>[
                        OutlinedButton(
                          onPressed: _generateKey,
                          child: const Text('generate key'),
                        ),
                        OutlinedButton(
                          onPressed: _connect,
                          child: const Text('connect'),
                        ),
                        OutlinedButton(
                          onPressed: _openSession,
                          child: const Text('open session'),
                        ),
                      ],
                    ),
                    Row(
                      children: <Widget>[
                        Expanded(
                          child: TextField(
                            controller: _argv,
                            style: _mono(11),
                            decoration: const InputDecoration(
                              labelText: 'argv (JSON)',
                              isDense: true,
                            ),
                          ),
                        ),
                      ],
                    ),
                    Row(
                      children: <Widget>[
                        Expanded(
                          child: TextField(
                            controller: _input,
                            style: _mono(12),
                            onSubmitted: (_) => _sendText(),
                            decoration: const InputDecoration(
                              labelText: 'send to terminal',
                              isDense: true,
                            ),
                          ),
                        ),
                        IconButton(
                          onPressed: _sendText,
                          icon: const Icon(Icons.keyboard_return),
                        ),
                      ],
                    ),
                    Row(
                      children: <Widget>[
                        Expanded(
                          child: TextField(
                            controller: _forwardHost,
                            style: _mono(11),
                            decoration: const InputDecoration(
                              labelText: 'forward host',
                              isDense: true,
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        SizedBox(
                          width: 80,
                          child: TextField(
                            controller: _forwardPortField,
                            style: _mono(11),
                            decoration: const InputDecoration(
                              labelText: 'port',
                              isDense: true,
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        OutlinedButton(
                          onPressed: _forwardAndFetch,
                          child: const Text('forward+GET'),
                        ),
                      ],
                    ),
                    if (_forwardResult.isNotEmpty)
                      SelectableText(_forwardResult, style: _mono(10)),
                  ],
                ),
              ),
              const SizedBox(height: 6),
              Expanded(
                child: Container(
                  margin: const EdgeInsets.fromLTRB(8, 0, 8, 0),
                  color: const Color(0xFFF7F6F3),
                  child: session == null
                      ? Center(
                          child: Text('no session', style: _mono(12)),
                        )
                      : _native!.terminalView(session.terminal),
                ),
              ),
              _KeyBar(onKey: _sendKey, enabled: session != null),
            ],
          ),
        ),
      ),
    );
  }

  static TextStyle _mono(double size) => TextStyle(
        fontFamily: 'monospace',
        fontSize: size,
        color: const Color(0xFF2A2A28),
      );
}

/// Raw key bar: proves key encoding (application cursor mode is in libghostty).
class _KeyBar extends StatelessWidget {
  const _KeyBar({required this.onKey, required this.enabled});

  final void Function(RawKey key, {bool ctrl}) onKey;
  final bool enabled;

  @override
  Widget build(BuildContext context) {
    final keys = <(String, RawKey, bool)>[
      ('esc', RawKey.escape, false),
      ('tab', RawKey.tab, false),
      ('↑', RawKey.up, false),
      ('↓', RawKey.down, false),
      ('←', RawKey.left, false),
      ('→', RawKey.right, false),
      ('enter', RawKey.enter, false),
      ('^C', RawKey.escape, true),
    ];
    return Padding(
      padding: const EdgeInsets.fromLTRB(8, 4, 8, 6),
      child: Wrap(
        spacing: 6,
        children: <Widget>[
          for (final (label, key, ctrl) in keys)
            OutlinedButton(
              onPressed: enabled ? () => onKey(key, ctrl: ctrl) : null,
              child: Text(label, style: const TextStyle(fontSize: 12)),
            ),
        ],
      ),
    );
  }
}
