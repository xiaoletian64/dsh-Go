package io.github.ccch1mneyyy.dsh_app.phone.a11y

/** Distinguishes an empty layout shell from a text-poor but usable view. */
internal object WindowContent {
    enum class RootGap { FRONT, PARTIAL }

    /** Some hosts return just the keyboard, status bar or our overlay through getWindows().
     * Prefer one complete snapshot. Don't lose a known occluder or mix displays on a retry. */
    fun <W> mainWindows(
        direct: List<W>?, onMain: (W) -> Boolean, app: (W) -> Boolean, id: (W) -> Int,
        fromDisplays: () -> List<W>?,
    ): List<W>? {
        val first = direct?.filter(onMain)
        if (first?.any(app) == true) return first
        val retry = fromDisplays()?.filter(onMain) ?: return first
        if (first.isNullOrEmpty()) return retry
        val ids = retry.mapTo(mutableSetOf(), id)
        return if (first.all { id(it) in ids }) retry else first
    }

    /** An individual active root can identify an app, never the rest of the window stack. */
    fun activeMainApp(rootId: Int, windowId: Int, main: Boolean, app: Boolean, active: Boolean): Boolean =
        rootId >= 0 && rootId == windowId && main && app && active

    /** A missing lower root must not hide an already readable dialog. */
    fun rootGap(readableWindows: List<UiWindow>): RootGap =
        if (readableWindows.isEmpty()) RootGap.FRONT else RootGap.PARTIAL

    fun unavailable(hidden: Boolean, unreadable: Boolean, windows: List<UiWindow>): Boolean =
        hidden || unreadable || windows.isEmpty()

    /** The accessibility tree alone never establishes screenshot protection. */
    fun readIssue(hiddenTitle: String?, unreadableTitle: String?, windows: List<UiWindow>): Pair<String, String>? {
        val name = (hiddenTitle ?: unreadableTitle)?.takeIf { it.isNotBlank() }?.let { "「$it」" } ?: ""
        return when {
            // l10n:keep agent screen result
            hiddenTitle != null -> "hidden" to "提示：无障碍未返回前台窗口${name}的根节点。无法读取或操作，请 handoff 交给用户。"
            // l10n:keep agent screen result
            unreadableTitle != null -> "unreadable" to "提示：无障碍返回了窗口${name}的节点，但没有可读取的有效内容。可用 screen 加 image 获取截图，再经确认使用 tap_xy；没有可用截图时请 handoff。"
            // l10n:keep agent screen result
            windows.isEmpty() -> "empty" to "提示：无障碍没有返回可读取的前台窗口。请检查屏幕和服务连接状态。"
            else -> null
        }
    }

    fun usable(root: UiNode?): Boolean {
        if (root == null) return false
        if (root.bounds.isEmpty) return root.children.any(::usable)
        if (!root.text.isNullOrBlank() || !root.desc.isNullOrBlank() || !root.hint.isNullOrBlank() ||
            root.clickable || root.longClickable || root.editable || root.scrollable || root.checkable ||
            root.rangeCurrent != null
        ) return true
        if (root.children.any(::usable)) return true
        // SurfaceView / TextureView and custom canvas leaves can still be used through an image.
        // Generic View and layout leaves alone are what filtered subtrees leave behind.
        val cls = root.className.substringAfterLast('.')
        if (root.children.isNotEmpty() || cls.isEmpty() || cls == "View" || cls == "ViewGroup" ||
            cls == "DecorView" || cls == "ComposeView" || cls == "AndroidComposeView" || cls.endsWith("Layout")
        ) return false
        if (cls.endsWith("SurfaceView") || cls == "TextureView" || cls.endsWith("WebView") || cls == "ImageView") return true
        return !root.className.startsWith("android.") && !root.className.startsWith("androidx.") &&
            !root.className.startsWith("com.android.")
    }

    /** Absence of the IME is only known after a successful, nonempty window enumeration. */
    fun keyboardShown(windowTypes: List<Int>?, inputMethodType: Int): Boolean? =
        windowTypes?.takeIf { it.isNotEmpty() }?.any { it == inputMethodType }
}

internal object ScreenshotClock {
    /** Android ScreenshotResult.timestamp and uptimeMillis share the millisecond uptime clock. */
    fun wallTime(timestamp: Long, uptimeMillis: Long, wallTimeMillis: Long): Long =
        wallTimeMillis - (uptimeMillis - timestamp)
}
