package io.github.ccch1mneyyy.dsh_app.performance

import org.junit.Assert.*
import org.junit.Test

class PerformanceRulesTest {
    private val high = DeviceProfile(
        lowRam = false, totalMemoryBytes = 8L * 1024 * PerformanceRules.MIB,
        cpuCores = 8, availableProcessors = 8, sdkInt = 35, mediaPerformanceClass = 35,
    )

    @Test fun androidLowRamWinsOverOtherHighCapacitySignals() {
        assertEquals(DeviceTier.LOW, PerformanceRules.classify(high.copy(lowRam = true)))
        assertTrue(PerformanceRules.reasons(high.copy(lowRam = true)).contains("android_low_ram"))
    }

    @Test fun existingOnboardingMemoryBoundaryIsExact() {
        assertEquals(DeviceTier.LOW, PerformanceRules.classify(high.copy(totalMemoryBytes = PerformanceRules.LOW_MEMORY_BYTES - 1)))
        assertEquals(DeviceTier.HIGH, PerformanceRules.classify(high.copy(totalMemoryBytes = PerformanceRules.LOW_MEMORY_BYTES)))
    }

    @Test fun twoCoresGetAConservativeDefaultEvenWithPlentyOfRam() {
        assertEquals(DeviceTier.LOW, high.copy(cpuCores = 2).tier)
        assertEquals(DeviceTier.MEDIUM, high.copy(cpuCores = 3).tier)
        assertEquals(DeviceTier.HIGH, high.copy(cpuCores = 4).tier)
    }

    @Test fun missingDataIsNotInventedAsLowOrCertifiedHigh() {
        assertEquals(DeviceTier.MEDIUM, DeviceProfile().tier)
        assertEquals(DeviceTier.MEDIUM, high.copy(totalMemoryBytes = null).tier)
        assertEquals(DeviceTier.MEDIUM, high.copy(cpuCores = null).tier)
        assertEquals(DeviceTier.MEDIUM, high.copy(mediaPerformanceClass = 0).tier)
        assertEquals(DeviceTier.MEDIUM, high.copy(mediaPerformanceClass = 30).tier)
        assertEquals(DeviceTier.MEDIUM, high.copy(sdkInt = 30).tier)
    }

    @Test fun clockFrequencyIsDiagnosticNotACrossArchitectureBenchmark() {
        assertEquals(high.tier, high.copy(cpuMaxKhz = listOf(null, 1_000_000)).tier)
        assertEquals(high.tier, high.copy(cpuMaxKhz = listOf(4_000_000)).tier)
        assertEquals(listOf(4_000_000L), high.copy(cpuMaxKhz = listOf(4_000_000)).toMap()["cpuMaxKhz"])
    }

    @Test fun everyTierAndModeHasTheDocumentedStartupDefault() {
        for (tier in DeviceTier.entries) {
            assertEquals(tier != DeviceTier.LOW, PerformanceRules.autoStart(tier, "auto", null))
            assertFalse(PerformanceRules.autoStart(tier, "light", null))
            assertTrue(PerformanceRules.autoStart(tier, "full", null))
            assertFalse(PerformanceRules.autoStart(tier, "full", null, thermal = true))
        }
    }

    @Test fun explicitOnAndOffSurviveTierModeAndThermalChanges() {
        for (tier in DeviceTier.entries) for (mode in listOf("auto", "full", "light", "future")) {
            assertTrue(PerformanceRules.autoStart(tier, mode, true, thermal = true))
            assertFalse(PerformanceRules.autoStart(tier, mode, false))
        }
    }

    @Test fun heapBudgetsReserveRamAndHaveAnUpperBound() {
        assertEquals(512, PerformanceRules.oldSpaceMiB(null))
        assertEquals(512, PerformanceRules.oldSpaceMiB(1024L * PerformanceRules.MIB))
        assertEquals(896, PerformanceRules.oldSpaceMiB(3800L * PerformanceRules.MIB))
        assertEquals(1408, PerformanceRules.oldSpaceMiB(5800L * PerformanceRules.MIB))
        assertEquals(2048, PerformanceRules.oldSpaceMiB(8192L * PerformanceRules.MIB))
        assertEquals(3584, PerformanceRules.oldSpaceMiB(14690L * PerformanceRules.MIB))
        assertEquals(4096, PerformanceRules.oldSpaceMiB(16L * 1024 * PerformanceRules.MIB))
        assertEquals(4096, PerformanceRules.oldSpaceMiB(Long.MAX_VALUE))
    }

    @Test fun largeHistoriesCanUseTheQuarterBudgetWithoutChangingLightOrExplicitSettings() {
        val large = high.copy(totalMemoryBytes = 14690L * PerformanceRules.MIB)
        fun options(profile: DeviceProfile, light: Boolean, explicit: Map<String, String> = emptyMap()) =
            PerformanceRules.engineEnvironment(profile, light, explicit, emptyMap())["NODE_OPTIONS"]
        assertEquals("--max-old-space-size=3584", options(large, false))
        assertEquals("--max-old-space-size=2048", options(large, true))
        assertEquals("--max-old-space-size=2048", options(large.copy(lowRam = true), false))
        assertEquals("--max-old-space-size=512", options(large.copy(totalMemoryBytes = null), false))
        assertEquals("--max-old-space-size=1024", options(large, false, mapOf("NODE_OPTIONS" to "--max-old-space-size=1024")))
    }

