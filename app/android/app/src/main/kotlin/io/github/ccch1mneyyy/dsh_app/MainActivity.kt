package io.github.ccch1mneyyy.dsh_app

import android.Manifest
import android.app.ActivityManager
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.content.res.Configuration
import android.graphics.Color
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.view.Display
import android.view.Surface
import android.view.SurfaceHolder
import android.view.SurfaceView
import android.view.View
import android.view.ViewGroup
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.FlutterEngineCache
import io.flutter.plugin.common.MethodChannel
import io.github.ccch1mneyyy.dsh_app.companion.CompanionAssistant
import io.github.ccch1mneyyy.dsh_app.files.cameraCaptureFallback
import io.github.ccch1mneyyy.dsh_app.files.separateShareRecipientTask
import io.github.ccch1mneyyy.dsh_app.launch.LaunchScreen
import io.github.ccch1mneyyy.dsh_app.launch.LaunchThemeSync
import io.github.ccch1mneyyy.dsh_app.phone.PhoneControl
import io.github.ccch1mneyyy.dsh_app.remote.RemoteBackgroundService
import io.github.ccch1mneyyy.dsh_app.runtime.AndroidBackgroundProtection
import io.github.ccch1mneyyy.dsh_app.runtime.LaunchStart
import io.github.ccch1mneyyy.dsh_app.text.CachedTextActions
import java.lang.ref.WeakReference
import java.util.TimeZone

class MainActivity : FlutterActivity() {
    private var appChannel: MethodChannel? = null
    private var taskScreenView: View? = null
    private val assistantMain = Handler(Looper.getMainLooper())
    private var assistantYield: MethodChannel.Result? = null
    private var calendarRequest: MethodChannel.Result? = null
    private val assistantYieldTimeout = Runnable { finishAssistantYield(false) }

    /** The selection toolbar's text actions, asked of the engine once (see [CachedTextActions]). */
    private var textActions: CachedTextActions? = null

    /**
     * One engine per process, outliving this activity: swiping the app away from recents keeps
     * Dart running, and with it the event subscriptions behind turn-finished / needs-you
     * notifications. Plugins are registered once, with the engine.
     */
    override fun provideFlutterEngine(context: Context): FlutterEngine = DshFlutterEngine.getOrCreate(context)

    override fun shouldDestroyEngineWithHost(): Boolean = false

    /**
     * This activity's own <meta-data> (normal theme, Flutter deep linking off), whichever launcher
     * alias opened it: Flutter reads it for getComponentName(), which is the alias — that has
     * none of it, and is disabled once the user picks another 桌面图标 (icons/).
     */
    override fun getMetaData(): Bundle? =
        packageManager.getActivityInfo(ComponentName(this, MainActivity::class.java), PackageManager.GET_META_DATA).metaData

