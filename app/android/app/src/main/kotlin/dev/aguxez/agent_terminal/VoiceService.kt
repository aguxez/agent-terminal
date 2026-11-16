package dev.aguxez.agent_terminal

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.graphics.drawable.Icon
import android.media.AudioAttributes
import android.media.AudioDeviceInfo
import android.media.AudioFormat
import android.media.AudioManager
import android.media.AudioTrack
import android.os.Build
import android.os.IBinder
import android.util.Log
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicLong

private const val TAG = "VoiceService"
private const val CHANNEL_ID = "voice"
private const val NOTIFICATION_ID = 1
private const val STOP_ACTION = "dev.aguxez.agent_terminal.VOICE_STOP"
private const val STOP_EVENT = "stop"
private const val SAMPLE_RATE = 24_000
private const val BYTES_PER_SAMPLE = 2
private const val TRACK_BUFFER_BYTES = SAMPLE_RATE * BYTES_PER_SAMPLE / 2
private const val FULL_BUFFER_PAUSE_MS = 10L

// AudioDeviceInfo.TYPE_BLE_HEADSET, API 31; the value is stable below it too.
private const val BLE_HEADSET = 26

// Microphone keeps the process and the mic alive; mediaPlayback covers the
// conductor's voice. Both are API 30 constants, inlined at compile time.
private val FOREGROUND_TYPES =
    ServiceInfo.FOREGROUND_SERVICE_TYPE_MICROPHONE or ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PLAYBACK

// Voice mode runs while the phone is in a pocket: the notification is what
// keeps Android from killing the process, and its Stop is the only way back
// out without opening the app.
class VoiceService : Service() {
    override fun onCreate() {
        super.onCreate()
        VoiceRoute.take(this)
        try {
            VoicePlayback.open()
        } catch (e: RuntimeException) {
            // No speaker is a silent voice session, not a reason to lose the
            // service and with it the mic.
            Log.w(TAG, "the speaker did not open", e)
        }
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (intent?.action == STOP_ACTION) {
            VoiceEvents.stopTapped()
            shutDown()
            return START_NOT_STICKY
        }
        goToForeground()
        return START_NOT_STICKY
    }

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onDestroy() {
        VoicePlayback.close()
        VoiceRoute.release(this)
        stopForeground(STOP_FOREGROUND_REMOVE)
        super.onDestroy()
    }

    private fun goToForeground() {
        val notification = voiceNotification()
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                startForeground(NOTIFICATION_ID, notification, FOREGROUND_TYPES)
            } else {
                startForeground(NOTIFICATION_ID, notification)
            }
        } catch (e: RuntimeException) {
            // API 34 refuses the microphone type when the start came from the
            // background: voice cannot run, so the service does not outlive it.
            Log.w(TAG, "Android refused the voice service", e)
            shutDown()
        }
    }

    private fun shutDown() {
        VoicePlayback.close()
        VoiceRoute.release(this)
        stopForeground(STOP_FOREGROUND_REMOVE)
        stopSelf()
    }

    private fun voiceNotification(): Notification {
        val manager = getSystemService(NotificationManager::class.java)
        manager.createNotificationChannel(
            NotificationChannel(CHANNEL_ID, "Voice", NotificationManager.IMPORTANCE_LOW).apply {
                setSound(null, null)
                enableVibration(false)
                setShowBadge(false)
            },
        )
        val stop = PendingIntent.getService(
            this,
            0,
            Intent(this, VoiceService::class.java).setAction(STOP_ACTION),
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
        )
        return Notification.Builder(this, CHANNEL_ID)
            .setSmallIcon(R.drawable.ic_stat_voice)
            .setContentTitle("Redil · Voice on")
            .setOngoing(true)
            .setOnlyAlertOnce(true)
            .setShowWhen(false)
            .setCategory(Notification.CATEGORY_SERVICE)
            .addAction(
                Notification.Action.Builder(
                    Icon.createWithResource(this, R.drawable.ic_stat_voice),
                    "Stop",
                    stop,
                ).build(),
            )
            .build()
    }
}