    @Test fun heapCapOnlyLowersAutomaticBudgetAndNeverOverridesAnExplicitLimit() {
        val large = high.copy(totalMemoryBytes = 16L * 1024 * PerformanceRules.MIB)
        fun options(cap: String, device: DeviceProfile = large, flags: String = "--dns-result-order=ipv4first") =
            PerformanceRules.engineEnvironment(device, false, emptyMap(), mapOf("NODE_OPTIONS" to flags), heapCap = cap)["NODE_OPTIONS"]
        for ((name, limit) in mapOf("auto" to 4096, "unknown" to 4096, "mib512" to 512, "mib1024" to 1024, "mib2048" to 2048)) {
            assertEquals("--dns-result-order=ipv4first --max-old-space-size=$limit", options(name))
        }
        assertEquals("--dns-result-order=ipv4first --max-old-space-size=896",
            options("mib2048", high.copy(totalMemoryBytes = 3800L * PerformanceRules.MIB)))
        assertEquals("--max-old-space-size=1536", options("mib512", flags = "--max-old-space-size=1536"))
        assertEquals("--max-old-space-size=1536", PerformanceRules.engineEnvironment(
            large, false, mapOf("NODE_OPTIONS" to "--max-old-space-size=1536"), emptyMap(), heapCap = "mib512",
        )["NODE_OPTIONS"])
    }

    @Test fun poolDoesNotExceedAvailableCpusOrTheProfileBudget() {
        assertEquals(1, PerformanceRules.threadPool(1, false))
        assertEquals(3, PerformanceRules.threadPool(3, false))
        assertEquals(4, PerformanceRules.threadPool(16, false))
        assertEquals(2, PerformanceRules.threadPool(16, true))
        assertEquals(4, PerformanceRules.threadPool(null, false))
        assertEquals(2, PerformanceRules.threadPool(0, true))
    }

    @Test fun defaultHeapPreservesTheManifestDnsOption() {
        val defaults = PerformanceRules.manifestEnvironment(
            listOf("proot", "/usr/bin/env", "-i", "HOME=/root", "NODE_OPTIONS=--dns-result-order=ipv4first", "{GUEST_ENV}", "/bin/sh", "-lc", "NODE_OPTIONS=bad"),
            mapOf("TZ" to "UTC"),
        )
        val env = PerformanceRules.engineEnvironment(high, false, mapOf("TZ" to "Asia/Shanghai"), defaults)
        assertEquals("--dns-result-order=ipv4first --max-old-space-size=2048", env["NODE_OPTIONS"])
        assertEquals("Asia/Shanghai", env["TZ"])
        assertEquals("4", env["UV_THREADPOOL_SIZE"])
        assertFalse(env.containsKey("HOME"))
    }

    @Test fun slowConnectIsOptInAndDoesNotChangeNodeFlagsForChildProcesses() {
        val normal = PerformanceRules.engineEnvironment(high, true, emptyMap(), emptyMap())
        val slow = PerformanceRules.engineEnvironment(high, true, emptyMap(), emptyMap(), slowConnect = true)
        assertFalse(normal.containsKey("DSH_GO_SLOW_CONNECT"))
        assertEquals(normal + ("DSH_GO_SLOW_CONNECT" to "1"), slow)
    }

    @Test fun proxyOnlyAffectsTheRequestedNormalLaunchAndDoesNotChangeTheSavedStartArguments() {
        val url = "http://127.0.0.1:7890"
        val explicit = mutableMapOf("NO_PROXY" to "localhost,.example.test")
        fun launch(proxy: String?, safe: Boolean = false) = PerformanceRules.engineEnvironment(
            high, false, explicit, emptyMap(), proxy = proxy, safe = safe,
        )
        val original = launch(null)
        val aliases = setOf("http_proxy", "https_proxy", "HTTP_PROXY", "HTTPS_PROXY")
        assertEquals(original + aliases.associateWith { url }, launch(url))
        assertEquals(setOf("NO_PROXY"), explicit.keys)
        assertEquals(original, launch(url, safe = true))
        assertEquals(original, launch(""))
        assertEquals(original, launch("http://user@localhost"))
        assertEquals(original, launch(null))
        explicit["http_proxy"] = "http://localhost:8080"
        val custom = launch(url)
        assertEquals(explicit["http_proxy"], custom["http_proxy"])
        assertFalse("HTTP_PROXY" in custom)
        assertEquals(url, custom["https_proxy"])
    }

    @Test fun explicitEnvironmentIncludingEmptyOptionsIsNotOverwritten() {
        val env = PerformanceRules.engineEnvironment(high, true,
            mapOf("NODE_OPTIONS" to "", "UV_THREADPOOL_SIZE" to "7"),
            mapOf("NODE_OPTIONS" to "--dns-result-order=ipv4first"))
        assertEquals("", env["NODE_OPTIONS"])
        assertEquals("7", env["UV_THREADPOOL_SIZE"])
    }

    @Test fun manifestHeapAndThreadLimitsRemainAuthoritative() {
        for (option in listOf("--max-old-space-size=1024", "--max_old_space_size 1024", "\"--max-old-space-size=1024\"", "--max-heap-size=1200", "--max-old-space-size-percentage=20")) {
            val env = PerformanceRules.engineEnvironment(high, false, emptyMap(), mapOf("NODE_OPTIONS" to option, "UV_THREADPOOL_SIZE" to "3"))
            assertEquals(option, env["NODE_OPTIONS"])
            assertEquals("3", env["UV_THREADPOOL_SIZE"])
        }
    }
}
