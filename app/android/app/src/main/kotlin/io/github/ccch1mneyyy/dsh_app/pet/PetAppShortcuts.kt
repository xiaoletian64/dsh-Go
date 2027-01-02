package io.github.ccch1mneyyy.dsh_app.pet

import android.content.ActivityNotFoundException
import android.content.Context
import android.content.Intent
import android.widget.Toast
import io.github.ccch1mneyyy.dsh_app.R
import io.github.ccch1mneyyy.dsh_app.i18n.AppStrings

/** Resolve at menu time, so an uninstalled app or a disabled alias leaves no dead button. */
internal fun petAppShortcut(app: Context, pkg: String, select: (() -> Unit) -> Unit): PetMenuView.Row? {
    val launcher = Intent(Intent.ACTION_MAIN).addCategory(Intent.CATEGORY_LAUNCHER).setPackage(pkg)
    val pm = app.packageManager
    val entry = pm.queryIntentActivities(launcher, 0).firstOrNull { it.activityInfo.exported } ?: return null
    val info = entry.activityInfo
    launcher.setClassName(info.packageName, info.name)
        .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_RESET_TASK_IF_NEEDED)
    return PetMenuView.Row(entry.loadLabel(pm).toString(), appIcon = entry.loadIcon(pm).mutate()) {
        select {
            try {
                app.startActivity(launcher)
            } catch (_: ActivityNotFoundException) {
                // The launcher disappeared while this menu was open.
            } catch (_: SecurityException) {
                Toast.makeText(app, AppStrings.get(app, R.string.pet_open_blocked), Toast.LENGTH_LONG).show()
            }
        }
    }
}
