package dev.aguxez.agent_terminal

import android.Manifest
import android.content.Intent
import android.content.pm.PackageManager
import android.os.Build
import android.os.Bundle
import android.view.WindowManager
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    /// The notification permission is asked once per process, at the first
    /// voice turn-on: before that there is no notification to show.
    private var askedNotifications = false

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        // A recreated activity keeps its old intent: that share was taken.
        if (savedInstanceState == null) ShareIntake.take(this, intent)
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        ShareIntake.take(this, intent)
    }

    override fun cleanUpFlutterEngine(flutterEngine: FlutterEngine) {
        ShareIntake.detach()
        super.cleanUpFlutterEngine(flutterEngine)
    }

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
        MethodChannel(messenger, "redil/voice").setMethodCallHandler { call, result ->
            if (call.method == "start") askForNotifications()
            voice.handle(call, result)
        }
        EventChannel(messenger, "redil/voice/events").setStreamHandler(VoiceEvents)
        ShareIntake.attach(this, messenger)
    }

    /// Android 13 hides the ongoing notification, and with it the only way to
    /// stop voice without opening the app, until the app asks. Voice starts
    /// either way: the ask never gates the session.
    private fun askForNotifications() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU || askedNotifications) return
        askedNotifications = true
        if (checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) == PackageManager.PERMISSION_GRANTED) return
        requestPermissions(arrayOf(Manifest.permission.POST_NOTIFICATIONS), NOTIFICATIONS_REQUEST)
    }

    private companion object {
        const val NOTIFICATIONS_REQUEST = 1
    }
}
