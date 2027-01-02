package io.github.ccch1mneyyy.dsh_app.runtime

import org.junit.Assert.*
import org.junit.Test

class ProotLaunchFailureTest {
    private val execErrors = listOf(
        "proot error: execve(\"/usr/bin/env\"): Permission denied",
        "proot error: execve(\"/usr/bin/env\"): No such file or directory",
        "proot error: execve(\"/usr/bin/env\"): Too many symbolic links encountered",
    )
    private val envShellError = "/usr/bin/env: '/bin/sh': No such file or directory"

    private val prootAssertion =
        "./tracee/event.c:704: int handle_tracee_event(Tracee *, int): assertion \"IS_IN_SYSENTER(tracee)\" failed"
    private val traceDenied = "proot error: ptrace(TRACEME): Permission denied"
    // Android 9 reports include the same assertion from different PRoot revisions.
    private val reported = execErrors + listOf(704, 714, 723).map { prootAssertion.replace(":704:", ":$it:") }

    private fun classify(
        tail: List<String>,
        readyAt: Long? = null,
        exitCode: Int = 1,
        safe: Boolean = false,
        direct: Boolean = false,
    ) = CrashClassifier.classify(exitCode, readyAt, 180_000L, 123L, tail, safe, direct)

    @Test fun illegalInstructionNeedsBothTheGuestSignalAndExitCodeBeforeStartup() {
        val signal = "proot info: vpid 1: terminated with signal 4"
        val report = listOf("proot warning: can't sanitize binding /dev/urandom", signal)
        val failure = classify(report, exitCode = 132)
        assertTrue(CrashClassifier.illegalInstruction(failure))
        assertFalse(CrashClassifier.keepForClassification("stdout", signal))
        assertTrue(CrashClassifier.keepForClassification("stderr", signal))
        assertFalse(CrashClassifier.retryWithStandardTrace(failure, "proot"))
        assertEquals(FailureKind.LAUNCH_FAILED, failure.kind)
        assertEquals(signal, failure.summary)
        assertFalse(failure.kind.counts)
        assertFalse(CrashClassifier.isProotCompatibilityFailure(failure, report))
        assertEquals(FailureKind.KILLED, classify(report, readyAt = 0L, exitCode = 132).kind)
        assertEquals(FailureKind.KILLED, classify(report, direct = true, exitCode = 132).kind)
        assertEquals(FailureKind.KILLED, classify(report, exitCode = 1).kind)
        assertEquals(FailureKind.KILLED, classify(emptyList(), exitCode = 132).kind)
        assertEquals(FailureKind.KILLED, classify(listOf(signal.replace("vpid 1", "vpid 2")), exitCode = 132).kind)
        assertEquals(FailureKind.NO_SPACE, classify(report + "ENOSPC", exitCode = 132).kind)
    }

    @Test fun theGuestLoaderNeedsItsOwnExitAndDoesNotExplainTheFollowingProotRun() {
        val loader = "/usr/bin/env: error while loading shared libraries: libc.so.6: cannot open shared object file: No such file or directory"
        val failure = classify(listOf(loader), exitCode = 127)
        assertEquals(FailureKind.LAUNCH_FAILED, failure.kind)
        assertEquals(loader, failure.summary)
        assertFalse(CrashClassifier.keepForClassification("stdout", loader))
        assertFalse(CrashClassifier.retryWithStandardTrace(failure, "tawcroot"))
        assertEquals(FailureKind.KILLED, classify(listOf(loader), exitCode = 132).kind)
        assertEquals(FailureKind.KILLED, classify(listOf(loader), readyAt = 1, exitCode = 127).kind)
        assertEquals(FailureKind.KILLED, classify(listOf(loader), exitCode = 127, direct = true).kind)
        assertEquals(FailureKind.KILLED, classify(listOf("plugin: $loader"), exitCode = 127).kind)
    }