// Voice-communication audio goes to the earpiece unless told otherwise, and the
// phone is in a hand or on a table, not at an ear: while voice is on it plays
// through the loudspeaker. A headset or Bluetooth device keeps the route
// Android gave it.
internal object VoiceRoute {
    private val HEADSETS = setOf(
        AudioDeviceInfo.TYPE_WIRED_HEADSET,
        AudioDeviceInfo.TYPE_WIRED_HEADPHONES,
        AudioDeviceInfo.TYPE_USB_HEADSET,
        AudioDeviceInfo.TYPE_BLUETOOTH_SCO,
        AudioDeviceInfo.TYPE_BLUETOOTH_A2DP,
        BLE_HEADSET,
    )

    private var modeBefore: Int? = null

    @Synchronized
    fun take(context: Context) {
        if (modeBefore != null) return
        val audio = context.getSystemService(AudioManager::class.java) ?: return
        modeBefore = audio.mode
        // The echo canceller and the communication route both key off this mode.
        audio.mode = AudioManager.MODE_IN_COMMUNICATION
        val outputs = audio.getDevices(AudioManager.GET_DEVICES_OUTPUTS)
        if (outputs.any { it.type in HEADSETS }) return
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            val speaker = audio.availableCommunicationDevices.firstOrNull { it.type == AudioDeviceInfo.TYPE_BUILTIN_SPEAKER }
            if (speaker == null || !audio.setCommunicationDevice(speaker)) Log.w(TAG, "the loudspeaker was not taken")
        } else {
            @Suppress("DEPRECATION")
            audio.isSpeakerphoneOn = true
        }
    }

    @Synchronized
    fun release(context: Context) {
        val before = modeBefore ?: return
        modeBefore = null
        val audio = context.getSystemService(AudioManager::class.java) ?: return
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            audio.clearCommunicationDevice()
        } else {
            @Suppress("DEPRECATION")
            audio.isSpeakerphoneOn = false
        }
        audio.mode = before
    }
}

// The speaker: one streaming AudioTrack per service lifetime, fed from a queue
// on its own thread so an unpaced burst from the host never blocks the
// platform thread.
internal object VoicePlayback {
    private val queue = LinkedBlockingQueue<ByteArray>()
    private val queuedBytes = AtomicInteger()
    private val framesWritten = AtomicLong()

    // The queue's bytes and the track's are one number for Dart, so flushes and
    // the writer's accounting happen under one lock.
    private val account = Any()

    @Volatile
    private var track: AudioTrack? = null

    @Volatile
    private var writer: Thread? = null

    // Bumped by flush(): the rest of a chunk half-written when a barge-in
    // arrives belongs to the answer that was cut off.
    @Volatile
    private var generation = 0

