package io.github.ccch1mneyyy.dsh_app.companion

import android.content.ActivityNotFoundException
import android.content.Context
import android.content.ContextWrapper
import android.content.Intent
import android.content.SharedPreferences
import android.provider.Settings
import android.test.AndroidTestCase
import java.util.UUID

@Suppress("DEPRECATION")
class CompanionAssistantSettingsTest : AndroidTestCase() {
    private val prefsName = "assistant-test-" + UUID.randomUUID()
    private val calls = mutableListOf<String?>()
    private fun isolated(defaultAppsAvailable: Boolean = true) = object : ContextWrapper(context) {
        override fun getSharedPreferences(name: String, mode: Int): SharedPreferences =
            super.getSharedPreferences(prefsName, Context.MODE_PRIVATE)
        override fun startActivity(intent: Intent) {
            calls += intent.action
            if (intent.action == Settings.ACTION_VOICE_INPUT_SETTINGS) throw SecurityException()
            if (!defaultAppsAvailable) throw ActivityNotFoundException()
        }
    }

    override fun tearDown() {
        try {
            CompanionAssistant.stagePage(null)
            context.deleteSharedPreferences(prefsName)
        } finally {
            super.tearDown()
        }
    }

    fun testBlockedVoiceSettingsCanUseDefaultApps() {
        assertTrue(CompanionAssistant.openSettings(isolated()))
        assertEquals(listOf(Settings.ACTION_VOICE_INPUT_SETTINGS, Settings.ACTION_MANAGE_DEFAULT_APPS_SETTINGS), calls)
    }

    fun testBothSettingsUnavailableGiveAManualFallback() {
        assertFalse(CompanionAssistant.openSettings(isolated(false)))
        assertEquals(2, calls.size)
    }

    fun testTurningSharingOffDiscardsAnUnconsumedPage() {
        val app = isolated()
        CompanionAssistant.setSharePage(app, true)
        val id = CompanionAssistant.stagePage("example")
        CompanionAssistant.setSharePage(app, false)
        assertNull(CompanionAssistant.takePage(id))
    }
}
