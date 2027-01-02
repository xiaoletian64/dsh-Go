package io.github.ccch1mneyyy.dsh_app.phone.a11y

import org.junit.Assert.*
import org.junit.Test

class KeeperPlanTest {
    private val pkg = "example.app"
    private val cls = "$pkg.Service"
    private val me = "$pkg/$cls"
    private fun plan() = KeeperPlan(pkg, cls)

    @Test fun waitForBindingOnlyWhenThisUsersSettingsActuallyListOurService() {
        val p = plan()
        assertFalse(p.ensureListed("other/.A") { updated ->
            assertEquals("other/.A:$me", updated)
            "other/.A"
        })
        assertFalse(p.ensureListed(null) { null })
        assertTrue(p.ensureListed(null) { "$pkg/.Service:other/.A" })
        assertTrue(p.ensureListed("other/.A:$me") { error("Already listed") })
    }

    @Test fun editingPreservesOtherComponentsAndTheirFormatting() {
        val p = plan()
        val others = "other/.First:: another/another.Second "
        assertEquals("$others:$me", p.withMe(others))
        assertEquals("$others:$me", p.withMe("$others:$me"))
        assertEquals("other/.First:$pkg/.Service::another/.Last", p.withMe("other/.First:$pkg/.Service::another/.Last"))
        assertEquals("$pkg/.Service", p.withMe("$pkg/.Service"))
        assertFalse(p.listed("example.application/.Service"))
    }

    @Test fun disabledOrUnauthorizedNeverWrites() {
        val p = plan()
        assertEquals(KeeperPlan.Step.NONE, p.next(false, true, null, false, 0))
        assertEquals(KeeperPlan.Step.NONE, p.next(true, false, null, false, 0))
        assertEquals(KeeperPlan.Step.NONE, p.next(true, true, me, true, 0))
    }

    @Test fun missingAddsImmediatelyButRepeatedLossBacksOff() {
        val p = plan()
        assertEquals(KeeperPlan.Step.ADD, p.next(true, true, null, false, 0))
        assertEquals(KeeperPlan.Step.NONE, p.next(true, true, null, false, 4_999))
        assertEquals(KeeperPlan.Step.ADD, p.next(true, true, null, false, 5_000))
        assertEquals(KeeperPlan.Step.NONE, p.next(true, true, null, false, 14_999))
        assertEquals(KeeperPlan.Step.ADD, p.next(true, true, null, false, 15_000))
        assertEquals(600_000L, KeeperPlan.backoff(Int.MAX_VALUE))
    }

    @Test fun aListedButUnboundServiceNeverCyclesAndKeepsTheBudgetForAnActualLoss() {
        val p = plan()
        val list = "other/.First:$pkg/.Service::another/.Last"
        assertEquals(KeeperPlan.Step.WAIT, p.next(true, true, list, false, 0))
        assertEquals(KeeperPlan.Step.WAIT, p.next(true, true, list, false, KeeperPlan.UNBOUND_MS - 1))
        for (now in listOf(10_000L, 30_000L, 120_000L, 720_000L)) {
            assertEquals(KeeperPlan.Step.NONE, p.next(true, true, list, false, now))
            assertEquals(list, p.withMe(list))
        }
        assertEquals(KeeperPlan.Step.ADD, p.next(true, true, "other/.First", false, 720_001L))
        assertEquals(KeeperPlan.Step.NONE, p.next(true, true, "other/.First", false, 725_000L))
        assertEquals(KeeperPlan.Step.ADD, p.next(true, true, "other/.First", false, 725_001L))
    }

    @Test fun switchingOffResetsTheBindingWaitAndBackoff() {
        val p = plan()
        p.next(true, true, null, false, 0)
        assertEquals(KeeperPlan.Step.NONE, p.next(false, true, me, false, 10))
        assertEquals(KeeperPlan.Step.WAIT, p.next(true, true, me, false, 20))
        assertEquals(KeeperPlan.Step.ADD, p.next(true, true, null, false, 21))
    }

    @Test fun stableConnectionResetsEvenTheLongestBackoff() {
        val p = plan()
        var now = 0L
        repeat(8) {
            assertEquals(KeeperPlan.Step.ADD, p.next(true, true, null, false, now))
            now += KeeperPlan.backoff(it + 1)
        }
        p.next(true, true, me, true, now - 590_000)
        p.next(true, true, me, true, now - 520_000)
        assertEquals(KeeperPlan.Step.ADD, p.next(true, true, null, false, now - 519_999))
    }
}
