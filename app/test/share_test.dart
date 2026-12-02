import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:agent_terminal/app_controller.dart';
import 'package:agent_terminal/native/fake_at_native.dart';
import 'package:agent_terminal/pairing/pair_store.dart';
import 'package:agent_terminal/proto/json.dart';
import 'package:agent_terminal/proto/messages.dart';
import 'package:agent_terminal/share/share_in.dart';
import 'package:agent_terminal/share/share_inbox.dart';
import 'package:agent_terminal/state/app_state.dart';
import 'package:agent_terminal/state/media.dart';
import 'package:agent_terminal/state/settings.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_gateway.dart';
import 'support/screen_helpers.dart';

const _fleet = '{"type":"fleet","revision":2,"workspaces":['
    '{"id":"w0","label":"scratch","repo":"scratch","linked_worktree":false,"path":"/tmp/scratch","panes":[]},'
    '{"id":"w1","label":"datfit","repo":"datfit","linked_worktree":false,"path":"/home/u/src/datfit","panes":[],'
    '"channel":{"id":"datfit","on_hold":0,"in_play":0,"goals":[]}},'
    '{"id":"w2","label":"nails","repo":"nails","linked_worktree":false,"path":"/home/u/src/nails","panes":[],'
    '"channel":{"id":"nails","on_hold":0,"in_play":0,"goals":[]}}]}';

final class _Source implements ShareSource {
  final held = <SharedItem>[];
  final dropped = <String>[];
  final _arrived = StreamController<void>.broadcast();

  void share(SharedItem item) {
    held.add(item);
    _arrived.add(null);
  }

  @override
  Stream<void> get arrived => _arrived.stream;

  @override
  Future<List<SharedItem>> take() async => [...held];

  @override
  Future<void> done(String id) async {
    dropped.add(id);
    held.removeWhere((item) => item.id == id);
  }
}

Directory _folder() {
  final dir = Directory.systemTemp.createTempSync('at-share-');
  addTearDown(() => dir.deleteSync(recursive: true));
  return dir;
}

SharedFile _file(Directory dir, String name, List<int> bytes, [String mime = 'text/plain']) {
  final file = File('${dir.path}/$name')..writeAsBytesSync(bytes);
  return SharedFile(path: file.path, name: name, mime: mime);
}

Future<(AppController, FakeGateway, FakeAtNative)> _live() async {
  final gw = await FakeGateway.start(fleetLine: _fleet);
  gw.uploadFor = (chunk) => [
        jsonEncode({'type': 'received', 'name': chunk.name, 'bytes': chunk.offset + base64Decode(chunk.data).length}),
      ];
  final native = FakeAtNative(forwardTarget: ('127.0.0.1', gw.port));
  final controller = AppController(native: native, pairStore: MemoryPairStore(pairing(gw.port)), settingsStore: MemorySettingsStore());
  await controller.boot();
  await until(() => controller.state.connection == Connection.live);
  await Future<void>.delayed(const Duration(milliseconds: 200));
  await until(() => controller.state.connection == Connection.live && controller.state.hasFleet);
  addTearDown(() async {
    controller.dispose();
    native.dispose();
    await gw.stop();
  });
  return (controller, gw, native);
}

void main() {
  test('what is shared reads as the note it becomes', () {
    final items = sharedItems(
      '[{"id":"1","text":"https://stripe.com/apple-pay","subject":"Apple Pay on the web","from":"Chrome",'
      '"unread":0,"fresh":true,"files":[]},'
      '{"id":"2","text":"","subject":"","from":"","unread":1,"files":[{"path":"/x/0","name":"a.log","mime":"text/plain"}]}]',
    );

    expect(sharedText(items.first), 'Apple Pay on the web\nhttps://stripe.com/apple-pay');
    expect(sharedBrought(items.first).kind, BroughtKind.link);
    expect(sharedBrought(items.first).from, 'Chrome');
    expect(items.first.fresh, isTrue);
    expect(sharedBrought(items.last).kind, BroughtKind.file);
    expect(sharedBrought(items.last).from, isNull);
    expect(sharedBrought(const SharedItem(id: '3', text: 'see https://stripe.com')).kind, BroughtKind.text);
  });

  test('shared files keep their names, and one over the limit is left behind', () async {
    final dir = _folder();
    final big = File('${dir.path}/dump.bin')..createSync();
    big.openSync(mode: FileMode.write)
      ..truncateSync(fileMax + 1)
      ..closeSync();

    final pick = await sharedAttachments(SharedItem(id: '1', files: [
      _file(dir, 'crash report.log', utf8.encode('boom')),
      SharedFile(path: big.path, name: 'dump.bin', mime: 'application/octet-stream'),
    ]));

    expect(pick.attached.single.file?.name, 'crash report.log');
    expect(pick.attached.single.kind, MediaKind.file);
    expect(await pick.attached.single.read(), Uint8List.fromList(utf8.encode('boom')));
    expect(pick.tooBig?.name, 'dump.bin');
  });

  test('a share goes to the channel read last', () {
    final workspaces = (ServerMsg.fromJson(jsonObject(_fleet)) as FleetMsg).fleet.workspaces;

    expect(shareTarget(workspaces, (_) => null)?.id, 'w1');
    expect(shareTarget(workspaces, (channel) => channel == 'nails' ? DateTime(2026, 12, 2) : null)?.id, 'w2');
    expect(shareTarget([workspaces.first], (_) => null), isNull);
  });

  test('a share is uploaded, noted as brought in, and kept until the board has it', () async {
    final (controller, gw, _) = await _live();
    final source = _Source();
    final shown = <String>[];
    final said = <String>[];
    var acks = false;
    gw.noteFor = (note) => acks ? ['{"type":"canvas_acted","request":${note.request},"id":"90"}'] : [];
    final inbox = ShareInbox(source: source, controller: controller, onShown: shown.add, onSaid: said.add)..start();
    addTearDown(inbox.close);
    final dir = _folder();

    source.share(SharedItem(id: 'a', fresh: true, from: 'Files', files: [_file(dir, 'notes.txt', utf8.encode('hi'))]));
    await until(() => gw.received.whereType<AddNoteMsg>().isNotEmpty);

    final note = gw.received.whereType<AddNoteMsg>().single;
    expect(note.channel, 'datfit');
    expect(note.brought?.kind, BroughtKind.file);
    expect(note.files.single.name, 'notes.txt');
    expect(gw.received.indexOf(note), greaterThan(gw.received.indexWhere((msg) => msg is UploadMsg)));
    expect(shown, ['w1']);
    expect(source.dropped, isEmpty, reason: 'not on the board yet');

    acks = true;
    await gw.dropConnections();
    await until(() => source.dropped.contains('a'), ms: 8000);
    expect(said, isEmpty);
  });

  test('a share with nothing readable in it says so and goes', () async {
    final (controller, gw, _) = await _live();
    final source = _Source();
    final said = <String>[];
    final inbox = ShareInbox(source: source, controller: controller, onShown: (_) {}, onSaid: said.add)..start();
    addTearDown(inbox.close);

    source.share(const SharedItem(id: 'b', unread: 1));
    await until(() => source.dropped.contains('b'));

    expect(said, ['// that file could not be read · try again']);
    expect(gw.received.whereType<AddNoteMsg>(), isEmpty);
  });
}
