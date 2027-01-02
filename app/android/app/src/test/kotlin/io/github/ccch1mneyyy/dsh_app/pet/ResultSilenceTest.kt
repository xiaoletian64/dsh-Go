package io.github.ccch1mneyyy.dsh_app.pet

import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class ResultSilenceTest {
    @Test fun resultsGoQuietOnlyWhileThePetSpeaks() {
        val speaks = ResultSilence.petSpeaks(Visibility.SHOWN, attached = true, systemShown = true, quiet = false)
        assertTrue(speaks)
        // 做完了: silent.
        assertTrue(ResultSilence.silenced(attention = false, petSpeaks = speaks))
        // 等你确认 / 回答: always alert.
        assertFalse(ResultSilence.silenced(attention = true, petSpeaks = speaks))
    }

    @Test fun notificationsThatNeverReachThePetKeepTheirOwnSound() {
        for (kind in listOf("dsbot-bot", "dsbot-room")) {
            assertFalse(kind, ResultSilence.silenced(attention = false, petSpeaks = true, kind = kind))
        }
    }

    @Test fun ringingSuppressesOnlyTheMatchingHostAndResult() {
        val bubble = PetBubble("key", "done", "done", null, "s1", "local", 30_000)
        ResultSilence.record("local", "s1", "done", 1_000)
        assertTrue(ResultSilence.rangFor(bubble, 1_001, 5_000))
        assertFalse(ResultSilence.rangFor(bubble.copy(host = "remote"), 1_001, 5_000))
        assertFalse(ResultSilence.rangFor(bubble.copy(kind = "failed"), 1_001, 5_000))
        assertFalse(ResultSilence.rangFor(bubble, 6_000, 5_000))
    }

    @Test fun keyguardWinsEvenBeforeTheOverlayReceivesScreenOff() {
        val lastFrame = ResultSilence.petSpeaks(Visibility.SHOWN, attached = true, systemShown = true, quiet = false)
        assertTrue(ResultSilence.silenced(attention = false, petSpeaks = lastFrame, kind = "done"))
        assertFalse(ResultSilence.silenced(attention = false, petSpeaks = lastFrame, kind = "done", locked = true))
    }

    @Test fun anythingElseAlertsAsUsual() {
        for ((v, attached, shown, quiet) in listOf(
            Quad(Visibility.SHOWN, true, true, true), // 安静模式: no bubble said it
            Quad(Visibility.PAUSED, true, true, false), // screen off
            Quad(Visibility.HIDDEN, false, true, false), // not out (app on screen, collapsed, off, no permission)
            Quad(Visibility.SHOWN, false, true, false), // window not added
            Quad(Visibility.SHOWN, true, false, false), // hidden by another app's setHideOverlayWindows
        )) {
            val speaks = ResultSilence.petSpeaks(v, attached, shown, quiet)
            assertFalse("$v $attached $shown $quiet", speaks)
            assertFalse(ResultSilence.silenced(attention = false, petSpeaks = speaks))
        }
    }

    private data class Quad(val v: Visibility, val attached: Boolean, val shown: Boolean, val quiet: Boolean)
}