    @Test fun standardTracingRequiresTheCurrentProotAssertionNotOtherLaunchErrorsOrPluginOutput() {
        val failure = classify(listOf(prootAssertion))
        assertTrue(CrashClassifier.retryWithStandardTrace(failure, "proot"))
        assertFalse(CrashClassifier.retryWithStandardTrace(failure, "tawcroot"))
        assertFalse(CrashClassifier.retryWithStandardTrace(failure, "direct"))
        assertFalse(CrashClassifier.retryWithStandardTrace(classify(listOf(traceDenied)), "proot"))
        assertFalse(CrashClassifier.retryWithStandardTrace(classify(listOf(prootAssertion), readyAt = 1), "proot"))
        assertFalse(CrashClassifier.keepForClassification("stdout", prootAssertion))
        assertFalse(CrashClassifier.keepForClassification("system", prootAssertion))
        assertTrue(CrashClassifier.keepForClassification("stderr", prootAssertion))
        assertTrue(CrashClassifier.keepForClassification("stdout", "dsh: startup failed: bad plugin"))
    }

    @Test fun aMissingImportInTheBundledLocalWebScriptCanBeRepairedFromThePackage() {
        val error = "ReferenceError: existsSync is not defined"
        val report = listOf(error, "    at file:///opt/dsh-go/local-web.mjs:76:3", "Node.js v24.22.3")
        for (safe in listOf(true, false)) {
            val failure = classify(report, safe = safe)
            assertEquals(FailureKind.LAUNCH_FAILED, failure.kind)
            assertEquals(error, failure.summary)
            assertFalse(failure.kind.counts)
            assertFalse(SafePolicy.tawcLaunchFailed(failure, tawc = true, launchAttempted = true))
            assertFalse(SafePolicy.directLaunchFailed(classify(report, safe = safe, direct = true), direct = true))
        }
        assertEquals(FailureKind.KILLED, classify(listOf(error)).kind)
        val plugin = listOf(error, "    at file:///tmp/local-web.mjs:76:3")
        assertEquals(FailureKind.KILLED, classify(plugin).kind)
        assertEquals(FailureKind.LAUNCH_FAILED, classify(plugin + report).kind)
        assertEquals(FailureKind.KILLED, classify(report, readyAt = 0L).kind)
        assertEquals(FailureKind.STARTUP_FAILED, classify(report + "dsh: startup failed: invalid profile").kind)
    }

    @Test fun preservesTheReportedEnvShellFailureWithoutCallingItAnAndroidKill() {
        val failure = classify(listOf(envShellError), exitCode = 127)
        assertEquals(FailureKind.LAUNCH_FAILED, failure.kind)
        assertEquals(envShellError, failure.summary)
        assertFalse(failure.kind.counts)
    }

    @Test fun onlyAcceptsTheEnvShellFailureBeforeReadyOnAnExit127ProotRun() {
        assertEquals(FailureKind.KILLED, classify(listOf(envShellError), readyAt = 0L, exitCode = 127).kind)
        assertEquals(FailureKind.KILLED, classify(listOf(envShellError), exitCode = 127, direct = true).kind)
        for (code in listOf(0, 126)) {
            assertEquals(FailureKind.KILLED, classify(listOf(envShellError), exitCode = code).kind)
        }
        assertEquals(FailureKind.KILLED, classify(emptyList(), exitCode = 127).kind)
    }

    @Test fun envShellFailureKeepsDiskFullAndDshFatalEvidenceAhead() {
        assertEquals(FailureKind.NO_SPACE, classify(listOf(envShellError, "ENOSPC"), exitCode = 127).kind)
        val fatal = "dsh: startup failed: required row missing"
        val failure = classify(listOf(envShellError, fatal), exitCode = 127)
        assertEquals(FailureKind.STARTUP_FAILED, failure.kind)
        assertEquals("startup failed: required row missing", failure.summary)
    }

    @Test fun preservesReportedProotFailuresInsteadOfCallingThemAndroidKills() {
        for (error in reported) {
            val failure = classify(listOf(
                error,
                "proot info: possible causes:",
                "  * the loader was not found or doesn't work.",
                "fatal error: see `libproot.so --help`.",
            ))
            assertEquals(error, FailureKind.LAUNCH_FAILED, failure.kind)
            assertEquals(error, failure.summary)
            assertNull(failure.upSeconds)
            assertEquals("launchFailed", failure.toMap()["kind"])
        }
    }

