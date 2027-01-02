package io.github.ccch1mneyyy.dsh_app.runtime

import org.junit.Assert.*
import org.junit.Test

class CrashClassifierTest {
    @Test fun prootReportsTheMainProcessSignalWithoutAttributingItsCause() {
        val line = "proot info: vpid 1: terminated with signal 9"
        fun failed(vararg lines: String, exit: Int = 137) =
            CrashClassifier.classify(exit, 1L, 50_000L, 123L, lines.toList(), false)
        val failure = failed("plugin ready", line)
        assertEquals(FailureKind.KILLED, failure.kind)
        assertEquals(line, failure.summary)
        assertNull(failed(line.replace("vpid 1", "vpid 12")).summary)
        assertNull(failed("plugin: $line").summary)
        assertNull(failed(line, exit = 0).summary)
        assertEquals(FailureKind.NO_SPACE, failed("No space left on device", line).kind)
    }

    @Test fun onlyAStartupExitWithABrokenBundledWebOverlayOffersEngineRepair() {
        val line = """dsh: skipping profile bundle "@deepseek-ai/dsh-web-app": Error: dsh: failed to parse overlay /opt/dsh/node_modules/@deepseek-ai/dsh-web-app/cordis.patch.yml: YAMLException: unexpected line (593:1)"""
        fun failure(log: String, ready: Long? = null, code: Int = 1) =
            CrashClassifier.classify(code, ready, 200, 200, listOf(log), safeMode = false)
        val broken = failure(line)
        assertEquals(FailureKind.LAUNCH_FAILED, broken.kind)
        assertTrue(broken.summary!!.contains("dsh-web-app/cordis.patch.yml"))
        assertTrue(CrashClassifier.classifyAfterStartupTimeout(true, broken))
        assertFalse(SafePolicy.tawcLaunchFailed(broken, tawc = true, launchAttempted = true))
        val direct = CrashClassifier.classify(1, null, 200, 200, listOf(line), safeMode = false, directEngine = true)
        assertFalse(SafePolicy.directLaunchFailed(direct, direct = true))
        assertNotEquals(FailureKind.LAUNCH_FAILED, failure(line.replace("/opt/dsh/", "/root/.dsh/profiles/web/")).kind)
        assertNotEquals(FailureKind.LAUNCH_FAILED, failure(line, ready = 100).kind)
        assertNotEquals(FailureKind.LAUNCH_FAILED, failure(line, code = 0).kind)
        assertEquals(FailureKind.NO_SPACE, failure("$line ENOSPC").kind)
    }

    @Test fun launchTokensDoNotHideCountsOrPaginationCursors() {
        val readable = "max_token=1024 prompt_token=5 next_token=page-cursor-123 maxOutputToken=1024 nextPageToken=page-cursor-123"
        assertEquals(readable, CrashClassifier.redact(readable))
        assertEquals("$readable token=••• access_token=••• GITHUB_TOKEN=•••",
            CrashClassifier.redact("$readable token=7 access_token=42 GITHUB_TOKEN=synthetic"))
    }

    @Test fun unknownCredentialNamesStayMaskedInLiveLogs() {
        for (name in listOf("VERCEL_TOKEN", "DISCORD_TOKEN", "TELEGRAM_TOKEN", "PYPI_TOKEN",
            "CODECOV_TOKEN", "CSRF_TOKEN", "client_token", "clientToken", "oauth_token",
            "x_auth_token", "gh_token", "bot_token", "ADMIN_TOKEN", "max_access_token")) {
            for (value in listOf("synthetic-value", "x", "7", "123:synthetic+value/x==")) {
                assertEquals(name, "$name=•••", CrashClassifier.redact("$name=$value"))
            }
        }
    }

    @Test fun repeatedTokenQualifiersAtTheLogLineLimit() {
        val count = "min".repeat(664) + "token=xy"
        assertEquals(2000, count.length)
        assertEquals(count, CrashClassifier.redact(count))
        assertEquals(count, LogRedactor.redact(count))
        val credential = "min".repeat(660) + "access_token=xy"
        val expected = credential.substringBefore('=') + "=•••"
        assertEquals(expected, CrashClassifier.redact(credential))
        assertEquals(expected, LogRedactor.redact(credential))
    }

    private val fatal = listOf("dsh: startup failed: required row missing")

    @Test fun classifiesAllFiveFailureKinds() {
        fun classify(ready: Long?, now: Long, tail: List<String>) =
            CrashClassifier.classify(137, ready, now, 123L, tail, false).kind
        assertEquals(FailureKind.KILLED, classify(1L, 180_000L, listOf("normal output")))
        assertEquals(FailureKind.STARTUP_FAILED, classify(null, 1L, fatal))
        assertEquals(FailureKind.CRASHED_EARLY, classify(1L, 120_001L, fatal))
        assertEquals(FailureKind.CRASHED_LATE, classify(1L, 120_002L, fatal))
        assertEquals(FailureKind.NO_SPACE, classify(null, 1L, fatal + "ENOSPC"))
        assertEquals(
            FailureKind.STARTUP_FAILED,
            classify(null, 1L, listOf("Error: dsh-app: web profile bundles must be an array")),
        )
    }

    @Test fun nodeWorkerThreadCreationFailureOnlyIdentifiesARealStartupExit() {
        val assertion = "  #  Assertion failed: (0) == (uv_thread_create(t.get(), start_thread, this))"
        fun classify(line: String, ready: Long? = null, exit: Int = 255) =
            CrashClassifier.classify(exit, ready, 123L, 123L, listOf(line, "proot info: vpid 1: terminated with signal 6"), false)

        val failure = classify(assertion)
        assertEquals(FailureKind.LAUNCH_FAILED, failure.kind)
        assertEquals(assertion.trim(), failure.summary)
        assertFalse(failure.kind.counts)
        assertEquals(FailureKind.KILLED, classify(assertion, ready = 1L).kind)
        assertEquals(FailureKind.KILLED, classify(assertion, exit = 0).kind)
        assertEquals(FailureKind.KILLED, classify("plugin mentions uv_thread_create").kind)
        assertEquals(FailureKind.KILLED, classify(assertion.replace("start_thread", "plugin_thread")).kind)
    }

    @Test fun summariesNeverContainLaunchTokens() {
        val failure = CrashClassifier.classify(1, null, 1L, 1L,
            listOf("dsh: startup failed: http://localhost/?token=private-value"), false)
        assertFalse(failure.summary!!.contains("private-value"))
        assertTrue(failure.summary!!.contains("token="))
    }

    @Test fun tawcRecoveryMatchesTheObservedEarlyProotFailure() {
        val cwd = "sh: 0: getcwd() failed: Function not implemented"
        val exec = "/bin/sh: 1: exec: /usr/local/bin/dsh: Bad address"
        fun matches(code: Int, tail: List<String>, ready: Long? = null): Boolean {
            val failure = CrashClassifier.classify(code, ready, 100L, 100L, tail, false)
            return CrashClassifier.isProotCompatibilityFailure(failure, tail)
        }
        assertTrue(matches(126, listOf(cwd, exec)))
        assertFalse(matches(126, listOf(exec)))
        assertFalse(matches(127, listOf(cwd, "/usr/bin/env: '/bin/sh': No such file or directory")))
        assertFalse(matches(126, listOf(cwd, exec), ready = 1L))
        assertFalse(matches(126, listOf(cwd, exec, "No space left on device")))
    }
}
