package io.github.ccch1mneyyy.dsh_app.phone

import org.junit.Assert.*
import org.junit.Test

class PhoneScreenshotLabelsTest {
    private val key = "screenshotLabelsEnabled"

    @Test fun oldPreferencesKeepLabelsAndAUserChoiceSurvivesPartialUpdates() {
        val initial = PhonePolicies.fromMap(mapOf("confirmMode" to "task", "autoDismissEnabled" to false))
        assertTrue(initial.screenshotLabelsEnabled)
        val hidden = checkNotNull(PhonePolicies.update(mapOf(key to false), initial) { true })
        assertEquals(initial.copy(screenshotLabelsEnabled = false), hidden)
        assertEquals(hidden, PhonePolicies.fromMap(hidden.toMap()))
        assertFalse(PhonePolicies.fromMap(mapOf("confirmMode" to "ask"), hidden).screenshotLabelsEnabled)
        assertEquals(initial, PhonePolicies.fromMap(mapOf(key to true), hidden))
    }

    @Test fun changingLabelsDoesNotAllowAnUnlockDuringAnActiveTask() {
        val edit = mapOf(key to false, "unlocks" to mapOf("ownApp" to true))
        assertNull(PhonePolicies.update(edit, PhonePolicies()) { true })
    }
}
