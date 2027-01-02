package io.github.ccch1mneyyy.dsh_app.runtime

import io.github.ccch1mneyyy.dsh_app.runtime.RuntimeController.Phase
import org.junit.Assert.*
import org.junit.Test

class InstallAlertTest {
    @Test fun onlyRealUnpacksTakeOverTheEngineService() {
        for (active in listOf(Phase.STARTING, Phase.RUNNING, Phase.STOPPING)) {
            assertFalse(active.needsUnpack(current = true, hasProcess = active == Phase.RUNNING, resetting = false))
            assertThrows(RuntimeUpgradeBlocked::class.java) {
                active.needsUnpack(current = false, hasProcess = active == Phase.RUNNING, resetting = false)
            }
        }
        assertFalse(Phase.INSTALLED.needsUnpack(true, false, false))
        assertTrue(Phase.NOT_INSTALLED.needsUnpack(false, false, false))
        assertTrue(Phase.ERROR.needsUnpack(true, false, false))
        assertThrows(RuntimeUpgradeBlocked::class.java) { Phase.ERROR.needsUnpack(true, true, false) }
        assertThrows(RuntimeUpgradeBlocked::class.java) { Phase.INSTALLED.needsUnpack(true, false, true) }
    }

    @Test fun anIncompleteProcessScanIsNotReportedAsALiveEngine() {
        DshProcess.CleanupResult(complete = true, ownedRemaining = false).requireStoppedForUpgrade()
        for ((owned, reason) in listOf(true to "running", false to "observation_failed")) {
            val error = assertThrows(RuntimeUpgradeBlocked::class.java) {
                DshProcess.CleanupResult(complete = false, ownedRemaining = owned).requireStoppedForUpgrade()
            }
            assertEquals("runtime_upgrade_blocked:$reason", error.message)
        }
    }

    @Test fun aCapturedIdentityWithUnreadableStatStillBlocksStartAndUpgrade() {
        val cleanup = DshProcess.CleanupResult(complete = false, ownedRemaining = true, observedOwned = false)
        assertTrue(cleanup.ownedRemaining)
        assertFalse(cleanup.canPruneTemp)
        val error = assertThrows(RuntimeUpgradeBlocked::class.java) { cleanup.requireStoppedForUpgrade() }
        assertEquals("runtime_upgrade_blocked:observation_failed", error.message)
    }

    @Test fun saysReadyOrStoppedToSomeoneWhoLeft() {
        assertEquals(InstallAlert.READY, InstallAlert.choose(ok = true, inForeground = false, notificationsEnabled = true))
        assertEquals(InstallAlert.FAILED, InstallAlert.choose(ok = false, inForeground = false, notificationsEnabled = true))
    }

    @Test fun staysQuietWhileTheAppIsOnScreen() {
        // The waiting page moves on (or shows the failure) by itself.
        assertNull(InstallAlert.choose(ok = true, inForeground = true, notificationsEnabled = true))
        assertNull(InstallAlert.choose(ok = false, inForeground = true, notificationsEnabled = true))
    }

    @Test fun postsNothingWhenNotificationsAreOff() {
        assertNull(InstallAlert.choose(ok = true, inForeground = false, notificationsEnabled = false))
        assertNull(InstallAlert.choose(ok = false, inForeground = false, notificationsEnabled = false))
    }
}
