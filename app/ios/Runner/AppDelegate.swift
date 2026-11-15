import Flutter
import UIKit

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
    // Keep screen on (decision AQ): iOS honours the idle timer only while the app is in front.
    guard let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "RedilScreen") else { return }
    FlutterMethodChannel(name: "redil/screen", binaryMessenger: registrar.messenger())
      .setMethodCallHandler { call, result in
        guard call.method == "keepOn" else { return result(FlutterMethodNotImplemented) }
        UIApplication.shared.isIdleTimerDisabled = call.arguments as? Bool == true
        result(nil)
      }
  }
}
