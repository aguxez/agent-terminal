import 'dart:async';

import 'package:agent_terminal/pairing/pairing_service.dart';
import 'package:agent_terminal/screens/connect.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mobile_scanner/mobile_scanner.dart';

class _Camera extends MobileScannerPlatform {
  final captures = StreamController<BarcodeCapture?>.broadcast();
  bool permissionGranted = true;
  bool running = false;

  @override
  Stream<BarcodeCapture?> get barcodesStream => captures.stream;

  @override
  Stream<TorchState> get torchStateStream => const Stream.empty();

  @override
  Stream<double> get zoomScaleStateStream => const Stream.empty();

  @override
  Future<MobileScannerViewAttributes> start(StartOptions options) async {
    if (!permissionGranted) {
      throw const MobileScannerException(
        errorCode: MobileScannerErrorCode.permissionDenied,
      );
    }
    running = true;
    return const MobileScannerViewAttributes(
      cameraDirection: CameraFacing.back,
      currentTorchMode: TorchState.off,
      size: Size(480, 640),
    );
  }

  @override
  Future<void> stop() async => running = false;

  @override
  Future<void> dispose() async => running = false;

  @override
  Widget buildCameraView() =>
      const ColoredBox(key: _preview, color: Colors.blue);

  void scan(String link) {
    captures.add(
      BarcodeCapture(
        barcodes: [Barcode(format: BarcodeFormat.qrCode, rawValue: link)],
      ),
    );
  }
}

const _preview = ValueKey('camera preview');

void main() {
  late _Camera camera;

  setUp(() {
    final original = MobileScannerPlatform.instance;
    camera = _Camera();
    MobileScannerPlatform.instance = camera;
    addTearDown(() async {
      MobileScannerPlatform.instance = original;
      await camera.captures.close();
    });
  });

  testWidgets(
    'onboarding shows the preview and submits scanned pairing links',
    (tester) async {
      final attempts = <String>[];
      final response = Completer<PairOutcome>();
      await tester.pumpWidget(
        MaterialApp(
          home: Material(
            child: ConnectScreen(
              initial: ConnectState.scan,
              pair: (link) {
                attempts.add(link);
                return attempts.length == 1
                    ? response.future
                    : Future.value(const PairFailed(PairProblemKind.expired));
              },
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byKey(_preview), findsOneWidget);

      const first = 'agentterminal://pair?d=first';
      camera.scan(first);
      await tester.pump();
      expect(attempts, [first]);
      expect(camera.running, isFalse);
      await tester.pump();
      expect(find.text('// pairing'), findsOneWidget);

      response.complete(const PairFailed(PairProblemKind.unreachable));
      await tester.pumpAndSettle();
      expect(find.byKey(_preview), findsOneWidget);

      camera.scan(first);
      await tester.pump();
      expect(attempts, [first]);

      const fresh = 'agentterminal://pair?d=fresh';
      camera.scan(fresh);
      await tester.pumpAndSettle();
      expect(attempts, [first, fresh]);

      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      await tester.pumpAndSettle();
      expect(camera.running, isFalse);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pumpAndSettle();
      expect(find.byKey(_preview), findsOneWidget);
    },
  );

  testWidgets(
    'camera access restored in system settings starts the viewfinder',
    (tester) async {
      camera.permissionGranted = false;
      const settings = MethodChannel('com.spencerccf.app_settings/methods');
      final messenger = tester.binding.defaultBinaryMessenger;
      var openedSettings = false;
      messenger.setMockMethodCallHandler(settings, (call) async {
        openedSettings = call.method == 'openSettings';
        return null;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(settings, null));
      await tester.pumpWidget(
        MaterialApp(
          home: Material(
            child: ConnectScreen(
              initial: ConnectState.scan,
              pair: (_) async => const PairFailed(PairProblemKind.notACode),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byKey(_preview), findsNothing);
      expect(find.text('// camera is off'), findsOneWidget);

      final allow = find.text('Allow camera');
      await tester.ensureVisible(allow);
      await tester.tap(allow);
      expect(openedSettings, isTrue);

      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      await tester.pump();
      camera.permissionGranted = true;
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pumpAndSettle();
      expect(find.byKey(_preview), findsOneWidget);
      expect(find.text('// camera is off'), findsNothing);
    },
  );
}
