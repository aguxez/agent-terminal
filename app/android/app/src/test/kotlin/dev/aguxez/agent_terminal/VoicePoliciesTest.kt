package dev.aguxez.agent_terminal

import android.media.AudioDeviceInfo
import org.junit.Assert.assertEquals
import org.junit.Test

/// The two decisions VoiceService makes that need no phone: where voice's audio
/// goes, and how much of it the speaker still owes.
class VoicePoliciesTest {
    @Test
    fun `a phone on its own plays through the loudspeaker`() {
        assertEquals(AudioRoute.Speaker, routeFor(listOf(AudioDeviceInfo.TYPE_BUILTIN_SPEAKER)))
        assertEquals(AudioRoute.Speaker, routeFor(emptyList()))
    }

    @Test
    fun `a headset with a microphone keeps its route`() {
        assertEquals(AudioRoute.Keep, routeFor(listOf(AudioDeviceInfo.TYPE_WIRED_HEADSET)))
        assertEquals(AudioRoute.Keep, routeFor(listOf(AudioDeviceInfo.TYPE_USB_HEADSET)))
        assertEquals(AudioRoute.Keep, routeFor(listOf(AudioDeviceInfo.TYPE_BLUETOOTH_SCO)))
        assertEquals(AudioRoute.Keep, routeFor(listOf(26)))
    }

    @Test
    fun `bluetooth streaming alone is not a two-way route`() {
        assertEquals(AudioRoute.Speaker, routeFor(listOf(AudioDeviceInfo.TYPE_BLUETOOTH_A2DP)))
        assertEquals(
            AudioRoute.Speaker,
            routeFor(listOf(AudioDeviceInfo.TYPE_BUILTIN_SPEAKER, AudioDeviceInfo.TYPE_BLUETOOTH_A2DP)),
        )
    }

    @Test
    fun `a call headset wins over streaming`() {
        assertEquals(
            AudioRoute.Keep,
            routeFor(
                listOf(
                    AudioDeviceInfo.TYPE_BLUETOOTH_A2DP,
                    AudioDeviceInfo.TYPE_BUILTIN_SPEAKER,
                    AudioDeviceInfo.TYPE_BLUETOOTH_SCO,
                ),
            ),
        )
    }

    @Test
    fun `plain headphones keep the route too, so the answer does not blast out`() {
        assertEquals(AudioRoute.Keep, routeFor(listOf(AudioDeviceInfo.TYPE_WIRED_HEADPHONES)))
    }

    @Test
    fun `unplugging the headset sends voice back to the loudspeaker`() {
        assertEquals(AudioRoute.Keep, routeFor(listOf(AudioDeviceInfo.TYPE_WIRED_HEADSET)))
        assertEquals(AudioRoute.Speaker, routeFor(listOf(AudioDeviceInfo.TYPE_BUILTIN_SPEAKER)))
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
