package dev.aguxez.agent_terminal

import android.annotation.SuppressLint
import android.content.Context
import android.media.AudioDeviceInfo
import android.media.AudioFormat
import android.media.AudioManager
import android.media.AudioRecord
import android.media.AudioRecordingConfiguration
import android.media.MediaRecorder
import android.media.audiofx.AcousticEchoCanceler
import android.media.audiofx.AudioEffect
import android.media.audiofx.AutomaticGainControl
import android.media.audiofx.NoiseSuppressor
import android.os.Build
import android.util.Log
import java.io.File
import java.io.FileOutputStream
import java.util.concurrent.atomic.AtomicLong
import org.json.JSONArray
import org.json.JSONObject

private const val TAG = "VoiceProbe"
private const val PROBE_RATE = 16_000

// The names a reader needs; any other type is still reported by its number.
private val DEVICE_NAMES = mapOf(
    AudioDeviceInfo.TYPE_BUILTIN_EARPIECE to "earpiece",
    AudioDeviceInfo.TYPE_BUILTIN_SPEAKER to "speaker",
    AudioDeviceInfo.TYPE_WIRED_HEADSET to "wired_headset",
    AudioDeviceInfo.TYPE_WIRED_HEADPHONES to "wired_headphones",
    AudioDeviceInfo.TYPE_BLUETOOTH_SCO to "bluetooth_sco",
    AudioDeviceInfo.TYPE_BLUETOOTH_A2DP to "bluetooth_a2dp",
    AudioDeviceInfo.TYPE_BUILTIN_MIC to "builtin_mic",
    AudioDeviceInfo.TYPE_TELEPHONY to "telephony",
    AudioDeviceInfo.TYPE_USB_DEVICE to "usb_device",
    AudioDeviceInfo.TYPE_USB_HEADSET to "usb_headset",
    23 to "hearing_aid",
    26 to "ble_headset",
    27 to "ble_speaker",
)

private val SOURCE_NAMES = mapOf(
    MediaRecorder.AudioSource.DEFAULT to "default",
    MediaRecorder.AudioSource.MIC to "mic",
    MediaRecorder.AudioSource.CAMCORDER to "camcorder",
    MediaRecorder.AudioSource.VOICE_RECOGNITION to "voice_recognition",
    MediaRecorder.AudioSource.VOICE_COMMUNICATION to "voice_communication",
    MediaRecorder.AudioSource.UNPROCESSED to "unprocessed",
    MediaRecorder.AudioSource.VOICE_PERFORMANCE to "voice_performance",
)

internal fun deviceJson(device: AudioDeviceInfo?): Any {
    if (device == null) return JSONObject.NULL
    return JSONObject()
        .put("type", device.type)
        .put("name", DEVICE_NAMES[device.type] ?: "type_${device.type}")
        .put("product", device.productName?.toString() ?: "")
        .put("rates", JSONArray(device.sampleRates.toList()))
        .put("channels", JSONArray(device.channelCounts.toList()))
}

// The diagnostic side of a recorded voice session (opt-in): the
// mic a second time through a source Android does not run its call processing
// on, and a report of what the phone's audio is routed through. Nothing here
// runs in a session that was not armed for recording.
internal object VoiceProbe {
    private var record: AudioRecord? = null
    private var reader: Thread? = null
    private var source = -1

    @Volatile
    private var running = false
    private val frames = AtomicLong()

    /// Opens the twin stream into [path]. Never throws: what Android refused
    /// is the answer.
    @SuppressLint("MissingPermission")
    @Synchronized
    fun start(context: Context, path: String): String {
        stopLocked()
        val audio = context.getSystemService(AudioManager::class.java)
        val unprocessed = audio?.getProperty(AudioManager.PROPERTY_SUPPORT_AUDIO_SOURCE_UNPROCESSED) == "true"
        // Voice recognition is the documented fallback: no echo canceller, no
        // noise suppression, no gain control where the phone honours it.
        val wanted = if (unprocessed) MediaRecorder.AudioSource.UNPROCESSED else MediaRecorder.AudioSource.VOICE_RECOGNITION
        val answer = JSONObject().put("unprocessed_supported", unprocessed).put("source", SOURCE_NAMES[wanted] ?: "$wanted")
        val minimum = AudioRecord.getMinBufferSize(PROBE_RATE, AudioFormat.CHANNEL_IN_MONO, AudioFormat.ENCODING_PCM_16BIT)
        if (minimum <= 0) return answer.put("opened", false).put("error", "no buffer size for $PROBE_RATE Hz mono: $minimum").toString()
        val opened = try {
            AudioRecord.Builder()
                .setAudioSource(wanted)
                .setAudioFormat(
                    AudioFormat.Builder()
                        .setEncoding(AudioFormat.ENCODING_PCM_16BIT)
                        .setSampleRate(PROBE_RATE)
                        .setChannelMask(AudioFormat.CHANNEL_IN_MONO)
                        .build(),
                )
                .setBufferSizeInBytes(maxOf(minimum, PROBE_RATE * 2))
                .build()
        } catch (e: RuntimeException) {
            return answer.put("opened", false).put("error", e.toString()).toString()
        }
        if (opened.state != AudioRecord.STATE_INITIALIZED) {
            opened.release()
            return answer.put("opened", false).put("error", "the recorder did not initialise").toString()
        }
        val file = try {
            FileOutputStream(File(path))
        } catch (e: java.io.IOException) {
            opened.release()
            return answer.put("opened", false).put("error", e.toString()).toString()
        }
        try {
            opened.startRecording()
        } catch (e: RuntimeException) {
            opened.release()
            file.close()
            return answer.put("opened", false).put("error", e.toString()).toString()
        }
        if (opened.recordingState != AudioRecord.RECORDSTATE_RECORDING) {
            opened.release()
            file.close()
            return answer.put("opened", false).put("error", "the recorder did not start").toString()
        }
        record = opened
        source = wanted
        frames.set(0)
        running = true
        reader = Thread({ drain(opened, file) }, "voice-probe").also { it.start() }
        return answer
            .put("opened", true)
            .put("session", opened.audioSessionId)
            .put("rate", opened.sampleRate)
            .put("routed", deviceJson(opened.routedDevice))
            .toString()
    }

