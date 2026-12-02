package dev.aguxez.agent_terminal

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.ServiceInfo
import android.graphics.drawable.Icon
import android.media.AudioAttributes
import android.media.AudioDeviceCallback
import android.media.AudioDeviceInfo
import android.media.AudioFocusRequest
import android.media.AudioFormat
import android.media.AudioManager
import android.media.AudioTrack
import android.os.Build
import android.os.Handler
import android.os.IBinder
import android.os.Looper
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
private const val SAMPLE_RATE = 24_000
private const val BYTES_PER_SAMPLE = 2
private const val TRACK_BUFFER_BYTES = SAMPLE_RATE * BYTES_PER_SAMPLE / 2
private const val FULL_BUFFER_PAUSE_MS = 10L

// AudioDeviceInfo types newer than minSdk 26, by value so they compile there;
// Android never renumbers them.
private const val HEARING_AID = 23
private const val BLE_HEADSET = 26
private const val BLE_SPEAKER = 27
private const val BLE_BROADCAST = 30

// Microphone keeps the process and the mic alive; mediaPlayback covers the
// conductor's voice. Both are API 30 constants, inlined at compile time.
private val FOREGROUND_TYPES =
    ServiceInfo.FOREGROUND_SERVICE_TYPE_MICROPHONE or ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PLAYBACK

/// Where voice's audio goes, from the devices the phone has.
internal sealed interface AudioRoute {
    /// Call audio through [device], an AudioDeviceInfo type: the phone's echo
    /// canceller is in the loop, and a headset's own mic is the one that
    /// listens.
    data class Call(val device: Int) : AudioRoute

    /// Headphones that only play, such as Bluetooth A2DP: call audio cannot
    /// reach them, so the answer plays as media and the mic stays the phone's.
    data object Media : AudioRoute
}

/// Call devices in the order voice takes them: a headset with a mic first, so
/// Miguel is heard through it, then anything else on his ears.
private val CALL_ORDER = listOf(
    BLE_HEADSET,
    AudioDeviceInfo.TYPE_BLUETOOTH_SCO,
    AudioDeviceInfo.TYPE_USB_HEADSET,
    AudioDeviceInfo.TYPE_WIRED_HEADSET,
    HEARING_AID,
    AudioDeviceInfo.TYPE_WIRED_HEADPHONES,
    AudioDeviceInfo.TYPE_USB_DEVICE,
)

/// Outputs that play but that call audio does not go to.
private val PLAY_ONLY = setOf(
    AudioDeviceInfo.TYPE_BLUETOOTH_A2DP,
    BLE_SPEAKER,
    BLE_BROADCAST,
    AudioDeviceInfo.TYPE_USB_DEVICE,
)

/// The route for the phone's outputs and the subset of them it offers for
/// call audio. The loudspeaker is only for a phone with nothing else plugged
/// in or paired: whatever Miguel wears gets the answer.
internal fun routeFor(outputs: Collection<Int>, callDevices: Collection<Int>): AudioRoute {
    CALL_ORDER.firstOrNull { it in callDevices }?.let { return AudioRoute.Call(it) }
    if (outputs.any { it in PLAY_ONLY }) return AudioRoute.Media
    return AudioRoute.Call(AudioDeviceInfo.TYPE_BUILTIN_SPEAKER)
}

/// What Android before 12 can steer call audio to: no device picker, only the
/// speakerphone switch, the Bluetooth SCO link, and wired routes it takes on
/// its own.
internal fun legacyCallDevices(outputs: Collection<Int>): List<Int> = outputs.filter {
    it == AudioDeviceInfo.TYPE_BLUETOOTH_SCO ||
        it == AudioDeviceInfo.TYPE_USB_HEADSET ||
        it == AudioDeviceInfo.TYPE_WIRED_HEADSET ||
        it == AudioDeviceInfo.TYPE_WIRED_HEADPHONES
}