    @Test fun traceFailuresOfferTheExistingUserSelectedRecoveryOnlyBeforeReady() {
        val joined = traceDenied + "proot error: execve(\"/usr/bin/env\"): Permission deniedproot info: possible causes:"
        for (error in listOf(traceDenied, joined, prootAssertion, prootAssertion.replace(":704:", ":714:"))) {
            val tail = listOf(error)
            val failure = classify(tail)
            assertEquals(error, FailureKind.LAUNCH_FAILED, failure.kind)
            assertTrue(error, CrashClassifier.isProotCompatibilityFailure(failure, tail))
            assertEquals(FailureKind.KILLED, classify(tail, readyAt = 0L).kind)
            assertEquals(FailureKind.KILLED, classify(tail, exitCode = 0).kind)
            assertEquals(FailureKind.KILLED, classify(tail, direct = true).kind)
            assertFalse(CrashClassifier.isProotCompatibilityFailure(classify(tail + "ENOSPC: no space"), tail))
        }
        for (other in listOf("plugin: $traceDenied", "$traceDenied by plugin", "ptrace(TRACEME): Permission denied")) {
            assertEquals(FailureKind.KILLED, classify(listOf(other)).kind)
        }
    }

    @Test fun onlyAcceptsKnownProotFailuresBeforeReadyOnAFailedProotRun() {
        for (error in reported) {
            assertEquals(FailureKind.KILLED, classify(listOf(error), readyAt = 0L).kind)
            assertEquals(FailureKind.KILLED, classify(listOf(error), exitCode = 0).kind)
            assertEquals(FailureKind.KILLED, classify(listOf(error), direct = true).kind)
            assertEquals(FailureKind.KILLED, classify(listOf("plugin says: $error")).kind)
        }
        for (error in execErrors) {
            assertEquals(FailureKind.KILLED, classify(listOf(error.replace("/usr/bin/env", "/tmp/plugin-helper"))).kind)
        }
        for (line in listOf(
            prootAssertion.replace("./tracee/event.c", "./plugin.c"),
            prootAssertion.replace(":704:", ":plugin:"),
            prootAssertion.replace("IS_IN_SYSENTER(tracee)", "plugin_state"),
            "Permission denied",
            "Too many symbolic links encountered",
            "proot error: can't chmod '/tmp/proot-file': No such file or directory",
            "proot error: execve(\"/usr/bin/env\"): unexpected plugin output",
            "  * the loader was not found or doesn't work.",
        )) assertEquals(line, FailureKind.KILLED, classify(listOf(line)).kind)
    }

    @Test fun diskFullAndDshFatalKeepTheirPriority() {
        val fatal = "dsh: startup failed: required row missing"
        for (error in reported) {
            assertEquals(FailureKind.NO_SPACE, classify(listOf(error, "ENOSPC")).kind)
            val failure = classify(listOf(error, fatal))
            assertEquals(FailureKind.STARTUP_FAILED, failure.kind)
            assertEquals("startup failed: required row missing", failure.summary)
        }
    }

    @Test fun environmentFailuresDoNotBlamePluginsOrTriggerRecoveryLoops() {
        for (error in reported) {
            for (safe in listOf(false, true)) {
                val failure = classify(listOf(error), safe = safe)
                assertEquals(FailureKind.LAUNCH_FAILED, failure.kind)
                assertFalse(failure.kind.counts)
                assertFalse(SafePolicy.directLaunchFailed(failure, direct = false))
                for (state in SafeState.entries) {
                    val outcome = SafePolicy.onFailure(state, 1, failure, true)
                    assertEquals(state, outcome.state)
                    assertEquals(1, outcome.strikes)
                    assertFalse(outcome.restartSafe)
                }
                assertNull(SafePolicy.autoRestartDelay(failure.kind, failure.exitCode, null, emptyList(), 180_000L))
                assertNull(SafePolicy.autoRestartDelay(failure.kind, failure.exitCode, 90_000L, emptyList(), 180_000L))
                val briefing = SafeMode.renderBriefing(SafeMode.Briefing(
                    failure = failure.copy(recent = listOf("unrelated-plugin"), requiredRows = listOf("unrelated-row")),
                    reason = SafePolicy.REASON_MANUAL, moved = emptyList(), lkgAt = null,
                    lkgBundles = emptyList(), lkgVersions = emptyMap(), failureLog = listOf(error),
                ))
                assertTrue(briefing.contains(error))
                assertTrue(briefing.contains("/root/.l2s"))
                assertTrue(briefing.contains("/root/.dsh/sessions"))
                assertFalse(briefing.contains("unrelated-plugin"))
                assertFalse(briefing.contains("unrelated-row"))
            }
        }
    }
}
