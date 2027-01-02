package io.github.ccch1mneyyy.dsh_app.files

import android.content.ComponentName
import android.content.Intent
import android.content.pm.ActivityInfo
import android.content.pm.ResolveInfo
import android.net.Uri
import android.provider.MediaStore
import android.test.AndroidTestCase

@Suppress("DEPRECATION")
class CameraCaptureTest : AndroidTestCase() {
    private val output = Uri.parse("content://chat/image.jpg")
    private val capture = Intent(MediaStore.ACTION_IMAGE_CAPTURE).putExtra(MediaStore.EXTRA_OUTPUT, output)

    private fun handler(name: String, exported: Boolean = true) = ResolveInfo().apply {
        activityInfo = ActivityInfo().apply {
            packageName = name
            this.name = "$name.Capture"
            this.exported = exported
        }
    }

    fun testExplicitCamerasKeepThePickersOutputAndTemporaryGrant() {
        val chooser = cameraCaptureFallback(capture) { intent ->
            when (intent.action) {
                MediaStore.INTENT_ACTION_STILL_IMAGE_CAMERA ->
                    listOf(handler("one"), handler("two"), handler("one"), handler("private"), handler("viewer"))
                MediaStore.ACTION_IMAGE_CAPTURE -> when (val pkg = intent.`package`) {
                    "one", "two" -> listOf(handler(pkg))
                    "private" -> listOf(handler(pkg, exported = false))
                    null, "viewer" -> emptyList()
                    else -> error("expected a package-scoped capture request")
                }
                else -> error("unexpected query")
            }
        }!!
        assertEquals(Intent.ACTION_CHOOSER, chooser.action)
        val first = chooser.getParcelableExtra<Intent>(Intent.EXTRA_INTENT)!!
        val other = chooser.getParcelableArrayExtra(Intent.EXTRA_ALTERNATE_INTENTS)!!.single() as Intent
        assertEquals(listOf("one", "two"), listOf(first, other).map { it.component!!.packageName })
        for (request in listOf(first, other)) {
            assertEquals(MediaStore.ACTION_IMAGE_CAPTURE, request.action)
            assertEquals(output, request.getParcelableExtra<Uri>(MediaStore.EXTRA_OUTPUT))
            assertEquals(output, request.clipData!!.getItemAt(0).uri)
            assertTrue(request.flags and Intent.FLAG_GRANT_WRITE_URI_PERMISSION != 0)
            assertTrue(request.flags and Intent.FLAG_GRANT_READ_URI_PERMISSION != 0)
        }
        assertNull(capture.component)
        assertNull(capture.clipData)
    }

    fun testWorkingSystemCameraTakesTheOriginalRoute() {
        assertNull(cameraCaptureFallback(capture) { request ->
            assertSame(capture, request)
            listOf(handler("system"))
        })
    }

    fun testNoCameraOrUnrelatedRequestsStayWithTheOriginalCaller() {
        assertNull(cameraCaptureFallback(capture) { emptyList() })
        for (request in listOf(
            Intent(Intent.ACTION_VIEW),
            Intent(MediaStore.ACTION_IMAGE_CAPTURE),
            Intent(capture).setPackage("specific"),
            Intent(capture).setComponent(ComponentName("specific", "specific.Capture")),
        )) {
            assertNull(cameraCaptureFallback(request) { error("not a generic camera request") })
        }
    }
}
