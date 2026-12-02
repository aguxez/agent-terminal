package dev.aguxez.agent_terminal

import android.media.AudioAttributes
import android.media.AudioDeviceInfo
import org.junit.Assert.assertEquals
import org.junit.Test

/// The decisions VoiceService makes that need no phone: where voice's audio
/// goes, what kind of audio it plays as, and how much the speaker still owes.
class VoicePoliciesTest {
    private val speaker = AudioDeviceInfo.TYPE_BUILTIN_SPEAKER
    private val earpiece = AudioDeviceInfo.TYPE_BUILTIN_EARPIECE
    private val a2dp = AudioDeviceInfo.TYPE_BLUETOOTH_A2DP
    private val sco = AudioDeviceInfo.TYPE_BLUETOOTH_SCO
    private val bleHeadset = 26
    private val bleSpeaker = 27
    private val hearingAid = 23

    @Test
    fun `a phone on its own plays through the loudspeaker`() {
        assertEquals(AudioRoute.Call(speaker), routeFor(listOf(speaker, earpiece), listOf(speaker, earpiece)))
        assertEquals(AudioRoute.Call(speaker), routeFor(emptyList(), emptyList()))
    }

    @Test
    fun `a headset with a microphone carries the call, mic included`() {
        for (headset in listOf(AudioDeviceInfo.TYPE_WIRED_HEADSET, AudioDeviceInfo.TYPE_USB_HEADSET, sco, bleHeadset)) {
            assertEquals(AudioRoute.Call(headset), routeFor(listOf(speaker, headset), listOf(speaker, earpiece, headset)))
        }
    }

    @Test
    fun `bluetooth headphones that only stream play the answer as media`() {
        assertEquals(AudioRoute.Media, routeFor(listOf(speaker, a2dp), listOf(speaker, earpiece)))
        assertEquals(AudioRoute.Media, routeFor(listOf(speaker, bleSpeaker), listOf(speaker, earpiece)))
    }

    @Test
    fun `earbuds offering both profiles are used as a headset, so their mic listens`() {
        assertEquals(AudioRoute.Call(sco), routeFor(listOf(speaker, a2dp, sco), listOf(speaker, earpiece, sco)))
    }

    @Test
    fun `LE audio wins over classic bluetooth on the same earbuds`() {
        assertEquals(
            AudioRoute.Call(bleHeadset),
            routeFor(listOf(speaker, a2dp, sco, bleHeadset), listOf(speaker, sco, bleHeadset)),
        )
    }

    @Test
    fun `a headset wins over other headphones`() {
        assertEquals(
            AudioRoute.Call(sco),
            routeFor(
                listOf(speaker, AudioDeviceInfo.TYPE_WIRED_HEADPHONES, sco),
                listOf(speaker, AudioDeviceInfo.TYPE_WIRED_HEADPHONES, sco),
            ),
        )
    }

    @Test
    fun `plain wired headphones and hearing aids take call audio, so the answer does not blast out`() {
        val wired = AudioDeviceInfo.TYPE_WIRED_HEADPHONES
        assertEquals(AudioRoute.Call(wired), routeFor(listOf(speaker, wired), listOf(speaker, wired)))
        assertEquals(AudioRoute.Call(hearingAid), routeFor(listOf(speaker, hearingAid), listOf(speaker, hearingAid)))
    }

    @Test
    fun `a USB dongle plays as media when the phone will not route a call to it`() {
        val usb = AudioDeviceInfo.TYPE_USB_DEVICE
        assertEquals(AudioRoute.Call(usb), routeFor(listOf(speaker, usb), listOf(speaker, usb)))
        assertEquals(AudioRoute.Media, routeFor(listOf(speaker, usb), listOf(speaker)))
    }

    @Test
    fun `unplugging the headset sends voice back to the loudspeaker`() {
        val headset = AudioDeviceInfo.TYPE_WIRED_HEADSET
        assertEquals(AudioRoute.Call(headset), routeFor(listOf(speaker, headset), listOf(speaker, headset)))
        assertEquals(AudioRoute.Call(speaker), routeFor(listOf(speaker), listOf(speaker)))
    }

    @Test
    fun `before Android 12 only the routes the old switches reach count as call devices`() {
        val outputs = listOf(speaker, earpiece, a2dp, sco, AudioDeviceInfo.TYPE_USB_DEVICE, hearingAid)
        assertEquals(listOf(sco), legacyCallDevices(outputs))
        assertEquals(AudioRoute.Call(sco), routeFor(outputs, legacyCallDevices(outputs)))
        assertEquals(AudioRoute.Media, routeFor(listOf(speaker, a2dp), legacyCallDevices(listOf(speaker, a2dp))))
    }

    @Test
    fun `call audio plays as voice communication and headphone-only audio as media`() {
        assertEquals(AudioAttributes.USAGE_VOICE_COMMUNICATION, playbackUsage(AudioRoute.Call(speaker)))
        assertEquals(AudioAttributes.USAGE_VOICE_COMMUNICATION, playbackUsage(AudioRoute.Call(sco)))
        assertEquals(AudioAttributes.USAGE_MEDIA, playbackUsage(AudioRoute.Media))
    }

    @Test
    fun `queued audio is owed in milliseconds, at 20 ms per 480 samples`() {
        // 480 frames is one 20 ms packet at 24 kHz, 960 bytes of PCM16.
        assertEquals(20, pendingMillis(framesWritten = 0, headPosition = 0, queuedBytes = 960, sampleRate = 24_000))
        assertEquals(40, pendingMillis(framesWritten = 0, headPosition = 0, queuedBytes = 1_920, sampleRate = 24_000))
    }

    @Test
    fun `audio the track has played is no longer owed`() {
        assertEquals(0, pendingMillis(framesWritten = 480, headPosition = 480, queuedBytes = 0, sampleRate = 24_000))
        assertEquals(
            10,
            pendingMillis(framesWritten = 480, headPosition = 240, queuedBytes = 0, sampleRate = 24_000),
        )
    }

    @Test
    fun `the track and the queue count together`() {
        assertEquals(
            40,
            pendingMillis(framesWritten = 960, headPosition = 480, queuedBytes = 960, sampleRate = 24_000),
        )
    }

    @Test
    fun `a head position from before a flush is not negative audio`() {
        assertEquals(20, pendingMillis(framesWritten = 0, headPosition = 9_000, queuedBytes = 960, sampleRate = 24_000))
    }
}