/// Milliseconds of audio the speaker still owes: what the track has taken but
/// not played, plus what is still queued behind it.
internal fun pendingMillis(framesWritten: Long, headPosition: Long, queuedBytes: Int, sampleRate: Int): Int {
    if (sampleRate <= 0) return 0
    val inTrack = (framesWritten - headPosition).coerceAtLeast(0L)
    val frames = inTrack + queuedBytes.toLong() / BYTES_PER_SAMPLE
    return (frames * 1000 / sampleRate).toInt()
}

// Voice mode runs while the phone is in a pocket: the notification is what
// keeps Android from killing the process, and its Stop, its swipe and a task
// removal are the only ways back out without opening the app.
class VoiceService : Service() {
    private val main = Handler(Looper.getMainLooper())
    private var live = false
    private var watching = false

    private val devices = object : AudioDeviceCallback() {
        override fun onAudioDevicesAdded(addedDevices: Array<out AudioDeviceInfo>) = recheck()

        override fun onAudioDevicesRemoved(removedDevices: Array<out AudioDeviceInfo>) = recheck()
    }

    private val becomingNoisy = object : BroadcastReceiver() {
        override fun onReceive(context: Context?, intent: Intent?) = recheck()
    }

    private val focusChange = AudioManager.OnAudioFocusChangeListener { change ->
        // Something else wants the phone's audio: a call, a navigation prompt.
        // The route is re-chosen, and a call that now owns the mode ends voice.
        if (change == AudioManager.AUDIOFOCUS_LOSS || change == AudioManager.AUDIOFOCUS_LOSS_TRANSIENT) {
            recheck()
            // A call takes the mode a moment after it takes the focus.
            main.postDelayed({ recheck() }, CALL_MODE_DELAY_MS)
        }
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (intent?.action == STOP_ACTION) {
            VoiceEvents.stopped()
            shutDown()
            return START_NOT_STICKY
        }
        if (!live) boot()
        return START_NOT_STICKY
    }

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onTaskRemoved(rootIntent: Intent?) {
        // The activity and the Flutter engine are gone, and with them the mic
        // and the link: a service that keeps running would only keep a
        // notification saying voice is on.
        VoiceEvents.stopped()
        shutDown()
        super.onTaskRemoved(rootIntent)
    }

    override fun onDestroy() {
        release()
        super.onDestroy()
    }

    private fun boot() {
        if (!goToForeground()) return
        // A call already holds the phone's audio: taking the route would cut
        // Miguel's call, and the answer would be inaudible anyway.
        if (!VoiceRoute.take(this)) {
            VoiceEvents.refused("call")
            shutDown()
            return
        }
        if (!VoicePlayback.open(VoiceRoute.route)) {
            VoiceEvents.noSpeaker()
            shutDown()
            return
        }
        VoicePlayback.onLost = { main.post { playbackLost() } }
        VoiceRoute.requestFocus(this, focusChange)
        watchDevices()
        live = true
        VoiceEvents.started()
    }

