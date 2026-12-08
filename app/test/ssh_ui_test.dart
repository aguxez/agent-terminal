import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';
import 'package:redil/design/tokens.dart';
import 'package:redil/native/fake_at_native.dart';
import 'package:redil/pairing/pair_store.dart';
import 'package:redil/pairing/pairing_service.dart';
import 'package:redil/pairing/saved_pairing.dart';
import 'package:redil/proto/pair.dart';
import 'package:redil/screens/connect.dart';
import 'package:redil/screens/settings.dart';
import 'package:redil/ssh/ssh_key_store.dart';
import 'package:redil/ssh/ssh_link.dart';
import 'package:redil/ssh/ssh_policy.dart';
import 'package:redil/state/app_state.dart';
import 'package:redil/state/settings.dart';

Widget _wrap(Widget child) => MaterialApp(
      theme: ThemeData.light(),
      home: Material(color: AtColors.bg, child: child),
    );

void main() {
  test('PairingService redeems an SSH QR link, posts ssh_public_key, and saves an SSH pairing', () async {
    Map<String, Object?>? posted;
    final client = MockClient((request) async {
      posted = jsonDecode(request.body) as Map<String, Object?>;
      return http.Response(
        jsonEncode({
          'result': 'paired',
          'server_key': 'SHA256:pinnedhostkey',
          'port': 2222,
        }),
        200,
      );
    });
    final store = MemoryPairStore();
    final sshKeys = MemorySshKeyStore();
    final service = PairingService(
      native: FakeAtNative(),
      store: store,
      deviceName: 'Pixel',
      sshKeys: sshKeys,
      client: client,
      now: () => DateTime.utc(2026, 12, 8),
    );

    final link = PairLink.encode(PairCode(
      v: 1,
      host: 'devbox',
      addr: '100.64.0.12:22',
      serverKey: 'SHA256:pinnedhostkey',
      session: 'pi',
      token: 'tok-ssh',
      expires: DateTime.utc(2026, 12, 8, 1).millisecondsSinceEpoch ~/ 1000,
      pairUrl: 'https://devbox.ts.net:8455/pair',
      gatewayPort: 7461,
      transport: PairTransport.ssh,
      sshUser: 'miguel',
      sshHostKeyType: 'ssh-ed25519',
    ));

    final outcome = await service.pairFromLink(link);
    expect(outcome, isA<PairSucceeded>());
    expect(posted, isNotNull);
    expect(posted!['ssh_public_key'], isA<String>().having((s) => s, 'pubkey', startsWith('ssh-ed25519 ')));

    final saved = await store.read();
    expect(saved, isNotNull);
    expect(saved!.transport, HostTransport.ssh);
    expect(saved.ssh!.sshHost, '100.64.0.12');
    expect(saved.ssh!.sshPort, 2222);
    expect(saved.ssh!.sshUser, 'miguel');
    expect(saved.ssh!.hostKeyFingerprint, 'SHA256:pinnedhostkey');
    expect(saved.ssh!.kexPolicy, SshKexPolicy.postQuantumOnly);
  });

  testWidgets('ConnectScreen switches Osewa | SSH and completes manual SSH + TOFU sheet', (tester) async {
    final sshKeys = MemorySshKeyStore();
    String? savedHost;
    String? savedFingerprint;
    var probeCalls = 0;

    await tester.pumpWidget(_wrap(ConnectScreen(
      pair: (_) async => const PairFailed(PairProblemKind.notACode),
      initial: ConnectState.scan,
      sshKeys: sshKeys,
      probeSsh: ({
        required String sshHost,
        required int sshPort,
        required String sshUser,
        required String privateKeyPem,
        String? pinnedFingerprint,
        String? pinnedKeyType,
        SshKexPolicy kexPolicy = SshKexPolicy.postQuantumOnly,
      }) async {
        probeCalls += 1;
        if (pinnedFingerprint == null) {
          return const SshProbeHostKeyUnknown(
            keyType: 'ssh-ed25519',
            fingerprint: 'SHA256:tofuHostFp123456',
          );
        }
        return SshProbeReady(
          keyType: pinnedKeyType ?? 'ssh-ed25519',
          fingerprint: pinnedFingerprint,
        );
      },
      onSaveManualSsh: ({
        required String sshHost,
        required int sshPort,
        required String sshUser,
        required String session,
        required int gatewayPort,
        required String hostKeyFingerprint,
        String? hostKeyType,
        SshKexPolicy kexPolicy = SshKexPolicy.postQuantumOnly,
      }) async {
        savedHost = sshHost;
        savedFingerprint = hostKeyFingerprint;
      },
    )));

    expect(find.text('redil pair'), findsOneWidget);
    expect(find.text('Osewa'), findsOneWidget);
    expect(find.text('SSH'), findsOneWidget);

    await tester.tap(find.text('SSH'));
    await tester.pump();
    expect(find.text('redil pair --ssh'), findsOneWidget);
    expect(find.text('Enter SSH details manually'), findsOneWidget);

    await tester.ensureVisible(find.text('Enter SSH details manually'));
    await tester.tap(find.text('Enter SSH details manually'));
    await tester.pumpAndSettle();

    expect(find.text('Manual SSH'), findsOneWidget);
    final fields = find.byType(TextField);
    await tester.enterText(fields.at(0), '100.64.0.12');
    await tester.enterText(fields.at(2), 'miguel');

    await tester.ensureVisible(find.text('Connect'));
    await tester.tap(find.text('Connect'));
    await tester.pumpAndSettle();

    expect(find.text('Trust this host?'), findsOneWidget);
    expect(find.text('SHA256:tofuHostFp123456'), findsOneWidget);

    await tester.tap(find.text('Trust & connect'));
    await tester.pumpAndSettle();

    expect(probeCalls, 2);
    expect(savedHost, '100.64.0.12');
    expect(savedFingerprint, 'SHA256:tofuHostFp123456');
  });

  testWidgets('SettingsScreen shows SSH machine + key without any PQ KEX toggle, and rotates key', (tester) async {
    final sshKeys = MemorySshKeyStore();
    final initialKey = await sshKeys.getOrCreate();
    final pairing = SavedPairing.ssh(
      host: 'devbox',
      ssh: SshConfig(
        sshHost: '100.64.0.12',
        sshPort: 22,
        sshUser: 'miguel',
        hostKeyFingerprint: 'SHA256:/NRAp5oPv7EBxOMJn8EzVHKBSo6znkjoWxa7+uc+pl8',
        hostKeyType: 'ssh-ed25519',
        privateKeyPem: initialKey.privateKeyPem,
        publicKeyOpenSsh: initialKey.publicKeyOpenSsh,
      ),
      session: 'pi',
      clientId: 'cid-1',
      deviceName: 'Pixel',
      pairedAt: DateTime.utc(2026, 12, 8),
    );

    await tester.pumpWidget(_wrap(SettingsScreen(
      pairing: pairing,
      connection: Connection.live,
      settings: const Settings(),
      buildInfo: 'osewa 0.1.2',
      sshKeys: sshKeys,
      onBack: () {},
      onPairAgain: () {},
      onForget: () {},
      onLabels: (_) {},
      onTerminalView: (_) {},
      onTheme: (_) {},
      onKeepAwake: (_) {},
      onNotifyKind: (_, _) {},
      onAnswerWhileLocked: (_) {},
    )));
    await tester.pumpAndSettle();

    expect(find.textContaining('SSH · miguel@100.64.0.12:22'), findsOneWidget);
    expect(find.text('// ssh key'), findsOneWidget);
    expect(find.text('Device key · Ed25519'), findsOneWidget);
    expect(find.text(initialKey.fingerprint), findsOneWidget);
    expect(find.text('Post-quantum KEX only'), findsNothing);

    await tester.ensureVisible(find.text('Rotate'));
    await tester.tap(find.text('Rotate'));
    await tester.pumpAndSettle();
    expect(find.text('Rotate SSH key?'), findsOneWidget);

    await tester.tap(find.text('Rotate').last);
    await tester.pumpAndSettle();

    final rotatedKey = await sshKeys.getOrCreate();
    expect(rotatedKey.fingerprint, isNot(initialKey.fingerprint));
    expect(find.text(rotatedKey.fingerprint), findsOneWidget);
  });
}
