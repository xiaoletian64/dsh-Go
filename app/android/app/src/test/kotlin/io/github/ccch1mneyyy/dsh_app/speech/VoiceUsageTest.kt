package io.github.ccch1mneyyy.dsh_app.speech

import android.media.AudioAttributes
import android.media.AudioDeviceInfo
import android.media.AudioManager
import org.junit.Assert.assertEquals
import org.junit.Test

class VoiceUsageTest {
    @Test fun androidEightOnlyForcesMediaKeysOutsideCalls() {
        for (api in 26..27) {
            assertEquals(AudioManager.STREAM_MUSIC, volumeKeyStream(api, inCall = false))
            assertEquals(AudioManager.USE_DEFAULT_STREAM_TYPE, volumeKeyStream(api, inCall = true))
        }
        assertEquals(null, volumeKeyStream(28, inCall = false))
        assertEquals(null, volumeKeyStream(35, inCall = true))
    }

    @Test fun aManualSpeakerSwitchOverridesTheHeadsetOnlyWhenRequested() {
        val speaker = AudioDeviceInfo.TYPE_BUILTIN_SPEAKER
        val earpiece = AudioDeviceInfo.TYPE_BUILTIN_EARPIECE
        val headset = AudioDeviceInfo.TYPE_BLUETOOTH_SCO
        assertEquals(headset, callOutputType(loud = true, manual = false, headset = headset))
        assertEquals(speaker, callOutputType(loud = true, manual = true, headset = headset))
        assertEquals(headset, callOutputType(loud = false, manual = true, headset = headset))
        assertEquals(earpiece, callOutputType(loud = false, manual = true, headset = null))
        assertEquals(speaker, callOutputType(loud = true, manual = false, headset = null))
    }

    @Test fun onlySuccessfulRoutesChangeTheOutputBeforeTheDeviceCallback() {
        val speaker = AudioDeviceInfo.TYPE_BUILTIN_SPEAKER
        val ear = AudioDeviceInfo.TYPE_BUILTIN_EARPIECE
        val headset = AudioDeviceInfo.TYPE_BLUETOOTH_SCO
        assertEquals(true, speakerAfterRoute(false, speaker) { ear })
        assertEquals(false, speakerAfterRoute(true, ear) { speaker })
        assertEquals(false, speakerAfterRoute(true, headset) { speaker })
        // Device unavailable, rejected, or replaced while switching.
        assertEquals(true, speakerAfterRoute(false, null) { speaker })
        assertEquals(false, speakerAfterRoute(true, null) { headset })
        assertEquals(true, speakerAfterRoute(true, null) { null })
        assertEquals(false, speakerAfterRoute(false, null) { null })
    }

    @Test fun onlyTheActiveEarpieceCallUsesVoiceVolume() {
        assertEquals(AudioAttributes.USAGE_VOICE_COMMUNICATION, voiceUsage(forCall = true, active = true, speaker = false))
        assertEquals(AudioAttributes.USAGE_MEDIA, voiceUsage(forCall = true, active = true, speaker = true))
        // A different reader, or an old sentence delivered after hangup, must stay on media.
        assertEquals(AudioAttributes.USAGE_MEDIA, voiceUsage(forCall = false, active = true, speaker = false))
        assertEquals(AudioAttributes.USAGE_MEDIA, voiceUsage(forCall = true, active = false, speaker = false))
        assertEquals(AudioAttributes.USAGE_MEDIA, voiceUsage(forCall = false, active = false, speaker = false))
    }
}