    private fun goToForeground(): Boolean {
        val notification = voiceNotification()
        return try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                startForeground(NOTIFICATION_ID, notification, FOREGROUND_TYPES)
            } else {
                startForeground(NOTIFICATION_ID, notification)
            }
            true
        } catch (e: RuntimeException) {
            // API 34 refuses the microphone type when the start came from the
            // background: voice cannot run, so the service does not outlive it.
            Log.w(TAG, "Android refused the voice service", e)
            VoiceEvents.refused("foreground")
            shutDown()
            false
        }
    }

    private fun watchDevices() {
        if (watching) return
        watching = true
        val audio = getSystemService(AudioManager::class.java) ?: return
        audio.registerAudioDeviceCallback(devices, main)
        registerReceiver(becomingNoisy, IntentFilter(AudioManager.ACTION_AUDIO_BECOMING_NOISY))
    }

    /// A device came or went, the focus moved, or the output was pulled: pick
    /// the route again, and end voice if a call owns the audio now.
    private fun recheck() {
        if (!live) return
        if (!VoiceRoute.refresh(this)) {
            VoiceEvents.refused("call")
            shutDown()
            return
        }
        if (!VoicePlayback.follow(VoiceRoute.route)) playbackLost()
    }

    private fun playbackLost() {
        if (!live) return
        VoiceEvents.playbackLost()
        shutDown()
    }

    private fun release() {
        if (watching) {
            watching = false
            getSystemService(AudioManager::class.java)?.unregisterAudioDeviceCallback(devices)
            try {
                unregisterReceiver(becomingNoisy)
            } catch (_: IllegalArgumentException) {
                // It was never registered.
            }
        }
        live = false
        VoicePlayback.onLost = null
        VoicePlayback.close()
        VoiceRoute.release(this)
        stopForeground(STOP_FOREGROUND_REMOVE)
    }

    private fun shutDown() {
        release()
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
        // Android 13 lets the user swipe this away; the swipe has to end voice,
        // or the mic would keep running with nothing on screen saying so.
        val dismiss = PendingIntent.getService(
            this,
            1,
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
            .setDeleteIntent(dismiss)
            .addAction(
                Notification.Action.Builder(
                    Icon.createWithResource(this, R.drawable.ic_stat_voice),
                    "Stop",
                    stop,
                ).build(),
            )
            .build()
    }

    private companion object {
        const val CALL_MODE_DELAY_MS = 1_500L
    }
}

// Voice owns the phone's call audio while it is on: the mode, the device and
// on Android 11 and older the Bluetooth link. The `record` mic is told to leave
// them alone (`manageBluetooth: false`), so only this object picks the route.
// What the phone had before voice is put back when it ends.
internal object VoiceRoute {
    private var modeBefore: Int? = null
    private var focus: AudioFocusRequest? = null
    private var scoStarted = false

    /// Where voice plays now; read after [take] or [refresh].
    @Volatile
    var route: AudioRoute = AudioRoute.Call(AudioDeviceInfo.TYPE_BUILTIN_SPEAKER)
        private set

    /// Takes the phone's audio for voice. False when a call already holds it.
    @Synchronized
    fun take(context: Context): Boolean {
        if (modeBefore != null) return true
        val audio = context.getSystemService(AudioManager::class.java) ?: return true
        val mode = audio.mode
        if (mode == AudioManager.MODE_IN_CALL || mode == AudioManager.MODE_IN_COMMUNICATION) return false
        modeBefore = mode
        choose(audio, mode)
        return true
    }

    /// Picks the route again, for a device that came or went. False when a call
    /// took the audio while voice held it.
    @Synchronized
    fun refresh(context: Context): Boolean {
        val before = modeBefore ?: return true
        val audio = context.getSystemService(AudioManager::class.java) ?: return true
        if (audio.mode == AudioManager.MODE_IN_CALL) return false
        choose(audio, before)
        return true
    }

    @Synchronized
    fun release(context: Context) {
        val before = modeBefore ?: return
        modeBefore = null
        val audio = context.getSystemService(AudioManager::class.java) ?: return
        focus?.let { audio.abandonAudioFocusRequest(it) }
        focus = null
        letGo(audio)
        audio.mode = before
        route = AudioRoute.Call(AudioDeviceInfo.TYPE_BUILTIN_SPEAKER)
    }

    @Synchronized
    fun requestFocus(context: Context, listener: AudioManager.OnAudioFocusChangeListener) {
        if (focus != null) return
        val audio = context.getSystemService(AudioManager::class.java) ?: return
        val request = AudioFocusRequest.Builder(AudioManager.AUDIOFOCUS_GAIN_TRANSIENT)
            .setAudioAttributes(attributesFor(route))
            .setWillPauseWhenDucked(false)
            .setOnAudioFocusChangeListener(listener)
            .build()
        audio.requestAudioFocus(request)
        focus = request
    }

