/// A fake `redil serve` for tests that need a real socket.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:redil/proto/json.dart';
import 'package:redil/proto/messages.dart';

/// A gateway on 127.0.0.1 that answers Hello from the fixture lines, exactly
/// like `redil serve` answers on its loopback port.
final class FakeGateway {
  FakeGateway._(this._server, this._welcome, this._fleet);

  static Future<FakeGateway> start({String? welcomeLine, String? fleetLine}) async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final fixtures = File('../fixtures/proto/messages.jsonl')
        .readAsLinesSync()
        .where((l) => l.trim().isNotEmpty)
        .map(jsonObject)
        .toList();
    final welcome = welcomeLine ??
        jsonEncode(fixtures.firstWhere((f) => f['type'] == 'welcome'));
    final fleet = fleetLine ?? jsonEncode(fixtures.firstWhere((f) => f['type'] == 'fleet'));
    final gw = FakeGateway._(server, welcome, fleet);
    gw._serve();
    return gw;
  }

  final ServerSocket _server;
  final String _welcome;
  final String _fleet;

  /// The turns line to answer a Watch with, as the host does on its next
  /// poll; null leaves the Watch unanswered, as a lost reply would.
  String? Function(Watch watch)? turnsFor;

  /// The lines to answer a Start with, in order: the fleet holding the new
  /// pane, then `started`. Null leaves it unanswered, as a slow host would.
  List<String> Function(StartMsg start)? startFor;

  /// The lines to answer an upload chunk with; null leaves it unacknowledged.
  List<String> Function(UploadMsg chunk)? uploadFor;

  /// The lines to answer a Send with; null takes it in silence, as the host does.
  List<String> Function(SendMsg send)? sendFor;

  /// The lines to answer a Terminate with; null leaves it unanswered.
  List<String> Function(TerminateMsg terminate)? terminateFor;

  /// The lines to answer a WatchChannel with; null leaves it unanswered.
  List<String> Function(WatchChannel watch)? channelFor;

  /// The lines to answer a FetchPreview with; null leaves it unanswered.
  List<String> Function(FetchPreview fetch)? previewFor;

  /// The lines to answer an AddNote with; null leaves it unanswered.
  List<String> Function(AddNoteMsg note)? noteFor;
  List<String> Function(EditNoteMsg edit)? editFor;

  /// The lines to answer a ReadOlder with; null leaves it unanswered.
  List<String> Function(ReadOlder read)? olderFor;

  /// The welcome and fleet lines for a Hello; null answers every Hello from the fixtures.
  (String, String) Function(Hello hello)? helloFor;

  List<String> Function(PostMsg post)? postFor;
  /// The line to answer ListSessions with; null leaves it unanswered.
  String? sessionsLine;
  /// The lines to answer a `register_push` with; null leaves it unanswered.
  List<String> Function(RegisterPushMsg register)? registerFor;
  final hellos = <Hello>[];
  final received = <ClientMsg>[];
  final _sockets = <Socket>[];
  int connections = 0;

  /// While true, every new connection is hung up on, as with the host gone.
  bool away = false;

  int get port => _server.port;

  /// Client connections still open.
  int get open => _sockets.length;

  void _serve() {
    _server.listen((socket) {
      // A write after the client hung up fails here, not in the test that is running.
      unawaited(socket.done.then((_) {}, onError: (Object _) {}));
      var counted = false;
      socket
          .cast<List<int>>()
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .listen((line) {
        // devbox has a port prober that sends `GET /` to new listeners; only
        // connections that speak JSON are the client under test.
        if (away || !line.startsWith('{')) {
          socket.destroy();
          return;
        }
        if (!counted) {
          counted = true;
          connections += 1;
          _sockets.add(socket);
        }
        final msg = ClientMsg.fromJson(jsonObject(line));
        if (msg is Hello) {
          hellos.add(msg);
          final (welcome, fleet) = helloFor?.call(msg) ?? (_welcome, _fleet);
          socket.write('$welcome\n');
          socket.write('$fleet\n');
        } else {
          received.add(msg);
          List<String>? lines;
          if (msg is Watch) {
            final turns = turnsFor?.call(msg);
            if (turns != null) lines = [turns];
          } else if (msg is StartMsg) {
            lines = startFor?.call(msg);
          } else if (msg is TerminateMsg) {
            lines = terminateFor?.call(msg);
          } else if (msg is UploadMsg) {
            lines = uploadFor?.call(msg);
          } else if (msg is SendMsg) {
            lines = sendFor?.call(msg);
          } else if (msg is PostMsg) {
            lines = postFor?.call(msg);
          } else if (msg is WatchChannel) {
            lines = channelFor?.call(msg);
          } else if (msg is AddNoteMsg) {
            lines = noteFor?.call(msg);
          } else if (msg is EditNoteMsg) {
            lines = editFor?.call(msg);
          } else if (msg is FetchPreview) {
            lines = previewFor?.call(msg);
          } else if (msg is ReadOlder) {
            lines = olderFor?.call(msg);
          } else if (msg is ListSessions) {
            final sessions = sessionsLine;
            if (sessions != null) lines = [sessions];
          } else if (msg is RegisterPushMsg) {
            lines = registerFor?.call(msg);
          }
          for (final line in lines ?? const <String>[]) {
            socket.write('$line\n');
          }
        }
      }, onDone: () {
        // The client hung up, as the host sees a dropped forward.
        _sockets.remove(socket);
        socket.destroy();
      }, onError: (Object _) => _sockets.remove(socket));
    });
  }

  /// Writes [line] to every live connection, unasked, as the host does when its state changes.
  void push(String line) {
    for (final s in _sockets) {
      s.write('$line\n');
    }
  }

  /// Drops every live connection, as an osewa forward going away does.
  Future<void> dropConnections() async {
    for (final s in [..._sockets]) {
      s.destroy();
    }
    _sockets.clear();
  }

  Future<void> stop() async {
    await dropConnections();
    await _server.close();
  }
}
