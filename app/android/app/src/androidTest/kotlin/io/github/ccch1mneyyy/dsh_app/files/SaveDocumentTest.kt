@file:Suppress("DEPRECATION")

package io.github.ccch1mneyyy.dsh_app.files

import android.app.Activity
import android.app.Instrumentation.ActivityMonitor
import android.app.Instrumentation.ActivityResult
import android.content.Intent
import android.test.ActivityInstrumentationTestCase2
import androidx.core.content.FileProvider
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.github.ccch1mneyyy.dsh_app.MainActivity
import java.io.File
import java.nio.file.Files
import java.util.concurrent.CompletableFuture
import java.util.concurrent.TimeUnit

/** Only the picker's choice is simulated. The Activity, plugin and content URI are real. */
class SaveDocumentTest : ActivityInstrumentationTestCase2<MainActivity>(MainActivity::class.java) {
    fun testCancelThenReplaceLongerDocument() {
        val host = activity
        val cache = File(host.cacheDir, "artifacts").apply { mkdirs() }
        val dir = Files.createTempDirectory(cache.toPath(), "save-").toFile()
        try {
            val source = File(dir, "source.zip").apply { writeBytes(ByteArray(65539) { it.toByte() }) }
            val original = ByteArray(source.length().toInt() + 17) { 3 }
            val target = File(dir, "destination.zip").apply { writeBytes(original) }
            val uri = FileProvider.getUriForFile(host, "${host.packageName}.files", target)
            val call = MethodCall("saveToDownloads", mapOf(
                "path" to source.path, "name" to "session.zip", "mime" to "application/zip", "chooseLocation" to true,
            ))
            fun save(code: Int): String {
                val reply = CompletableFuture<String>()
                val picker = object : ActivityMonitor() {
                    lateinit var request: Intent
                    override fun onStartActivity(intent: Intent): ActivityResult? {
                        if (intent.action != Intent.ACTION_CREATE_DOCUMENT) return null
                        request = intent
                        return ActivityResult(code, Intent().setData(uri))
                    }
                }
                instrumentation.addMonitor(picker)
                try {
                    instrumentation.runOnMainSync {
                        val plugin = host.provideFlutterEngine(host).plugins.get(FilesPlugin::class.java) as FilesPlugin
                        plugin.onMethodCall(call, object : MethodChannel.Result {
                            override fun success(result: Any?) { reply.complete(result.toString()) }
                            override fun error(errorCode: String, errorMessage: String?, errorDetails: Any?) {
                                reply.complete(errorCode)
                            }
                            override fun notImplemented() { reply.complete("notImplemented") }
                        })
                    }
                    val result = reply.get(5, TimeUnit.SECONDS)
                    assertEquals("session.zip", picker.request.getStringExtra(Intent.EXTRA_TITLE))
                    assertEquals("application/zip", picker.request.type)
                    assertTrue(picker.request.hasCategory(Intent.CATEGORY_OPENABLE))
                    return result
                } finally {
                    instrumentation.removeMonitor(picker)
                }
            }

            assertEquals("cancelled", save(Activity.RESULT_CANCELED))
            assertTrue(original.contentEquals(target.readBytes()))
            assertEquals(uri.toString(), save(Activity.RESULT_OK))
            assertTrue(source.readBytes().contentEquals(target.readBytes()))
        } finally {
            dir.deleteRecursively()
        }
    }
}
