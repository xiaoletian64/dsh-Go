package io.github.ccch1mneyyy.dsh_app.phone.background

import kotlin.math.roundToInt

// Pure decision logic for 不打扰模式: display sizing, the hard-gate on which
// screens/windows must be handed back, and the sensitive-action test. No Android types,
// so it is unit-tested on the JVM and shared by the engine and the driver.

object BackgroundPolicy {
    /** User-selected viewport, fixed for one BackgroundDisplay instance, not a logical task. */
    enum class Viewport(val preset: String) {
        PORTRAIT("portrait"), LANDSCAPE("landscape"), DEVICE("device"), DEVICE_LANDSCAPE("deviceLandscape");

        fun supported(version: Any?, deviceVersion: Any?, deviceLandscapeVersion: Any? = null): Boolean = when (this) {
            PORTRAIT -> true // Legacy peers create a portrait display.
            LANDSCAPE -> version == 1
            DEVICE -> version == 1 && deviceVersion == 1
            DEVICE_LANDSCAPE -> version == 1 && deviceVersion == 1 && deviceLandscapeVersion == 1
        }

        fun metrics(mainDisplay: () -> ViewportMetrics?): ViewportMetrics? = when (this) {
            PORTRAIT -> ViewportMetrics(720, 1600, 320)
            LANDSCAPE -> ViewportMetrics(1600, 720, 320)
            DEVICE, DEVICE_LANDSCAPE -> mainDisplay()?.fit(forceLandscape = this == DEVICE_LANDSCAPE)
        }

        companion object {
            fun parse(value: Any?): Viewport? = entries.firstOrNull { it.preset == value }
        }
    }

    data class ViewportMetrics(val width: Int, val height: Int, val densityDpi: Int) {
        /** Preserve the main screen's layout in dp within the existing display and OCR budgets. */
        fun fit(forceLandscape: Boolean = false): ViewportMetrics? {
            val shortSide = minOf(width, height)
            if (shortSide <= 0 || densityDpi <= 0) return null
            val short = minOf(shortSide, 1080)
            val scale = short.toDouble() / shortSide
            val long = (maxOf(width, height) * scale).roundToInt().coerceAtMost(short * 3)
            val dpi = (densityDpi * scale).roundToInt().coerceAtLeast(1)
            return if (forceLandscape || width > height) ViewportMetrics(long, short, dpi) else ViewportMetrics(short, long, dpi)
        }
    }

    /** Lowest Android the trusted, own-focus virtual display needs (OWN_FOCUS is 14+). */
    const val MIN_SDK = 34

    enum class Unready { OFF, ANDROID, SWITCHING, CHANNEL, UNKNOWN_MODE }

    /**
     * Why the selected mode is not ready, or null. The whole admission model: a mode other than
     * off, Android 14+, no channel switch in progress, and the channel's own reason (not installed,
     * not running, not authorized, not connected). Self-check results are not an input.
     */
    fun unready(mode: String, androidOk: Boolean, switching: Boolean, channelReason: String?): Unready? = when {
        mode == "off" -> Unready.OFF
        mode !in setOf("shizuku", "sui", "root", "adb") -> Unready.UNKNOWN_MODE
        !androidOk -> Unready.ANDROID
        switching -> Unready.SWITCHING
        channelReason != null -> Unready.CHANNEL
        else -> null
    }

    data class Capacity(val effective: Int, val reason: String?)

    /**
     * Background slots a new task may take now. [busy] is real momentary occupancy only (a channel
     * switch, a self-check run, a screen-off interruption, a keep restore). [peerLimit] is what the
     * live link carries, 0 when there is none.
     */
    fun capacity(mode: String, androidOk: Boolean, busy: Boolean, peerLimit: Int, configured: Int): Capacity = when {
        mode == "off" -> Capacity(0, "off")
        !androidOk -> Capacity(0, "unsupported")
        busy -> Capacity(0, "busy")
        peerLimit <= 0 -> Capacity(0, "connectionRequired")
        peerLimit < configured -> Capacity(peerLimit, "transportSerial")
        else -> Capacity(configured, null)
    }

    /**
     * Legacy request sizing, retaining its portrait-normalized aspect semantics.
     * Fixed viewport presets use Viewport instead; reversing these aspect arguments is not landscape.
     */
    fun displaySize(shortSide: Int, aspectW: Int, aspectH: Int): IntArray {
        val short = (shortSide / 2 * 2).coerceIn(360, 1080)
        val w = minOf(aspectW, aspectH).coerceAtLeast(1)
        val h = maxOf(aspectW, aspectH).coerceAtLeast(1)
        var long = (short.toLong() * h / w).toInt()
        long = (long / 2 * 2).coerceIn(short, short * 3)
        return intArrayOf(short, long)
    }

    /** True when this window must be handed back to the user rather than driven. */
    fun mustHandBack(secure: Boolean, locked: Boolean): Boolean = secure || locked

    /** Whether an action on an element needs confirmation, from its flags + label. */
    fun needsConfirm(flags: Int, label: String, submit: Boolean, firstInApp: Boolean): Boolean {
        if (firstInApp) return true
        if (submit) return true
        if (flags and Proto.FLAG_SENSITIVE != 0) return true
        return BackgroundTree.isSensitiveLabel(label)
    }
}
