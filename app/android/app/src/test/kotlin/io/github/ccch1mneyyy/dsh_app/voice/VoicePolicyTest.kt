package io.github.ccch1mneyyy.dsh_app.voice

import java.util.Locale
import org.junit.Assert.*
import org.junit.Test

class VoicePolicyTest {
    private val environment = VoiceEnvironment(35, "vendor/build/one", "voice.vendor/.Recognition", "voice.vendor", 42, 123456, true, false)

    @Test fun sameServiceAndOsRememberFailureAcrossInstances() {
        val saved = environment.identity
        assertNotNull(saved)
        assertEquals(64, saved!!.length)
        assertTrue(VoicePolicy.isUnreliable(environment.copy(), saved))
    }

    @Test fun osUpgradeReevaluatesService() {
        assertFalse(VoicePolicy.isUnreliable(environment.copy(osBuild = "vendor/build/two"), environment.identity))
        assertFalse(VoicePolicy.isUnreliable(environment.copy(sdk = 36), environment.identity))
    }

    @Test fun serviceReplacementAndApkUpdateReevaluate() {
        val changed = listOf(
            environment.copy(service = "other.voice/.Recognizer", servicePackage = "other.voice"),
            environment.copy(service = "voice.vendor/.OtherRecognizer"),
            environment.copy(serviceVersion = 43),
            environment.copy(serviceUpdatedAt = 123457),
        )
        for (next in changed) assertFalse(VoicePolicy.isUnreliable(next, environment.identity))
    }

    @Test fun unknownIdentityNeverBecomesPermanentlyUnreliable() {
        val unknown = listOf(
            environment.copy(osBuild = ""), environment.copy(osBuild = "unknown"), environment.copy(service = null),
            environment.copy(servicePackage = null), environment.copy(serviceVersion = null),
            environment.copy(serviceUpdatedAt = null),
        )
        for (next in unknown) {
            assertNull(next.identity)
            assertFalse(VoicePolicy.isUnreliable(next, null))
            assertFalse(VoicePolicy.isUnreliable(next, environment.identity))
        }
    }

    @Test fun recognitionLanguagePreservesAppRegionAndExplicitChoice() {
        assertEquals("fr-CA", VoicePolicy.recognitionLanguage(null, Locale.CANADA_FRENCH))
        assertEquals("zh-CN", VoicePolicy.recognitionLanguage("", Locale.SIMPLIFIED_CHINESE))
        assertEquals("ja-JP", VoicePolicy.recognitionLanguage("ja-JP", Locale.CANADA_FRENCH))
        assertNull(VoicePolicy.recognitionLanguage(null, Locale.ROOT))
    }

    @Test fun missingSpeechPermissionOrLanguageNeverPoisonHealth() {
        for (code in listOf(6, 7, 9, 12, 13)) assertFalse(VoicePolicy.serviceFailure(code))
        for (code in listOf(1, 2, 3, 4, 5, 8, 10, 11, 14, 15, 777)) assertTrue(VoicePolicy.serviceFailure(code))
    }

    @Test fun noCallbackFailsButListeningHasNoDeadline() {
        val pending = mutableMapOf<Runnable, Long>()
        var failed = 0
        fun listen() = RecognitionWatch(
            post = { task, ms -> pending[task] = ms },
            remove = { pending.remove(it) },
            fail = { failed++ },
        )
        val silent = listen()
        pending.keys.single().run()
        assertEquals(1, failed)
        silent.close()
        val active = listen()
        active.responded()
        assertTrue(pending.isEmpty())
        active.awaitFinal()
        active.responded() // A late level is not the final text.
        assertEquals(1, pending.size)
        active.awaitFinal(stopped = true)
        assertTrue(pending.values.single() < 6000L)
        active.close()
        assertTrue(pending.isEmpty())
        assertEquals(1, failed)
        assertTrue(VoicePolicy.serviceFailure(VoicePolicy.UNRESPONSIVE))
        assertEquals("RECOGNIZER_UNRESPONSIVE", VoicePolicy.errorName(VoicePolicy.UNRESPONSIVE))
    }

    @Test fun allPublicErrorCodesHaveDistinctDiagnosticNames() {
        val names = (1..15).map(VoicePolicy::errorName)
        assertEquals(15, names.toSet().size)
        assertFalse(names.contains("UNKNOWN"))
        assertEquals("UNKNOWN", VoicePolicy.errorName(777))
    }

    @Test fun diagnosticsDoNotExportOsFingerprintOrSpeechContent() {
        val fields = VoicePolicy.failureFields(environment, 5, "listen", 800, "ClientException")
        assertEquals(setOf(
            "sdk", "defaultService", "servicePackage", "serviceVersion", "serviceUpdatedAt",
            "recognizerAvailable", "onDeviceFactoryApiAvailable", "onDeviceAvailable", "environmentId",
            "at", "code", "name", "stage", "exceptionType",
        ), fields.keys)
        assertFalse(fields.values.contains(environment.osBuild))
        assertEquals("ClientException", fields["exceptionType"])
        assertEquals(true, fields["onDeviceFactoryApiAvailable"])
        assertEquals(false, fields["onDeviceAvailable"])
    }

    @Test fun api31SupportsOnDeviceQueryAndFactoryWithoutClaimingRecognitionWorks() {
        assertEquals(false, environment.copy(sdk = 30, onDeviceAvailable = null).diagnosticFields()["onDeviceFactoryApiAvailable"])
        val api31 = environment.copy(sdk = 31, onDeviceAvailable = false).diagnosticFields()
        assertEquals(true, api31["onDeviceFactoryApiAvailable"])
        assertEquals(false, api31["onDeviceAvailable"])
    }

    @Test fun temporaryNetworkAvailabilityDoesNotChangeServiceIdentity() {
        assertEquals(environment.identity, environment.copy(recognizerAvailable = false, onDeviceAvailable = true).identity)
    }
}
