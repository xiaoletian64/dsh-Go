package io.github.ccch1mneyyy.dsh_app.phone

import org.junit.Assert.*
import org.junit.Test

class CompanionScreenSourceTest {
    @Test fun aConnectedAndroid11ReaderRetiresCurrentAndLateProjectionConsents() {
        assertTrue(companionProjectionAllowed(30, connected = false, active = true))
        for (sdk in listOf(30, 34, 36)) {
            assertTrue(companionAccessibilitySupported(sdk))
            assertFalse(companionProjectionAllowed(sdk, connected = true, active = true))
            assertFalse(companionProjectionAllowed(sdk, connected = false, active = false))
        }
    }

    @Test fun anOlderAccessibilityConnectionCannotReplaceAnAuthorizedProjection() {
        assertFalse(companionAccessibilitySupported(29))
        assertTrue(companionProjectionAllowed(29, connected = true, active = true))
        assertFalse(companionProjectionAllowed(29, connected = true, active = false))
    }
}