    // Let image_picker keep its pending file, request code, resize and cancellation flow.
    @Suppress("DEPRECATION")
    override fun startActivityForResult(intent: Intent, requestCode: Int) {
        separateShareRecipientTask(intent)
        val camera = cameraCaptureFallback(intent) {
            packageManager.queryIntentActivities(it, PackageManager.MATCH_DEFAULT_ONLY)
        }
        super.startActivityForResult(camera ?: intent, requestCode)
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        // 「打开 App 时自动启动」: DSH boots while Flutter starts, not after its first frame.
        LaunchStart.onActivityCreate(this)
        // 启动画面: the first activity of a cold start hands the system's launch window to Dart's.
        val launchVariant = LaunchScreen.onActivityCreate(this, coldDart = FlutterEngineCache.getInstance().get(ENGINE_ID) == null)
        // Recreated, or reopened from recents: the launch intent is an old notification tap or
        // link that was handled back then. Don't let the plugins route it again.
        if (savedInstanceState != null || intent.flags and Intent.FLAG_ACTIVITY_LAUNCHED_FROM_HISTORY != 0) {
            intent.action = Intent.ACTION_MAIN
            intent.replaceExtras(Bundle())
        }
        super.onCreate(savedInstanceState)
        // The cached Flutter engine can outlive this Activity and its snapshot policy.
        syncRecentsPreview()
        if (getPreferences(MODE_PRIVATE).getBoolean(HIDE_RECENTS_TASK, false)) setTaskHidden(true)
        // Fully transparent system bars, no OEM scrim behind the gesture handle.
        window.statusBarColor = Color.TRANSPARENT
        window.navigationBarColor = Color.TRANSPARENT
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            window.isNavigationBarContrastEnforced = false
            window.isStatusBarContrastEnforced = false
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) window.setDecorFitsSystemWindows(false)
        current = WeakReference(this)
        // After LaunchScreen read what this launch's splash showed: the next ones show the icon
        // (and launch screen) chosen now (Android 13+), off the UI thread.
        LaunchThemeSync.syncAsync(this, preReadVariant = launchVariant)
    }

    private fun syncRecentsPreview(hidden: Boolean? = null): Boolean? {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU) return null
        val prefs = getPreferences(MODE_PRIVATE)
        val hide = hidden ?: prefs.getBoolean(HIDE_RECENTS_PREVIEW, false)
        setRecentsScreenshotEnabled(!hide)
        if (hidden != null) prefs.edit().putBoolean(HIDE_RECENTS_PREVIEW, hide).apply()
        return hide
    }

    // Only the main task, never a separate picker, shortcut or phone-control task.
    @Suppress("DEPRECATION") // RecentTaskInfo.taskId arrived in API 29.
    private fun setTaskHidden(hidden: Boolean): Boolean {
        return try {
            val tasks = getSystemService(ActivityManager::class.java)?.appTasks ?: return false
            val task = tasks.firstOrNull { it.taskInfo.id == taskId } ?: return false
            task.setExcludeFromRecents(hidden)
            true
        } catch (e: RuntimeException) {
            android.util.Log.w("MainActivity", "Cannot change this task's Recents visibility", e)
            false
        }
    }

    override fun onMultiWindowModeChanged(isInMultiWindowMode: Boolean, newConfig: Configuration) {
        super.onMultiWindowModeChanged(isInMultiWindowMode, newConfig)
        if (!isInMultiWindowMode) {
            // Some freeform windows leave Flutter with the caption's old top inset.
            // Ask the restored window for its own insets after this configuration change.
            val decor = window.decorView
            decor.post { decor.requestApplyInsets() }
        }
    }

    override fun onConfigurationChanged(newConfig: Configuration) {
        super.onConfigurationChanged(newConfig)
        if (inForeground) applyRefreshRate()
        // Light / dark: a custom launch screen's plain splash colour (the page's) may change with it.
        LaunchThemeSync.syncAsync(this)
        // The language: other apps' text actions are named in it.
        textActions?.forget()
    }

    override fun onStart() {
        startedCount++
        super.onStart()
        RemoteBackgroundService.onHostStarted(applicationContext)
        AndroidBackgroundProtection.get(this).setAppVisible(true)
    }

    override fun onStop() {
        startedCount = (startedCount - 1).coerceAtLeast(0)
        RemoteBackgroundService.onHostStopped()
        AndroidBackgroundProtection.get(this).setAppVisible(false)
        super.onStop()
        PhoneControl.peek()?.onAppVisibilityChanged(resumed = false)
        finishAssistantYield(true)
    }

    override fun onResume() {
        super.onResume()
        if (!BuildConfig.DSH_REMOTE_CHAT) {
            io.github.ccch1mneyyy.dsh_app.companion.CompanionNoticesPlugin.refreshBindingIfEnabled(this)
        }
        io.github.ccch1mneyyy.dsh_app.phone.background.BackgroundControl.peek()?.let { bg ->
            (PhoneControl.peek()?.background ?: bg).restoreKeptChannel()
        }
        PhoneControl.peek()?.onAppVisibilityChanged(resumed = true)
        inForeground = true
        // Another app may have been changed meanwhile.
        textActions?.forget()
        applyRefreshRate()
    }

    /**
     * The window's preferred display mode, from the in-app refresh-rate setting.
     *
     * `preferredDisplayModeId = 0` means "no preference": the system picks, and its own
     * refresh-rate setting and power saving still decide. Apps that never ask stay at 60 or
     * 90 Hz on some 120 Hz phones (OriginOS, HyperOS, ColorOS); once an app does ask, those
     * systems show their per-app switch as an in-app setting – hence the setting in 设置 › 性能.
     *
     * auto: fastest mode while Flutter is producing frames, released after the last one.
     * max: pinned. system: never declared.
     */
    private val refreshSample = UiFrameRateSample()

    private fun applyRefreshRate() {
        @Suppress("DEPRECATION")
        val display = window.decorView.display ?: windowManager.defaultDisplay
        val want = if (inForeground && (refreshMode == "max" || (refreshMode != "system" && framesActive))) {
            maxDisplayMode(display)
        } else null
        refreshSample.update(want?.refreshRate, display.refreshRate)
        val target = want?.modeId ?: 0
        if (window.attributes.preferredDisplayModeId != target) {
            window.attributes = window.attributes.apply { preferredDisplayModeId = target }
        }
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.R) return
        val cached = votedView?.get()
        val view = if (cached != null && cached.isAttachedToWindow) {
            cached
        } else {
            flutterSurfaceView(findViewById<View>(FlutterActivity.FLUTTER_VIEW_ID)) ?: return
        }
        if (view !== cached) {
            votedView = WeakReference(view)
            // Coming back from the background, onResume runs before the surface is made again.
            view.holder.addCallback(object : SurfaceHolder.Callback {
                override fun surfaceCreated(holder: SurfaceHolder) = applyRefreshRate()
                override fun surfaceChanged(holder: SurfaceHolder, format: Int, width: Int, height: Int) {}
                override fun surfaceDestroyed(holder: SurfaceHolder) {}
            })
        }
        val surface = view.holder.surface
        if (surface.isValid) {
            surface.setFrameRate(want?.refreshRate ?: 0f, uiFrameRateCompatibility(Build.VERSION.SDK_INT, want != null))
        }
    }

    // The same display and resolution can offer different modes after a
    // system setting change. Read the list on a vote, never on every frame.
    private fun maxDisplayMode(display: Display): Display.Mode? {
        val now = display.mode
        return display.supportedModes
            .filter { it.physicalWidth == now.physicalWidth && it.physicalHeight == now.physicalHeight }
            .maxByOrNull { it.refreshRate }
    }

    internal fun refreshRateFacts(): Map<String, Any?> {
        val display = window.decorView.display ?: return emptyMap()
        return mapOf(
            "refreshMode" to refreshMode,
            "reportedHz" to display.refreshRate,
            "maxHz" to maxDisplayMode(display)?.refreshRate,
            "requestedHz" to refreshSample.requestedHz,
            "beforeReleaseHz" to refreshSample.beforeReleaseHz,
        )
    }

    /** Flutter's SurfaceView, which [applyRefreshRate] also votes on. */
    private var votedView: WeakReference<SurfaceView>? = null

    private fun flutterSurfaceView(view: View?): SurfaceView? {
        if (view is SurfaceView) return view
        if (view is ViewGroup) {
            for (index in 0 until view.childCount) {
                flutterSurfaceView(view.getChildAt(index))?.let { return it }
            }
        }
        return null
    }

    // A view request is independent of the voice call's window flag. Release
    // only a request we made, including when the cached engine loses this Activity.
    private fun setTaskScreenOn(on: Boolean) {
        if (!on) {
            taskScreenView?.keepScreenOn = false
            taskScreenView = null
            return
        }
        val view = window.decorView
        if (!view.keepScreenOn) {
            view.keepScreenOn = true
            taskScreenView = view
        }
    }

    override fun onPause() {
        inForeground = false
        setTaskScreenOn(false)
        applyRefreshRate()
        super.onPause()
        PhoneControl.peek()?.onAppVisibilityChanged(resumed = false)
    }

    private fun finishAssistantYield(stopped: Boolean) {
        assistantMain.removeCallbacks(assistantYieldTimeout)
        assistantYield?.success(stopped)
        assistantYield = null
    }

    /** Per activity: the handler acts on this activity, so it goes with it (see [cleanUpFlutterEngine]). */
    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        textActions = CachedTextActions.install(flutterEngine)
        appChannel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "dsh/app")
        appChannel!!.setMethodCallHandler { call, result ->
            when (call.method) {
                "getTimeZoneId" -> result.success(TimeZone.getDefault().id)
                "recentsTaskHidden" -> {
                    val prefs = getPreferences(MODE_PRIVATE)
                    val hidden = call.arguments as Boolean?
                    if (hidden != null && setTaskHidden(hidden)) prefs.edit().putBoolean(HIDE_RECENTS_TASK, hidden).apply()
                    result.success(prefs.getBoolean(HIDE_RECENTS_TASK, false))
                }
                "recentsPreviewHidden" -> result.success(syncRecentsPreview(call.arguments as Boolean?))
                "companionAssistantStatus" -> result.success(mapOf(
                    "selected" to CompanionAssistant.selected(this),
                    "sharePage" to CompanionAssistant.sharePage(this),
                    "calendarAllowed" to (checkSelfPermission(Manifest.permission.READ_CALENDAR) == PackageManager.PERMISSION_GRANTED),
                ))
                "requestCompanionCalendar" -> {
                    if (calendarRequest != null) {
                        result.success(null)
                    } else {
                        calendarRequest = result
                        try {
                            requestPermissions(arrayOf(Manifest.permission.READ_CALENDAR), CALENDAR_PERMISSION_REQUEST)
                        } catch (_: SecurityException) {
                            finishCalendarRequest(false)
                        }
                    }
                }
                "openCompanionPermissions" -> result.success(CompanionAssistant.openPermissions(this))
                "configureCompanionAssistantPage" -> {
                    CompanionAssistant.setSharePage(this, call.arguments as Boolean)
                    result.success(null)
                }
                "openCompanionAssistantSettings" -> result.success(CompanionAssistant.openSettings(this))
                "yieldCompanionAssistant" -> {
                    if (!inForeground) {
                        result.success(true)
                    } else {
                        assistantYield = result
                        if (moveTaskToBack(true)) assistantMain.postDelayed(assistantYieldTimeout, 2_000)
                        else finishAssistantYield(false)
                    }
                }
                "initializePairingScanner" -> {
                    try {
                        io.github.ccch1mneyyy.dsh_app.mlkit.MlKitRuntime.initialize(applicationContext)
                        result.success(null)
                    } catch (_: Exception) {
                        result.error("scanner_initialization_failed", "The barcode scanner could not be initialized", null)
                    }
                }
                // A browser sign-in finished (a Custom Tab on top of this task): clearing down
                // to this activity closes the tab and shows the app again.
                // 设置 → 性能 → 刷新率: auto | max | system, and whether Flutter is drawing.
                "setRefreshRateMode" -> {
                    when (call.argument<String>("mode")) {
                        "auto", "max", "system" -> refreshMode = call.argument<String>("mode")!!
                    }
                    applyRefreshRate()
                    result.success(null)
                }
                "setTaskScreenOn" -> {
                    setTaskScreenOn(inForeground && call.argument<Boolean>("on") == true)
                    result.success(null)
                }
                "setFrameActive" -> {
                    framesActive = call.argument<Boolean>("active") ?: framesActive
                    applyRefreshRate()
                    result.success(null)
                }
                "bringToFront" -> {
                    startActivity(
                        Intent(this, MainActivity::class.java)
                            .addFlags(Intent.FLAG_ACTIVITY_CLEAR_TOP or Intent.FLAG_ACTIVITY_SINGLE_TOP),
                    )
                    result.success(null)
                }
                else -> result.notImplemented()
            }
        }
    }

    override fun onRequestPermissionsResult(requestCode: Int, permissions: Array<out String>, grantResults: IntArray) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        if (requestCode == CALENDAR_PERMISSION_REQUEST) {
            // An interrupted permission dialog has an empty result. It is not a denial.
            finishCalendarRequest(grantResults.firstOrNull()?.let { it == PackageManager.PERMISSION_GRANTED })
        }
    }

    private fun finishCalendarRequest(granted: Boolean?) {
        val result = calendarRequest ?: return
        calendarRequest = null
        result.success(granted)
    }

    override fun cleanUpFlutterEngine(flutterEngine: FlutterEngine) {
        finishCalendarRequest(null)
        finishAssistantYield(false)
        setTaskScreenOn(false)
        appChannel?.setMethodCallHandler(null)
        appChannel = null
        textActions = null
        votedView = null
        super.cleanUpFlutterEngine(flutterEngine)
    }

    // Back on the home screen sends the app to the background instead of finishing the activity
    // (Android 12's default for launcher roots): coming back finds it as it was.
    override fun popSystemNavigator(): Boolean = moveTaskToBack(true)

    /** Flutter produced motion frames recently (owned solely by RefreshRateService in auto mode). */
    private var framesActive = false

    companion object {
        private const val ENGINE_ID = "dsh-main"
        private const val HIDE_RECENTS_TASK = "hide_recents_task"
        private const val HIDE_RECENTS_PREVIEW = "hide_recents_preview"
        private const val CALENDAR_PERMISSION_REQUEST = 441

        /** 设置 › 性能 › 刷新率; the Flutter side owns the stored choice. */
        private var refreshMode = "auto"

        /** Number of started [MainActivity] instances (between onStart and onStop). */
        @Volatile var startedCount = 0
            private set

        /** The activity is started (visible even while a dialog pauses it). */
        val isStarted: Boolean get() = startedCount > 0

        /** The app is on screen (resumed). */
        @Volatile var inForeground = false
            private set

        /** The activity now, for what needs one later (the splash theme of the next launches). */
        @Volatile var current: WeakReference<MainActivity>? = null
            private set
    }
}

/** Android 16 distinguishes a UI animation's minimum rate from a fixed video cadence. */
internal fun uiFrameRateCompatibility(sdk: Int, active: Boolean): Int =
    if (active && sdk >= Build.VERSION_CODES.BAKLAVA) Surface.FRAME_RATE_COMPATIBILITY_AT_LEAST
    else Surface.FRAME_RATE_COMPATIBILITY_DEFAULT

/** An idle diagnostics page can run at 60 Hz even after a 120 Hz scroll. */
internal class UiFrameRateSample {
    var requestedHz: Float? = null
        private set
    var beforeReleaseHz: Float? = null
        private set

    fun update(request: Float?, reported: Float) {
        if (request != null) {
            requestedHz = request
            beforeReleaseHz = null
        } else if (requestedHz != null && beforeReleaseHz == null) {
            beforeReleaseHz = reported
        }
    }
}
