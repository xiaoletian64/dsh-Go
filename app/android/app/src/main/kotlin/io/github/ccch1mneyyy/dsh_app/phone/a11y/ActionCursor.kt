package io.github.ccch1mneyyy.dsh_app.phone.a11y

/** One admitted main-screen stroke, in display pixels. A new action replaces it immediately. */
internal class ActionCursor(
    val x: Int, val y: Int, val durationMs: Long, val endX: Int = x, val endY: Int = y,
) {
    fun progress(elapsed: Long) = (elapsed.toFloat() / durationMs.coerceAtLeast(1)).coerceIn(0f, 1f)
    fun fade(elapsed: Long) = (1f - (elapsed - durationMs) / 320f).coerceIn(0f, 1f)
}
