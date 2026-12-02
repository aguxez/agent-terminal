
import 'package:agent_terminal/app_controller.dart';
import 'package:agent_terminal/native/fake_at_native.dart';
import 'package:agent_terminal/pairing/pair_store.dart';
import 'package:agent_terminal/state/channel_reads.dart';
import 'package:agent_terminal/state/settings.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';


const _nails = (host: 'devbox', session: 'pi', channel: 'nails');

void main() {
  group('what was read is kept (decision BK)', () {
    test('a new store reads the last-open times the old one wrote', () async {
      FlutterSecureStorage.setMockInitialValues({});
      const nails = (host: 'devbox', session: 'pi', channel: 'nails');
      final key = channelReadKey(nails);
      final thread = channelReadKey(nails, thread: '8');
      expect(thread, isNot(key));
      await SecureSettingsStore().write(
        Settings(channelReads: withChannelRead(withChannelRead(const {}, key, 1795340000), thread, 1795340100)),
      );
      final again = await SecureSettingsStore().read();
      expect(again.channelReads, {key: 1795340000, thread: 1795340100});
    });

    test('the app reads back what it recorded, after a restart', () async {
      final store = MemorySettingsStore();
      AppController boot() => AppController(native: FakeAtNative(), pairStore: MemoryPairStore(), settingsStore: store);
      final first = boot();
      await first.boot();
      final left = DateTime.fromMillisecondsSinceEpoch(1795340000 * 1000);
      await first.markChannelRead(_nails, at: left);
      await first.markChannelRead(_nails, thread: '8', at: left.add(const Duration(minutes: 5)));
      first.dispose();

      final again = boot();
      await again.boot();
      expect(again.channelReadAt(_nails), left);
      expect(again.channelReadAt(_nails, thread: '8'), left.add(const Duration(minutes: 5)));
      expect(again.channelReadAt((host: 'devbox', session: 'pi', channel: 'other')), isNull);
      expect(again.channelReadAt((host: 'devbox', session: 'work', channel: 'nails')), isNull,
          reason: 'the same board name on another session is another channel');
      again.dispose();
    });

    test('the oldest times go past what the phone keeps', () {
      var reads = const <String, int>{};
      for (var i = 0; i < channelReadsKept + 5; i++) {
        reads = withChannelRead(reads, 'k$i', 1000 + i);
      }
      expect(reads, hasLength(channelReadsKept));
      expect(reads.containsKey('k0'), isFalse);
      expect(reads['k${channelReadsKept + 4}'], 1000 + channelReadsKept + 4);
    });
  });
}