    @Synchronized
    fun open() {
        if (track != null) return
        val buffer = maxOf(
            AudioTrack.getMinBufferSize(
                SAMPLE_RATE,
                AudioFormat.CHANNEL_OUT_MONO,
                AudioFormat.ENCODING_PCM_16BIT,
            ),
            TRACK_BUFFER_BYTES,
        )
        val opened = AudioTrack.Builder()
            .setAudioAttributes(
                AudioAttributes.Builder()
                    // Voice communication is the stream the echo canceller
                    // references, so what plays here is subtracted from the mic.
                    .setUsage(AudioAttributes.USAGE_VOICE_COMMUNICATION)
                    .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH)
                    .build(),
            )
            .setAudioFormat(
                AudioFormat.Builder()
                    .setEncoding(AudioFormat.ENCODING_PCM_16BIT)
                    .setSampleRate(SAMPLE_RATE)
                    .setChannelMask(AudioFormat.CHANNEL_OUT_MONO)
                    .build(),
            )
            .setTransferMode(AudioTrack.MODE_STREAM)
            .setBufferSizeInBytes(buffer)
            .build()
        opened.play()
        track = opened
        writer = Thread({ drain(opened) }, "voice-playback").also { it.start() }
    }

    @Synchronized
    fun close() {
        writer?.interrupt()
        writer = null
        var closing: AudioTrack? = null
        synchronized(account) {
            generation++
            queue.clear()
            queuedBytes.set(0)
            framesWritten.set(0)
            closing = track
            track = null
        }
        closing?.run {
            pause()
            flush()
            release()
        }
    }

    fun play(pcm: ByteArray) {
        if (pcm.isEmpty()) return
        synchronized(account) {
            // Voice is off: there is no speaker to play through, and starting
            // one outside the foreground service is how a process gets killed
            // mid-word. The check is inside the lock so a concurrent close
            // cannot leave stale audio behind for the next session.
            if (track == null) return
            queuedBytes.addAndGet(pcm.size)
            queue.put(pcm)
        }
    }

    fun flush() {
        val track = track ?: return
        synchronized(account) {
            generation++
            queue.clear()
            queuedBytes.set(0)
            framesWritten.set(0)
        }
        track.pause()
        track.flush()
        track.play()
    }

    fun pendingMs(): Int {
        val track = track ?: return 0
        val inTrack = (framesWritten.get() - track.playbackHeadPosition.toLong()).coerceAtLeast(0L)
        val frames = inTrack + queuedBytes.get().toLong() / BYTES_PER_SAMPLE
        return (frames * 1000 / SAMPLE_RATE).toInt()
    }

    private fun drain(track: AudioTrack) {
        try {
            while (true) {
                val chunk = queue.take()
                val from = generation
                var offset = 0
                while (offset < chunk.size) {
                    val wrote = track.write(chunk, offset, chunk.size - offset, AudioTrack.WRITE_NON_BLOCKING)
                    // A released track takes nothing more; the rest is noise
                    // nobody can hear.
                    if (wrote < 0) return
                    if (wrote == 0) {
                        if (from != generation) break
                        // The track's buffer is full and drains as it plays.
                        Thread.sleep(FULL_BUFFER_PAUSE_MS)
                        continue
                    }
                    offset += wrote
                    if (!took(wrote, from)) break
                }
                dropRemainder(chunk.size - offset, from)
            }
        } catch (_: InterruptedException) {
            // close() interrupts the writer to end it.
        }
    }

    /** Counts bytes the track took, or says the flush got there first. */
    private fun took(written: Int, from: Int): Boolean = synchronized(account) {
        if (from != generation) {
            false
        } else {
            framesWritten.addAndGet((written / BYTES_PER_SAMPLE).toLong())
            queuedBytes.addAndGet(-written)
            true
        }
    }

    private fun dropRemainder(bytes: Int, from: Int) {
        if (bytes <= 0) return
        synchronized(account) {
            // A flush already took the whole chunk's bytes off the count.
            if (from == generation) queuedBytes.addAndGet(-bytes)
        }
    }
}

// `redil/voice`: what Dart calls. Everything here runs on the platform thread,
// so play only hands the bytes to the writer.
internal class VoiceLink(private val context: Context) {
    fun handle(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "start" -> start(result)
            "stop" -> {
                VoicePlayback.close()
                context.stopService(Intent(context, VoiceService::class.java))
                result.success(null)
            }
            "play" -> {
                val pcm = call.arguments as? ByteArray
                if (pcm == null) {
                    result.error("bad_args", "play takes the PCM16 samples as a Uint8List", null)
                } else {
                    VoicePlayback.play(pcm)
                    result.success(null)
                }
            }
            "flush" -> {
                VoicePlayback.flush()
                result.success(null)
            }
            "pending" -> result.success(VoicePlayback.pendingMs())
            else -> result.notImplemented()
        }
    }

    private fun start(result: MethodChannel.Result) {
        try {
            context.startForegroundService(Intent(context, VoiceService::class.java))
            result.success(null)
        } catch (e: IllegalStateException) {
            // ForegroundServiceStartNotAllowedException: the app was not in
            // front, and Android does not let voice start from behind.
            result.error("refused", e.message ?: "Android refused the voice service", null)
        }
    }
}

// `redil/voice/events`: the notification's Stop reaches Dart. The service runs
// in the same process, so one sink is all it takes.
internal object VoiceEvents : EventChannel.StreamHandler {
    @Volatile
    private var sink: EventChannel.EventSink? = null

    override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
        sink = events
    }

    override fun onCancel(arguments: Any?) {
        sink = null
    }

    fun stopTapped() {
        sink?.success(STOP_EVENT)
    }
}
