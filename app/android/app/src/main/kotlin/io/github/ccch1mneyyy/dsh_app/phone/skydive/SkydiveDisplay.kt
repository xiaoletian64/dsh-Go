package io.github.ccch1mneyyy.dsh_app.phone.skydive

import android.graphics.Point
import android.hardware.display.DisplayManager
import android.view.Display

/** Read the same oriented display pixels for projection, UI assistance and both input paths.
 * Window metrics may follow a fixed-orientation activity, panel modes ignore resolution overrides. */
@Suppress("DEPRECATION")
internal fun DisplayManager.mainScreenGeometry(): MainScreenGeometry? {
    val display = getDisplay(Display.DEFAULT_DISPLAY) ?: return null
    val size = Point()
    display.getRealSize(size)
    if (size.x <= 0 || size.y <= 0) return null
    return MainScreenGeometry(size.x, size.y, display.rotation)
}
