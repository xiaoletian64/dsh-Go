package io.github.ccch1mneyyy.dsh_app

import android.view.Surface
import org.junit.Assert.assertEquals
import org.junit.Test

class UiFrameRateTest {
    @Test fun idleAndPauseDoNotEraseTheRateSeenDuringTheLastRequest() {
        val sample = UiFrameRateSample()
        sample.update(null, 60f)
        assertEquals(null, sample.requestedHz)
        assertEquals(null, sample.beforeReleaseHz)
        sample.update(120f, 60f)
        sample.update(null, 90f)
        sample.update(null, 60f)
        assertEquals(120f, sample.requestedHz)
        assertEquals(90f, sample.beforeReleaseHz)
    }

    @Test fun anotherRequestStartsANewSampleEvenAtTheSameResolution() {
        val sample = UiFrameRateSample()
        sample.update(60f, 60f)
        sample.update(null, 60f)
        sample.update(120f, 60f)
        assertEquals(120f, sample.requestedHz)
        assertEquals(null, sample.beforeReleaseHz)
        sample.update(null, 120f)
        assertEquals(120f, sample.beforeReleaseHz)
    }

    @Test fun activeUiRequestsAMinimumOnAndroid16AndLater() {
        assertEquals(Surface.FRAME_RATE_COMPATIBILITY_DEFAULT, uiFrameRateCompatibility(35, true))
        assertEquals(Surface.FRAME_RATE_COMPATIBILITY_AT_LEAST, uiFrameRateCompatibility(36, true))
        assertEquals(Surface.FRAME_RATE_COMPATIBILITY_AT_LEAST, uiFrameRateCompatibility(37, true))
    }

    @Test fun releasingTheVoteKeepsTheDefaultCompatibility() {
        assertEquals(Surface.FRAME_RATE_COMPATIBILITY_DEFAULT, uiFrameRateCompatibility(30, false))
        assertEquals(Surface.FRAME_RATE_COMPATIBILITY_DEFAULT, uiFrameRateCompatibility(36, false))
    }
}
