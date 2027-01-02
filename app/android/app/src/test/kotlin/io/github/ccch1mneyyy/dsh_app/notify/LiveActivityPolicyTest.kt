package io.github.ccch1mneyyy.dsh_app.notify

import io.github.ccch1mneyyy.dsh_app.phone.PhoneControl
import io.github.ccch1mneyyy.dsh_app.runtime.VendorSettings
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class LiveActivityPolicyTest {
    @Test fun phoneBarStaysUntilTheCurrentTaskHasAnActiveIslandNotification() {
        assertFalse(phoneIslandShows(true, 42L, null))
        assertFalse(phoneIslandShows(true, 42L, 41L))
        assertFalse(phoneIslandShows(true, null, null))
        assertFalse(phoneIslandShows(false, 42L, 42L))
        assertTrue(phoneIslandShows(true, 42L, 42L))
    }

    @Test fun ordinaryNotificationsDoNotReplaceThePhoneBar() {
        val ongoing = android.app.Notification.FLAG_ONGOING_EVENT
        val promoted = ongoing or android.app.Notification.FLAG_PROMOTED_ONGOING
        assertFalse(phonePostIsIsland(36, ongoing, false))
        assertTrue(phonePostIsIsland(36, promoted, false))
        assertFalse(phonePostIsIsland(35, promoted, false))
        assertTrue(phonePostIsIsland(35, ongoing, true))
    }

    @Test fun privatePhoneNoticeKeepsControlsAndApprovalStatusWithoutTheAppOrAction() {
        val original = PhoneControl.LiveTask(73L, "免确认 · DSH 正在操作 · 输入订单号", "购物", paused = true)
        val safe = original.redacted("DSH 正在操作手机", "已暂停", "免确认 · %1\$s", "免确认")
        assertEquals("DSH 正在操作手机 · 已暂停 · 免确认", safe.line)
        assertNull(safe.app) // No matching label for the cached app icon either.
        assertEquals(73L, safe.id)
        assertTrue(safe.paused)
        assertEquals("购物", original.app)
        assertEquals("免确认 · DSH 正在操作 · 输入订单号", original.line)
    }

    @Test fun privatePhoneNoticeDoesNotGuessApprovalFromAnActionOrMissingLine() {
        for (line in listOf(null, "Tap No approval needed · Pay")) {
            val task = PhoneControl.LiveTask(28L, line, "Store", paused = false)
            val safe = task.redacted("Running", "Paused", "No approval needed · %s", "No approval needed")
            assertEquals(PhoneControl.LiveTask(28L, "Running", null, paused = false), safe)
        }
    }

    private fun content(kind: LiveContent.Kind) = LiveContent(
        kind = kind,
        title = "Chat",
        text = "Working",
        chip = "Work",
        publicText = "DSH is working",
    )

    @Test fun nullTransitionHoldsOnlyForActiveRunningAndCancelsOtherwise() {
        val running = content(LiveContent.Kind.RUNNING)
        // Normal turn-end gap while waiting for Dart's 1.5s doneHold -> HOLD to prevent flicker.
        assertEquals(
            LiveNullAction.HOLD,
            decideNullTransition(permitted = true, explicitClear = false, currentShown = running, holdExpired = false),
        )
        // Hold window expired -> CANCEL_NOW.
        assertEquals(
            LiveNullAction.CANCEL_NOW,
            decideNullTransition(permitted = true, explicitClear = false, currentShown = running, holdExpired = true),
        )
        // Disabled / permission revoked -> CANCEL_NOW immediately.
        assertEquals(
            LiveNullAction.CANCEL_NOW,
            decideNullTransition(permitted = false, explicitClear = false, currentShown = running, holdExpired = false),
        )
        // Explicit clear() -> CANCEL_NOW immediately.
        assertEquals(
            LiveNullAction.CANCEL_NOW,
            decideNullTransition(permitted = true, explicitClear = true, currentShown = running, holdExpired = false),
        )
        // Non-running states and null never hold.
        for (kind in listOf(LiveContent.Kind.DONE, LiveContent.Kind.FAILED, LiveContent.Kind.WAITING, LiveContent.Kind.PHONE)) {
            assertEquals(
                LiveNullAction.CANCEL_NOW,
                decideNullTransition(permitted = true, explicitClear = false, currentShown = content(kind), holdExpired = false),
            )
        }
        assertEquals(
            LiveNullAction.CANCEL_NOW,
            decideNullTransition(permitted = true, explicitClear = false, currentShown = null, holdExpired = false),
        )
    }

    @Test fun throttleDelayRespectsMinGapAndImmediateBypass() {
        assertEquals(400L, throttleDelayMs(lastPostedAtMs = 1_000L, nowMs = 1_200L, minGapMs = 600L))
        assertEquals(0L, throttleDelayMs(lastPostedAtMs = 1_000L, nowMs = 1_600L, minGapMs = 600L))
        assertEquals(0L, throttleDelayMs(lastPostedAtMs = 1_000L, nowMs = 2_000L, minGapMs = 600L))
        assertEquals(0L, throttleDelayMs(lastPostedAtMs = 1_000L, nowMs = 1_100L, minGapMs = 600L, immediate = true))
    }

    @Test fun liveStatusExposesFocusNeedsEnableChannelBlockedAndBackend() {
        // HyperOS with Focus protocol present, but user has not enabled Focus yet (Android 15).
        val hyperOsOff = computeLiveStatus(
            canPromote = false,
            promotionPageAvailable = false,
            focusProtocol = 2,
            focusAllowed = false,
            channelBlocked = false,
            promotable = null,
            sdk = 35,
            vendor = VendorSettings.XIAOMI,
        )
        assertTrue(hyperOsOff.supported)
        assertFalse(hyperOsOff.allowed)
        assertTrue(hyperOsOff.focusNeedsEnable)
        assertTrue(hyperOsOff.settings)
        assertEquals("none", hyperOsOff.backend)

        // Android 16 promoted ongoing, but dsh-live channel silenced/minimized.
        val channelMuted = computeLiveStatus(
            canPromote = true,
            promotionPageAvailable = true,
            focusProtocol = 0,
            focusAllowed = false,
            channelBlocked = true,
            promotable = false,
            sdk = 36,
            vendor = VendorSettings.OPPO,
        )
        assertTrue(channelMuted.supported)
        assertFalse(channelMuted.allowed)
        assertTrue(channelMuted.channelBlocked)
        assertTrue(channelMuted.canPromote)
        assertFalse(channelMuted.focusNeedsEnable)
        assertEquals("android16", channelMuted.backend)
        assertEquals(false, channelMuted.toMap()["promotable"])

        // HyperOS 3.1+ with both Android 16 promotion and Xiaomi Focus enabled.
        val dual = computeLiveStatus(
            canPromote = true,
            promotionPageAvailable = true,
            focusProtocol = 3,
            focusAllowed = true,
            channelBlocked = false,
            promotable = true,
            sdk = 36,
            vendor = VendorSettings.XIAOMI,
        )
        assertTrue(dual.supported)
        assertTrue(dual.allowed)
        assertFalse(dual.focusNeedsEnable)
        assertEquals("android16+xiaomi_focus", dual.backend)
        assertEquals(true, dual.toMap()["xiaomiFocus"])
        assertEquals(true, dual.toMap()["focusAllowed"])
        assertEquals(true, dual.toMap()["promotable"])

        // HyperOS Focus only (API 35).
        val focusOnly = computeLiveStatus(
            canPromote = false,
            promotionPageAvailable = false,
            focusProtocol = 2,
            focusAllowed = true,
            channelBlocked = false,
            promotable = null,
            sdk = 35,
            vendor = VendorSettings.XIAOMI,
        )
        assertTrue(focusOnly.supported)
        assertTrue(focusOnly.allowed)
        assertEquals("xiaomi_focus", focusOnly.backend)
        assertNull(focusOnly.toMap()["promotable"])

        // Unsupported older Android.
        val old = computeLiveStatus(
            canPromote = false,
            promotionPageAvailable = false,
            focusProtocol = 0,
            focusAllowed = false,
            channelBlocked = false,
            promotable = null,
            sdk = 34,
            vendor = VendorSettings.VIVO,
        )
        assertFalse(old.supported)
        assertFalse(old.allowed)
        assertFalse(old.settings)
        assertFalse(old.focusNeedsEnable)
        assertEquals("none", old.backend)
    }

    @Test fun islandSupportAllowsPixelSamsungAndGlobalVivoWhenPromotable() {
        // Pixel (vendor == null) with Android 16 promotion active.
        assertEquals(true to true, computeIslandSupport(null, canPromote = true, focusAllowed = false, enabled = true, posts = true))
        // Samsung One UI 8+ with Android 16 promotion active.
        assertEquals(true to true, computeIslandSupport(VendorSettings.SAMSUNG, canPromote = true, focusAllowed = false, enabled = true, posts = true))
        // Global vivo OriginOS 6 QPR1+ with Android 16 promotion active.
        assertEquals(true to true, computeIslandSupport(VendorSettings.VIVO, canPromote = true, focusAllowed = false, enabled = true, posts = true))
        // CN vivo OriginOS 6 QPR0 (no promotion, no Focus).
        assertEquals(false to false, computeIslandSupport(VendorSettings.VIVO, canPromote = false, focusAllowed = false, enabled = true, posts = true))
        // The permission page is reachable but promotion is off. Keep using the overlay.
        assertEquals(
            true to false,
            computeIslandSupport(
                VendorSettings.VIVO, canPromote = false, focusAllowed = false,
                enabled = true, posts = true, promotionPageAvailable = true,
            ),
        )
        // ColorOS / MagicOS still report vendor support before promotion is toggled on.
        assertEquals(true to false, computeIslandSupport(VendorSettings.OPPO, canPromote = false, focusAllowed = false, enabled = true, posts = true))
        assertEquals(true to false, computeIslandSupport(VendorSettings.HONOR, canPromote = false, focusAllowed = false, enabled = true, posts = true))
        // Blocked channel prevents showing even when promotion is granted.
        assertEquals(true to false, computeIslandSupport(null, canPromote = true, focusAllowed = false, enabled = true, posts = false))
    }

    @Test fun approvalActionPayloadMatchesWireContractAndLegacyKeys() {
        val payload = buildApprovalActionPayload(
            host = "{\"kind\":\"ssh\",\"id\":\"lab\"}",
            group = "ssh:lab|s9",
            sessionId = "s9",
            requestId = "evt-7",
            decision = "allowed-once",
        )
        assertEquals("approval", payload["kind"])
        assertEquals("{\"kind\":\"ssh\",\"id\":\"lab\"}", payload["host"])
        assertEquals("ssh:lab|s9", payload["group"])
        assertEquals("evt-7", payload["key"])
        assertEquals("s9", payload["sessionId"])
        assertEquals("evt-7", payload["eventId"])
        assertEquals("evt-7", payload["requestId"])
        assertEquals("allowed-once", payload["decision"])
        // Never emit HarmonyOS-only envelope fields on Android.
        assertFalse(payload.containsKey("actionId"))
        assertFalse(payload.containsKey("requestToken"))

        // ChatNotifier preserves a distinct notification key when key != eventId.
        val distinctKey = buildApprovalActionPayload(
            host = "{\"kind\":\"local\",\"id\":\"local\"}",
            group = "local:local|s1",
            sessionId = "s1",
            requestId = "evt-9",
            decision = "rejected",
            key = "custom-key",
        )
        assertEquals("custom-key", distinctKey["key"])
        assertEquals("evt-9", distinctKey["eventId"])
        assertEquals("evt-9", distinctKey["requestId"])
    }

    @Test fun android16PromotionConstantsRemainStringLiterals() {
        assertEquals("android.requestPromotedOngoing", LiveActivity.EXTRA_REQUEST_PROMOTED_ONGOING)
        assertEquals("android.settings.APP_NOTIFICATION_PROMOTION_SETTINGS", LiveActivity.ACTION_APP_NOTIFICATION_PROMOTION_SETTINGS)
    }

    @Test fun hyperOsTitleOnlyChipShowsStatusAndKeepsDetailsInTheCard() {
        val run = LiveContent(
            kind = LiveContent.Kind.RUNNING,
            title = "周末讨论",
            text = "正在干活 · 3 个对话在跑",
            publicText = "DSH 正在工作",
            chip = "工作中",
            focusChip = "干活中",
            sinceMs = 10L,
            badgeCount = 2,
        )
        val (title, body) = liveUpdateLines(run, run.text, VendorSettings.XIAOMI, 37)
        assertEquals("干活中", title)
        assertEquals("周末讨论 · 正在干活 · 3 个对话在跑", body)
        assertEquals("+2", liveBadgeSubText(run.badgeCount, locked = false))
        assertNull(run.chipWords) // Keep the system chronometer on devices showing it.
        assertEquals(
            "干活中" to "周末讨论",
            liveUpdateLines(run.copy(sinceMs = null), "干活中", VendorSettings.XIAOMI, 36),
        )
        val hidden = run.copy(title = "DSH Go", text = run.publicText)
        val safe = liveUpdateLines(hidden, hidden.text, VendorSettings.XIAOMI, 36)
        assertEquals("干活中", safe.first)
        assertFalse(safe.second.contains(run.title))
        assertFalse(safe.second.contains(run.text))
        assertFalse(XiaomiFocus.param(run, locked = true).contains(run.title))
        val legacy = run.copy(chip = null, focusChip = null)
        assertFalse(liveUpdateLines(legacy, legacy.text, VendorSettings.XIAOMI, 37).first.contains(run.title))
    }

    @Test fun onlyRunningAndroidLiveUpdatesOnXiaomiChangeTheirNativeTitle() {
        val run = LiveContent(LiveContent.Kind.RUNNING, "任务", "正在干活", "干活中", "工作中")
        val original = run.title to run.text
        assertEquals(original, liveUpdateLines(run, run.text, VendorSettings.XIAOMI, 35))
        assertEquals(original, liveUpdateLines(run, run.text, VendorSettings.OPPO, 36))
        assertEquals(original, liveUpdateLines(run, run.text, null, 37))
        for (other in LiveContent.Kind.values().filter { it != LiveContent.Kind.RUNNING }) {
            val processing = run.copy(kind = other)
            assertEquals("任务" to "处理中", liveUpdateLines(processing, "处理中", VendorSettings.XIAOMI, 37))
        }
    }

    @Test fun colorOsLiveUpdatesKeepTheCountInTheBody() {
        assertTrue(liveBadgeInBody(VendorSettings.OPPO, 36))
        assertFalse(liveBadgeInBody(VendorSettings.OPPO, 35))
        assertFalse(liveBadgeInBody(VendorSettings.VIVO, 36))
        assertEquals("思考中 · +2", formatLiveExpandedBody("思考中 · +2", 2, locked = false, processingApproval = false))
    }

    @Test fun badgeSubTextAndExpandedBodySurfaceConcurrentCountSafely() {
        // Unlocked with badgeCount > 0 shows +N in header subText and expanded BigTextStyle.
        assertEquals("+2", liveBadgeSubText(badgeCount = 2, locked = false))
        assertEquals(
            "Run: git push · +2",
            formatLiveExpandedBody("Run: git push", badgeCount = 2, locked = false, processingApproval = false),
        )
        assertEquals(
            "+3",
            formatLiveExpandedBody("", badgeCount = 3, locked = false, processingApproval = false),
        )
        // Avoid duplicating +N when already present in bodyText.
        assertEquals(
            "Pending · +2",
            formatLiveExpandedBody("Pending · +2", badgeCount = 2, locked = false, processingApproval = false),
        )

        // Zero count, locked screen, or in-flight approval processing keep text clean/redacted.
        assertNull(liveBadgeSubText(badgeCount = 0, locked = false))
        assertNull(liveBadgeSubText(badgeCount = 2, locked = true))
        assertEquals(
            "Run: git push",
            formatLiveExpandedBody("Run: git push", badgeCount = 2, locked = true, processingApproval = false),
        )
        assertEquals(
            "Processing",
            formatLiveExpandedBody("Processing", badgeCount = 2, locked = false, processingApproval = true),
        )
    }
}