    private fun choose(audio: AudioManager, modeBefore: Int) {
        val outputs = audio.getDevices(AudioManager.GET_DEVICES_OUTPUTS).map { it.type }
        val callDevices = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            audio.availableCommunicationDevices.map { it.type }
        } else {
            legacyCallDevices(outputs)
        }
        val next = routeFor(outputs, callDevices)
        when (next) {
            is AudioRoute.Call -> {
                // The echo canceller and the call device both key off this mode.
                audio.mode = AudioManager.MODE_IN_COMMUNICATION
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                    val device = audio.availableCommunicationDevices.firstOrNull { it.type == next.device }
                    if (device == null || !audio.setCommunicationDevice(device)) {
                        Log.w(TAG, "call audio did not move to device type ${next.device}")
                    }
                } else {
                    legacyPick(audio, next.device)
                }
            }
            AudioRoute.Media -> {
                // Call mode would hold the A2DP link suspended.
                letGo(audio)
                audio.mode = modeBefore
            }
        }
        route = next
    }

    @Suppress("DEPRECATION")
    private fun legacyPick(audio: AudioManager, device: Int) {
        when (device) {
            AudioDeviceInfo.TYPE_BLUETOOTH_SCO -> {
                audio.isSpeakerphoneOn = false
                if (!scoStarted) {
                    audio.startBluetoothSco()
                    audio.isBluetoothScoOn = true
                    scoStarted = true
                }
            }
            AudioDeviceInfo.TYPE_BUILTIN_SPEAKER -> {
                stopSco(audio)
                audio.isSpeakerphoneOn = true
            }
            else -> {
                stopSco(audio)
                audio.isSpeakerphoneOn = false
            }
        }
    }

    private fun letGo(audio: AudioManager) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            audio.clearCommunicationDevice()
        } else {
            stopSco(audio)
            @Suppress("DEPRECATION")
            audio.isSpeakerphoneOn = false
        }
    }

    @Suppress("DEPRECATION")
    private fun stopSco(audio: AudioManager) {
        if (!scoStarted) return
        scoStarted = false
        audio.isBluetoothScoOn = false
        audio.stopBluetoothSco()
    }
}

/// The audio usage voice plays with on a route.
internal fun playbackUsage(route: AudioRoute): Int = when (route) {
    // Voice communication is the stream the echo canceller references, so what
    // plays here is subtracted from the mic.
    is AudioRoute.Call -> AudioAttributes.USAGE_VOICE_COMMUNICATION
    // On headphones there is no echo to cancel, and only media reaches A2DP.
    AudioRoute.Media -> AudioAttributes.USAGE_MEDIA
}

