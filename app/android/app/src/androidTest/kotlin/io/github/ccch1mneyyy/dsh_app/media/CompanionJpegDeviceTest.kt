package io.github.ccch1mneyyy.dsh_app.media

import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.test.InstrumentationTestCase
import java.io.ByteArrayOutputStream
import kotlin.random.Random

@Suppress("DEPRECATION")
class CompanionJpegDeviceTest : InstrumentationTestCase() {
    fun testLargeFrameResizesToTheModelBudgetAndLeavesTheSourceAlone() {
        val random = Random(17)
        val source = Bitmap.createBitmap(IntArray(1024 * 512) { random.nextInt() or 0xff000000.toInt() },
            1024, 512, Bitmap.Config.ARGB_8888)
        try {
            val out = ByteArrayOutputStream()
            assertTrue(source.compress(Bitmap.CompressFormat.JPEG, 85, out))
            val jpeg = out.toByteArray()
            assertSame(jpeg, companionJpeg(jpeg, 1024, 512, jpeg.size)!!["bytes"])
            assertTrue(jpeg.size > 96000)
            for (original in listOf(source, null)) {
                val result = companionJpeg(jpeg, 1024, 512, 96000, original)!!
                val bytes = result["bytes"] as ByteArray
                assertTrue(bytes.size in 1..96000)
                val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
                BitmapFactory.decodeByteArray(bytes, 0, bytes.size, bounds)
                assertEquals("image/jpeg", bounds.outMimeType)
                assertEquals(bounds.outWidth, result["width"])
                assertEquals(bounds.outHeight, result["height"])
                assertTrue(bounds.outWidth in 1..1023)
                assertTrue(kotlin.math.abs(bounds.outWidth - 2 * bounds.outHeight) <= 1)
            }
            assertNull(companionJpeg(jpeg, 1024, 512, 1, source))
            assertFalse(source.isRecycled)
        } finally {
            source.recycle()
        }
    }
}
