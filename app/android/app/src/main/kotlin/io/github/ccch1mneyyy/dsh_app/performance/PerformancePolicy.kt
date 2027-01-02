package io.github.ccch1mneyyy.dsh_app.performance

import android.content.Context
import android.os.Build
import android.os.PowerManager
import org.json.JSONException
import org.json.JSONObject

/** Launch-side adapter shared by the activity shortcut and every engine launch mode. */
object PerformancePolicy {
    private const val PREFS = "FlutterSharedPreferences"
    private const val MODE = "flutter.performance.mode"
    private const val HEAP_CAP = "flutter.performance.engine_heap_cap"
    private const val SLOW_CONNECT = "flutter.performance.slow_connect"
    private const val ENGINE_PROXY = "flutter.engine.network_proxy"
    private const val AUTO_START = "flutter.auto_start_local"
    private const val ACTIVE_HOST = "flutter.active_host"
    private const val RESTORE_HOST = "flutter.remote_auto_connect_on_startup"

    /** Mirrors HostRef.decode and ActiveHostController's cold-start preference. */
    internal fun restoresRemote(restore: Boolean, raw: String?): Boolean {
        if (!restore || raw.isNullOrEmpty()) return false
        val host = try { JSONObject(raw) } catch (_: JSONException) { return false }
        if ((host.opt("id") as? String).isNullOrEmpty()) return false
        return when (host.opt("kind")) {
            "ssh", "direct", "relay", "computer" -> true
            else -> false
        }
    }

    /** Facts were read on a worker. Re-read preferences at the decision, never store a derived default. */
    fun autoStart(context: Context, profile: DeviceProfile): Boolean {
        val prefs = context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
        if (prefs.contains(AUTO_START)) return prefs.getBoolean(AUTO_START, true)
        if (restoresRemote(prefs.getBoolean(RESTORE_HOST, true), prefs.getString(ACTIVE_HOST, null))) return false
        return PerformanceRules.autoStart(profile.tier, prefs.getString(MODE, null), null, hot(context))
    }

    /** Pass the network preference to the local launcher without changing NODE_OPTIONS for child tools. */
    fun applyEngineEnvironment(
        context: Context, env: MutableMap<String, String>, argv: List<String>,
        launchEnv: Map<String, String>, safe: Boolean,
    ) {
        val p = DevicePerformance.read(context)
        val prefs = context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
        val light = PerformanceRules.lightweight(p.tier, prefs.getString(MODE, null), hot(context))
        env.putAll(PerformanceRules.engineEnvironment(
            p, light, env, PerformanceRules.manifestEnvironment(argv, launchEnv),
            slowConnect = prefs.getBoolean(SLOW_CONNECT, false),
            proxy = prefs.getString(ENGINE_PROXY, null),
            safe = safe,
            heapCap = prefs.getString(HEAP_CAP, null),
        ))
    }

    private fun hot(context: Context): Boolean = ThermalRuntime.lightweight ?: if (Build.VERSION.SDK_INT < 29) false else runCatching {
        val manager = context.getSystemService(Context.POWER_SERVICE) as? PowerManager
        (manager?.currentThermalStatus ?: 0) >= ThermalPolicy.MODERATE
    }.getOrDefault(false)
}

/** Shared only within this process. The listener's recovery hysteresis applies to later launches too. */
internal object ThermalRuntime {
    @Volatile var lightweight: Boolean? = null
}