internal fun attributesFor(route: AudioRoute): AudioAttributes = AudioAttributes.Builder()
    .setUsage(playbackUsage(route))
    .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH)
    .build()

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

    // The usage [track] plays with; a route that needs another one gets a new
    // track, since attributes are fixed when a track is built.
    private var usage = 0

    // Bumped by flush(): the rest of a chunk half-written when a barge-in
    // arrives belongs to the answer that was cut off.
    @Volatile
    private var generation = 0

    /// Called once when the track stops taking audio with voice still on.
    @Volatile
    var onLost: (() -> Unit)? = null

    /// Opens the speaker for [route]; false when the phone has no usable audio
    /// output.
    @Synchronized
    fun open(route: AudioRoute): Boolean {
        if (track != null) return follow(route)
        val opened = build(route) ?: return false
        opened.play()
        usage = playbackUsage(route)
        track = opened
        writer = Thread({ drain() }, "voice-playback").also { it.start() }
        return true
    }

    /// Moves playback onto [route]'s kind of audio. What the old track still
    /// held is dropped: a route changes when a headset comes or goes, and the
    /// rest of the answer follows it. False when no new track would open.
    @Synchronized
    fun follow(route: AudioRoute): Boolean {
        val current = track ?: return true
        val wanted = playbackUsage(route)
        if (wanted == usage) return true
        val next = build(route) ?: return false
        next.play()
        synchronized(account) {
            track = next
            usage = wanted
            framesWritten.set(0)
        }
        current.pause()
        current.flush()
        current.release()
        return true
    }

    private fun build(route: AudioRoute): AudioTrack? {
        val buffer = maxOf(
            AudioTrack.getMinBufferSize(
                SAMPLE_RATE,
                AudioFormat.CHANNEL_OUT_MONO,
                AudioFormat.ENCODING_PCM_16BIT,
            ),
            TRACK_BUFFER_BYTES,
        )
        val built = try {
            AudioTrack.Builder()
                .setAudioAttributes(attributesFor(route))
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
        } catch (e: RuntimeException) {
            Log.w(TAG, "no speaker to open", e)
            return null
        }
        if (built.state != AudioTrack.STATE_INITIALIZED) {
            built.release()
            return null
        }
        return built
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
        return pendingMillis(
            framesWritten.get(),
            track.playbackHeadPosition.toLong(),
            queuedBytes.get(),
            SAMPLE_RATE,
        )
    }

    /// Where the speaker's audio goes now, for a recorded session's report.
    /// Nothing that moves every tick: the report is logged when it changes.
    fun route(): org.json.JSONObject? {
        val track = track ?: return null
        return org.json.JSONObject()
            .put("rate", track.sampleRate)
            .put("routed", deviceJson(track.routedDevice))
            .put("underruns", track.underrunCount)
    }

    private fun drain() {
        val self = Thread.currentThread()
        try {
            while (true) {
                val chunk = queue.take()
                val from = generation
                var offset = 0
                while (offset < chunk.size) {
                    // close() interrupts; a writer it ended must not reach the
                    // track a later open() builds.
                    if (self.isInterrupted) return
                    val target = track ?: return
                    val wrote = target.write(chunk, offset, chunk.size - offset, AudioTrack.WRITE_NON_BLOCKING)
                    if (wrote < 0) {
                        // A track follow() swapped out takes nothing more; the
                        // rest of the chunk goes to the new one.
                        if (target !== track) continue
                        // One that fails while voice is on is a speaker Miguel
                        // no longer has.
                        lost()
                        return
                    }
                    if (wrote == 0) {
                        if (from != generation) break
                        // The track's buffer is full and drains as it plays.
                        Thread.sleep(FULL_BUFFER_PAUSE_MS)
                        continue
                    }
                    offset += wrote
                    if (!took(wrote, from, target)) break
                }
                dropRemainder(chunk.size - offset, from)
            }
        } catch (_: InterruptedException) {
            // close() interrupts the writer to end it.
        }
    }

    private fun lost() {
        val callback = onLost ?: return
        onLost = null
        callback()
    }

    /** Counts bytes the track took, or says the flush got there first. */
    private fun took(written: Int, from: Int, target: AudioTrack): Boolean = synchronized(account) {
        if (from != generation) {
            false
        } else {
            // Frames that went to a track since swapped out will never play.
            if (target === track) framesWritten.addAndGet((written / BYTES_PER_SAMPLE).toLong())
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
            "probeStart" -> {
                val path = call.arguments as? String
                if (path == null) {
                    result.error("bad_args", "probeStart takes the path the twin stream is written to", null)
                } else {
                    result.success(VoiceProbe.start(context, path))
                }
            }
            "probeStop" -> result.success(VoiceProbe.stop())
            "probeInfo" -> result.success(VoiceProbe.info(context))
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

// `redil/voice/events`: what the service decides on its own reaches Dart. The
// service runs in the same process, so one sink is all it takes. Every event is
// posted to the main thread, which is where an EventSink may be called.
internal object VoiceEvents : EventChannel.StreamHandler {
    private val main = Handler(Looper.getMainLooper())

    @Volatile
    private var sink: EventChannel.EventSink? = null

    override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
        sink = events
    }

    override fun onCancel(arguments: Any?) {
        sink = null
    }

    fun started() = send("started")

    fun refused(reason: String) = send("refused", reason)

    fun noSpeaker() = send("noSpeaker")

    fun playbackLost() = send("playback")

    fun stopped() = send("stop")

    private fun send(kind: String, reason: String? = null) {
        val event = if (reason == null) mapOf("kind" to kind) else mapOf("kind" to kind, "reason" to reason)
        main.post { sink?.success(event) }
    }
}
