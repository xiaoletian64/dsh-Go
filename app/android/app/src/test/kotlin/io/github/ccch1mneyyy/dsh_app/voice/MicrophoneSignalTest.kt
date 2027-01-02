package io.github.ccch1mneyyy.dsh_app.voice

import org.junit.Assert.assertEquals
import org.junit.Test

class MicrophoneSignalTest {
    @Test fun distinguishesNoSamplesZeroAndSignalWithoutKeepingTheBuffer() {
        val signal = MicrophoneSignal()
        val samples = shortArrayOf(0, 0, -1)
        signal.add(samples, 0)
        assertEquals(mapOf("rate" to 48000, "received" to false, "nonzero" to false), signal.report(48000))
        signal.add(samples, 2)
        assertEquals(mapOf("rate" to 44100, "received" to true, "nonzero" to false), signal.report(44100))
        signal.add(samples, 3)
        samples.fill(0)
        signal.add(samples, 3)
        assertEquals(mapOf("rate" to 16000, "received" to true, "nonzero" to true), signal.report(16000))
    }
}
