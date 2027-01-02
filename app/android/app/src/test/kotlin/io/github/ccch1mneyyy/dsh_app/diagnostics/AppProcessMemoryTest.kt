package io.github.ccch1mneyyy.dsh_app.diagnostics

import org.junit.Assert.assertEquals
import org.junit.Test

class AppProcessMemoryTest {
    @Test fun onlyNumericKnownStatsAndTheResidentLineSurvive() {
        val stats = mapOf(
            "summary.total-pss" to "154356",
            "summary.java-heap" to "8000",
            "summary.native-heap" to "18400",
            "summary.code" to "32000",
            "summary.graphics" to "0",
            "other" to "secret",
        )
        assertEquals(
            mapOf(
                "pssKb" to 154356L, "rssKb" to 213440L, "javaHeapKb" to 8000L,
                "nativeHeapKb" to 18400L, "codeKb" to 32000L, "graphicsKb" to 0L,
            ),
            AppProcessMemory.fields(stats, "VmRSS:\t   213440 kB"),
        )
    }

    @Test fun missingSourcesNeverTurnIntoGuessedTotals() {
        val partial = mapOf("summary.java-heap" to "845")
        assertEquals(mapOf("rssKb" to 5789L), AppProcessMemory.fields(partial, "VmRSS: 5789 kB"))
        assertEquals(emptyMap<String, Long>(), AppProcessMemory.fields(null, "VmSize: 4096 kB"))
        val stats = mapOf("summary.total-pss" to "2056", "summary.code" to "-10", "summary.graphics" to "?")
        assertEquals(mapOf("pssKb" to 2056L), AppProcessMemory.fields(stats, null))
    }
}