    @Synchronized
    fun stop(): String {
        val was = record != null
        stopLocked()
        return JSONObject().put("was_open", was).put("frames", frames.get()).toString()
    }

    private fun stopLocked() {
        running = false
        reader?.join(1_000)
        reader = null
        record?.run {
            try {
                stop()
            } catch (_: IllegalStateException) {
                // It never started.
            }
            release()
        }
        record = null
    }

    private fun drain(record: AudioRecord, file: FileOutputStream) {
        val buffer = ByteArray(PROBE_RATE * 2 / 10)
        try {
            file.use { out ->
                while (running) {
                    val read = record.read(buffer, 0, buffer.size)
                    if (read < 0) {
                        Log.w(TAG, "the twin stream ended: $read")
                        return
                    }
                    out.write(buffer, 0, read)
                    frames.addAndGet((read / 2).toLong())
                }
            }
        } catch (e: java.io.IOException) {
            Log.w(TAG, "the twin stream could not be written", e)
        }
    }

    /// What the phone's audio is doing now, for the recording's event log.
    @Synchronized
    fun info(context: Context): String {
        val out = JSONObject()
            .put("sdk", Build.VERSION.SDK_INT)
            .put("model", "${Build.MANUFACTURER} ${Build.MODEL}")
        val audio = context.getSystemService(AudioManager::class.java) ?: return out.put("error", "no audio manager").toString()
        out.put("mode", audio.mode)
            .put("sco_on", audio.isBluetoothScoOn)
            .put("output_rate", audio.getProperty(AudioManager.PROPERTY_OUTPUT_SAMPLE_RATE))
            .put("output_frames", audio.getProperty(AudioManager.PROPERTY_OUTPUT_FRAMES_PER_BUFFER))
            .put("unprocessed_supported", audio.getProperty(AudioManager.PROPERTY_SUPPORT_AUDIO_SOURCE_UNPROCESSED))
            .put("aec_available", AcousticEchoCanceler.isAvailable())
            .put("ns_available", NoiseSuppressor.isAvailable())
            .put("agc_available", AutomaticGainControl.isAvailable())
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            out.put("communication_device", deviceJson(audio.communicationDevice))
        } else {
            @Suppress("DEPRECATION")
            out.put("speakerphone", audio.isSpeakerphoneOn)
        }
        out.put("outputs", JSONArray(audio.getDevices(AudioManager.GET_DEVICES_OUTPUTS).map { deviceJson(it) }))
        out.put("inputs", JSONArray(audio.getDevices(AudioManager.GET_DEVICES_INPUTS).map { deviceJson(it) }))
        out.put("recordings", JSONArray(audio.activeRecordingConfigurations.map { recordingJson(it) }))
        out.put("speaker", VoicePlayback.route() ?: JSONObject.NULL)
        out.put("twin", JSONObject().put("open", record != null).put("session", record?.audioSessionId ?: JSONObject.NULL))
        return out.toString()
    }

    private fun recordingJson(config: AudioRecordingConfiguration): JSONObject {
        val out = JSONObject()
            .put("session", config.clientAudioSessionId)
            .put("source", SOURCE_NAMES[config.clientAudioSource] ?: "${config.clientAudioSource}")
            .put("device", deviceJson(config.audioDevice))
            .put("client_rate", config.clientFormat.sampleRate)
            .put("client_channels", config.clientFormat.channelCount)
            .put("device_rate", config.format.sampleRate)
            .put("device_channels", config.format.channelCount)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            out.put("silenced", config.isClientSilenced)
                .put("effects", JSONArray(config.effects.map { effectName(it) }))
                .put("client_effects", JSONArray(config.clientEffects.map { effectName(it) }))
        }
        return out
    }

    private fun effectName(effect: AudioEffect.Descriptor): String = when (effect.type) {
        AudioEffect.EFFECT_TYPE_AEC -> "aec"
        AudioEffect.EFFECT_TYPE_NS -> "ns"
        AudioEffect.EFFECT_TYPE_AGC -> "agc"
        else -> effect.name
    }
}
