package dev.aguxez.agent_terminal

import android.view.WindowManager
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        // Keep screen on (decision AQ): the flag only holds while this window is in front.
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "redil/screen").setMethodCallHandler { call, result ->
            if (call.method != "keepOn") return@setMethodCallHandler result.notImplemented()
            if (call.arguments == true) {
                window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
            } else {
                window.clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
            }
            result.success(null)
        }
        val messenger = flutterEngine.dartExecutor.binaryMessenger
        val voice = VoiceLink(applicationContext)
        MethodChannel(messenger, "redil/voice").setMethodCallHandler { call, result -> voice.handle(call, result) }
        EventChannel(messenger, "redil/voice/events").setStreamHandler(VoiceEvents)
    }
}
