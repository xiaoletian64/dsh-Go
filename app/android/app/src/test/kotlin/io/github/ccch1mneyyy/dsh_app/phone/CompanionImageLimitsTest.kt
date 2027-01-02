package io.github.ccch1mneyyy.dsh_app.phone

import org.junit.Assert.*
import org.junit.Test

class CompanionImageLimitsTest {
    @Test fun highDetailRequiresBothAnOptInAndAnExplicitModelBudget() {
        val normal = CompanionImageLimits(512, 1024 * 1024)
        assertEquals(normal, CompanionImageLimits.read(null, false))
        assertEquals(normal, CompanionImageLimits.read(mapOf("image" to true), true))
        val requested = mapOf("max_side" to 1024, "max_bytes" to 128000)
        assertNull(CompanionImageLimits.read(requested, false))
        assertEquals(CompanionImageLimits(1024, 128000), CompanionImageLimits.read(requested, true))
        assertEquals(CompanionImageLimits(320, 128000),
            CompanionImageLimits.read(requested + ("max_side" to 320), false))
        assertNull(CompanionImageLimits.read(mapOf("max_side" to 1025), true))
        assertNull(CompanionImageLimits.read(mapOf("max_bytes" to 1048577), true))
        assertNull(CompanionImageLimits.read(mapOf("max_bytes" to 0), true))
    }
}
