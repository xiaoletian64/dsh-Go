package io.github.ccch1mneyyy.dsh_app.runtime

import java.io.IOException
import org.junit.Assert.*
import org.junit.Test

class TawcFallbackAttributionTest {
    private fun classify(lines: List<String>, ready: Long? = null, code: Int = 1) =
        CrashClassifier.classify(code, ready, 50_000, 123, lines, safeMode = false, directEngine = false)

    @Test fun aTawcExitOnlyAppliesToFallbackForThatFailedRuntime() {
        val observed = TawcrootLaunch.Exit("r17", 159)
        val choice = DirectLaunch.Preference(true, true, "r17", "r17")
        assertEquals(159, observed.forFallback(choice, TawcrootLaunch.FAILED))
        assertNull(observed.copy(code = -1).forFallback(choice, TawcrootLaunch.FAILED))
        assertNull(observed.forFallback(choice.copy(failedRuntime = null), TawcrootLaunch.FAILED))
        assertNull(observed.forFallback(choice.copy(runtime = "r18", failedRuntime = "r18"), TawcrootLaunch.FAILED))
        assertNull(observed.forFallback(choice, DirectLaunch.FAILED))
        assertNull(observed.forFallback(choice, "safeRecovery"))
        assertNull(observed.forFallback(choice, null))
    }

    @Test fun preLaunchCommonErrorsNeverBlameTawcroot() {
        val stalePid = IllegalStateException("cannot remove stale runtime pid file")
        val cleanupLeft = IllegalStateException("runtime cleanup incomplete; stop the engine and retry")
        val bindFailed = IOException("Cannot assign requested address")

        for (err in listOf(stalePid, cleanupLeft, bindFailed)) {
            assertFalse(SafePolicy.tawcStartExceptionFailed(err, tawc = true, launchAttempted = false))
        }
        assertFalse(SafePolicy.tawcStartExceptionFailed(bindFailed, tawc = false, launchAttempted = true))
    }

    @Test fun tawcrootSpecificLaunchExceptionsTriggerFallbackUnlessDiskIsFull() {
        val execDenied = IOException("Cannot run program \"libtawcroot.so\": error=13, Permission denied")
        assertTrue(SafePolicy.tawcStartExceptionFailed(execDenied, tawc = true, launchAttempted = true))

        val noSpaceDirect = IOException("write failed: ENOSPC (No space left on device)")
        val noSpaceWrapped = RuntimeException("dev-view failed", IOException("No space left on device"))
        assertTrue(CrashClassifier.isNoSpaceError(noSpaceDirect))
        assertTrue(CrashClassifier.isNoSpaceError(noSpaceWrapped))
        assertFalse(SafePolicy.tawcStartExceptionFailed(noSpaceDirect, tawc = true, launchAttempted = true))
        assertFalse(SafePolicy.tawcStartExceptionFailed(noSpaceWrapped, tawc = true, launchAttempted = true))
    }

    @Test fun appEnforcedTokenAndPortDeadlinesAloneDoNotDisableTawcrootForTheRuntime() {
        val deadlines = listOf("no startup token received within 180s", "token seen but port 4000 never accepted connections")
        for (deadline in deadlines) for (code in listOf(137, 143, 0)) {
            val exit = classify(listOf("ordinary plugin progress", "[dsh-app] start failed: $deadline"), code = code)
            assertEquals(FailureKind.KILLED, exit.kind)
            assertFalse(SafePolicy.tawcLaunchFailed(exit, tawc = true, launchAttempted = true, startupTimedOut = true))
            assertFalse(CrashClassifier.classifyAfterStartupTimeout(true, exit))
            assertTrue(SafePolicy.tawcLaunchFailed(exit, tawc = true, launchAttempted = true))
        }
    }

    @Test fun aTokenDeadlineStillHonorsIndependentLauncherAndStartupEvidence() {
        val exec = classify(listOf("/bin/sh: 1: exec: /usr/local/bin/dsh: Permission denied"), code = 137)
        assertEquals(FailureKind.LAUNCH_FAILED, exec.kind)
        assertTrue(SafePolicy.tawcLaunchFailed(exec, tawc = true, launchAttempted = true, startupTimedOut = true))
        val fatal = classify(listOf("dsh: fatal load failure: Error: initialization failed"), code = 143)
        val full = classify(listOf("ENOSPC: no space"), code = 137)
        for (failure in listOf(fatal, full)) {
            assertTrue(CrashClassifier.classifyAfterStartupTimeout(true, failure))
            assertFalse(SafePolicy.tawcLaunchFailed(failure, tawc = true, launchAttempted = true, startupTimedOut = true))
        }
    }

    @Test fun earlyProcessFailuresFallBackExceptNoSpaceAndRecognizedDshFatals() {
        val seccompKill = classify(emptyList(), code = CrashClassifier.SIGSYS_EXIT)
        val execFailed = classify(listOf("/bin/sh: 1: exec: /usr/local/bin/dsh: Permission denied"), code = 126)
        val silentExit = classify(emptyList(), code = 139)

        assertTrue(SafePolicy.tawcLaunchFailed(seccompKill, tawc = true, launchAttempted = true))
        assertTrue(SafePolicy.tawcLaunchFailed(execFailed, tawc = true, launchAttempted = true))
        assertTrue(SafePolicy.tawcLaunchFailed(silentExit, tawc = true, launchAttempted = true))

        assertFalse(SafePolicy.tawcLaunchFailed(seccompKill, tawc = true, launchAttempted = false))
        assertFalse(SafePolicy.tawcLaunchFailed(seccompKill, tawc = false, launchAttempted = true))

        val noSpace = classify(listOf("ENOSPC: no space left on device"), code = 1)
        val pluginFatal = classify(listOf("dsh: startup failed: plugin missing"), code = 1)
        val envFatal = classify(listOf("Error: dsh: launch-only variable PATH in .env"), code = 1)
        val heapOom = classify(
            listOf("FATAL ERROR: Reached heap limit Allocation failed - JavaScript heap out of memory"),
            code = 134,
        )

        assertEquals(FailureKind.NO_SPACE, noSpace.kind)
        assertEquals(FailureKind.STARTUP_FAILED, pluginFatal.kind)
        assertEquals(FailureKind.STARTUP_FAILED, envFatal.kind)
        assertEquals(FailureKind.STARTUP_FAILED, heapOom.kind)

        assertFalse(SafePolicy.tawcLaunchFailed(noSpace, tawc = true, launchAttempted = true))
        assertFalse(SafePolicy.tawcLaunchFailed(pluginFatal, tawc = true, launchAttempted = true))
        assertFalse(SafePolicy.tawcLaunchFailed(envFatal, tawc = true, launchAttempted = true))
        assertFalse(SafePolicy.tawcLaunchFailed(heapOom, tawc = true, launchAttempted = true))
    }
}
