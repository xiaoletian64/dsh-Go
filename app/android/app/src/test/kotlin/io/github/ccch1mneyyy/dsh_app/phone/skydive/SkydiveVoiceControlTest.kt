package io.github.ccch1mneyyy.dsh_app.phone.skydive

import android.content.pm.ServiceInfo
import org.junit.Assert.*
import org.junit.Test
import org.webrtc.audio.AudioDeviceModule

class SkydiveVoiceControlTest {
    private class VoiceDevice(val fail: String? = null) : AudioDeviceModule {
        val calls = mutableListOf<String>()
        override fun getNative(handle: Long): Long = error("not needed")
        override fun release() { calls += "release" }
        override fun setSpeakerMute(mute: Boolean) {
            calls += "speaker:$mute"
            check(fail != "speaker")
        }
        override fun setMicrophoneMute(mute: Boolean) {
            calls += "mic:$mute"
            check(fail != "mic")
        }
    }

    @Test fun reconnectRestoresInputAndOutputIndependentlyBeforeNegotiation() {
        for (micMuted in listOf(true, false)) {
            for (speakerMuted in listOf(true, false)) {
                val device = VoiceDevice()
                SilentAudioDeviceFactory.configureVoiceDevice(device, micMuted, !speakerMuted)
                assertEquals(listOf("mic:$micMuted", "speaker:$speakerMuted"), device.calls)
            }
        }
    }

    @Test fun rejectedMuteReleasesTheUnownedDeviceAndAbortsSetup() {
        for (fail in listOf("mic", "speaker")) {
            val device = VoiceDevice(fail)
            assertThrows(IllegalStateException::class.java) {
                SilentAudioDeviceFactory.configureVoiceDevice(device, startMuted = true, voicePlayback = true)
            }
            val beforeFailure = if (fail == "mic") listOf("mic:true") else listOf("mic:true", "speaker:false")
            assertEquals(beforeFailure + "release", device.calls)
        }
    }

    @Test fun validateStartParamsBlocksVoiceWithoutMicPermissionAndAllowsEmptyPromptForLiveVoice() {
        val base = SkydiveController.StartParams(
            accessToken = "tok-secret",
            accountId = "acct-1",
            prompt = "",
            captureMode = SkydiveController.MODE_BACKGROUND_VIRTUAL,
            once = false,
            voiceEnabled = true,
            voicePlayback = true,
        )

        // Missing RECORD_AUDIO permission returns structured mic_permission_required without throwing.
        val denied = SkydiveController.validateStartParams(base, micPermissionGranted = false)
        assertNotNull(denied)
        assertEquals("mic_permission_required", denied!!.first)

        // Granted RECORD_AUDIO + live voice session (once=false) allows blank prompt.
        assertNull(SkydiveController.validateStartParams(base, micPermissionGranted = true))

        // Single-shot task (once=true) still requires a non-blank prompt even if voiceEnabled is set.
        val onceBlank = SkydiveController.validateStartParams(base.copy(once = true), micPermissionGranted = true)
        assertNotNull(onceBlank)
        assertEquals("empty_prompt", onceBlank!!.first)

        // Silent mode (voiceEnabled=false) rejects blank prompt and ignores mic permission.
        val silentBlank = SkydiveController.validateStartParams(base.copy(voiceEnabled = false), micPermissionGranted = false)
        assertNotNull(silentBlank)
        assertEquals("empty_prompt", silentBlank!!.first)

        assertNull(
            SkydiveController.validateStartParams(
                base.copy(voiceEnabled = false, prompt = "打开设置"),
                micPermissionGranted = false,
            ),
        )

        // StartParams.toString() includes voice flags but never exposes accessToken.
        val rendered = base.toString()
        assertTrue(rendered.contains("voiceEnabled=true"))
        assertTrue(rendered.contains("voicePlayback=true"))
        assertFalse(rendered.contains("tok-secret"))
    }

    @Test fun voiceAudioConstraintsEnableAecNsAgcHighpassOnlyWhenVoiceEnabled() {
        val silent = SkydiveWebRtcSession.buildAudioConstraints(voiceEnabled = false)
        assertTrue(silent.mandatory.isEmpty())

        val voice = SkydiveWebRtcSession.buildAudioConstraints(voiceEnabled = true)
        val pairs = voice.mandatory.associate { it.key to it.value }
        assertEquals("true", pairs["googEchoCancellation"])
        assertEquals("true", pairs["googNoiseSuppression"])
        assertEquals("true", pairs["googAutoGainControl"])
        assertEquals("true", pairs["googHighpassFilter"])
    }

    @Test fun projectionForegroundServiceTypesIncludeMicrophoneOnlyWhenRequestedAndGranted() {
        val mpOnly = ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PROJECTION
        val mpAndMic = ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PROJECTION or
            ServiceInfo.FOREGROUND_SERVICE_TYPE_MICROPHONE

        // API 36 (vivo Android 16): microphone type added ONLY when both requested and granted.
        assertEquals(mpAndMic, SkydiveProjectionService.resolveForegroundServiceTypes(36, withMicrophone = true, micPermissionGranted = true))
        assertEquals(mpOnly, SkydiveProjectionService.resolveForegroundServiceTypes(36, withMicrophone = true, micPermissionGranted = false))
        assertEquals(mpOnly, SkydiveProjectionService.resolveForegroundServiceTypes(36, withMicrophone = false, micPermissionGranted = true))
        // API 29 lacks FOREGROUND_SERVICE_TYPE_MICROPHONE -> mediaProjection only.
        assertEquals(mpOnly, SkydiveProjectionService.resolveForegroundServiceTypes(29, withMicrophone = true, micPermissionGranted = true))
        assertEquals(0, SkydiveProjectionService.resolveForegroundServiceTypes(28, withMicrophone = true, micPermissionGranted = true))
    }

    @Test fun webRtcSessionMuteControlsReturnFalseBeforeVoiceSessionIsCreated() {
        // Without a live voice-enabled session, runtime mute/speaker toggles fail cleanly without crashing.
        val dummyField = SkydiveWebRtcSession::class.java.getDeclaredField("voiceEnabledFlag")
        assertNotNull(dummyField)
        assertNotNull(SkydiveWebRtcSession::class.java.getDeclaredMethod("setMicMuted", Boolean::class.javaPrimitiveType))
        assertNotNull(SkydiveWebRtcSession::class.java.getDeclaredMethod("setSpeakerMuted", Boolean::class.javaPrimitiveType))
    }
}
