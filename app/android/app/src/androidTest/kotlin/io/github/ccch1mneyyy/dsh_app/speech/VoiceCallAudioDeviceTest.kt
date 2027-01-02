@file:Suppress("DEPRECATION")

package io.github.ccch1mneyyy.dsh_app.speech

import android.Manifest
import android.content.pm.PackageManager
import android.media.AudioManager
import android.os.Build
import android.test.ActivityInstrumentationTestCase2
import com.cloudwebrtc.webrtc.audio.AudioSwitchManager
import io.github.ccch1mneyyy.dsh_app.MainActivity

class VoiceCallAudioDeviceTest : ActivityInstrumentationTestCase2<MainActivity>(MainActivity::class.java) {
    fun testTheAppCanRouteCallsButRemoteDoesNotSwitchTheAudioDevice() {
        val host = activity
        instrumentation.waitForIdleSync()
        assertEquals(PackageManager.PERMISSION_GRANTED, host.checkSelfPermission(Manifest.permission.MODIFY_AUDIO_SETTINGS))
        val audio = checkNotNull(host.getSystemService(AudioManager::class.java))
        val remote = checkNotNull(AudioSwitchManager.instance)
        val mode = audio.mode
        fun route() = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) audio.communicationDevice?.id else audio.isSpeakerphoneOn
        val before = route()
        try {
            instrumentation.runOnMainSync { remote.start() }
            instrumentation.waitForIdleSync()
            assertEquals(mode, audio.mode)
            assertEquals(before, route())
        } finally {
            instrumentation.runOnMainSync { remote.stop() }
        }
    }
}
