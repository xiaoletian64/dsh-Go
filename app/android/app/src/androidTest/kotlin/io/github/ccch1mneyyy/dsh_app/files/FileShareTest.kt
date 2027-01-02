package io.github.ccch1mneyyy.dsh_app.files

import android.content.ClipData
import android.content.ComponentName
import android.content.Intent
import android.net.Uri
import android.test.AndroidTestCase
import io.github.ccch1mneyyy.dsh_app.share.ShareActivity

@Suppress("DEPRECATION")
class FileShareTest : AndroidTestCase() {
    private val file = Uri.parse("content://share/report.md")

    fun testDocumentImportIsNotAReaderEvenWithBothPackagesInstalled() {
        val view = Intent(Intent.ACTION_VIEW).setDataAndType(file, "application/pdf")
        val ours = ComponentName("go", ShareActivity::class.java.name)
        val chat = ComponentName("go.chat", ShareActivity::class.java.name)
        val reader = ComponentName("reader", "reader.View")
        for (chooser in listOf(true, false)) {
            assertNull(fileViewerIntent(view, chooser, ours, listOf(ours)))
            assertNull(fileViewerIntent(view, chooser, ours, listOf(ours, chat)))
        }
        assertEquals(reader, fileViewerIntent(view, false, ours, listOf(ours, reader))!!.component)
        assertSame(view, fileViewerIntent(view, false, reader, listOf(ours, reader)))
        assertNull(view.component)
    }

    fun testDocumentChooserExcludesImportsAndCarriesTheReadGrant() {
        val view = Intent(Intent.ACTION_VIEW).setDataAndType(file, "application/msword")
            .addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
        view.clipData = ClipData.newRawUri("report.doc", file)
        val ours = ComponentName("go", ShareActivity::class.java.name)
        val one = ComponentName("one", "one.Reader")
        val two = ComponentName("two", "two.Reader")
        for (force in listOf(true, false)) {
            val chooser = fileViewerIntent(view, force, if (force) one else ours, listOf(one, ours, two))!!
            assertEquals(Intent.ACTION_CHOOSER, chooser.action)
            assertEquals(ours, chooser.getParcelableArrayExtra(Intent.EXTRA_EXCLUDE_COMPONENTS)!!.single())
            val target = chooser.getParcelableExtra<Intent>(Intent.EXTRA_INTENT)!!
            assertEquals(file, target.data)
            assertEquals(file, chooser.clipData!!.getItemAt(0).uri)
            assertTrue(chooser.flags and Intent.FLAG_GRANT_READ_URI_PERMISSION != 0)
        }
        assertSame(view, fileViewerIntent(view, false, one, listOf(one, ours, two)))
    }

    fun testOnlyTheFileRecipientGetsANewTask() {
        for (multiple in listOf(false, true)) {
            val send = Intent(if (multiple) Intent.ACTION_SEND_MULTIPLE else Intent.ACTION_SEND)
                .setType("text/markdown")
                .addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
            if (multiple) send.putParcelableArrayListExtra(Intent.EXTRA_STREAM, arrayListOf(file))
            else send.putExtra(Intent.EXTRA_STREAM, file)
            val chooser = Intent.createChooser(send, "Pick a recipient")
            val originalFlags = chooser.flags
            separateShareRecipientTask(chooser)
            val target = chooser.getParcelableExtra<Intent>(Intent.EXTRA_INTENT)!!
            assertEquals(originalFlags, chooser.flags)
            assertEquals(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_GRANT_READ_URI_PERMISSION, target.flags)
            assertEquals("text/markdown", target.type)
            assertEquals(file, if (multiple) target.getParcelableArrayListExtra<Uri>(Intent.EXTRA_STREAM)!!.single()
                else target.getParcelableExtra<Uri>(Intent.EXTRA_STREAM))
        }
    }

    fun testLogShareSeparatesTheRecipientAndKeepsTheChooserInPlace() {
        val log = Intent(Intent.ACTION_SEND)
            .setType("text/plain")
            .putExtra(Intent.EXTRA_SUBJECT, "Log")
            .putExtra(Intent.EXTRA_TEXT, "First line\nSecond line")
        val chooser = Intent.createChooser(log, null)
        val originalFlags = chooser.flags
        separateShareRecipientTask(chooser)
        val target = chooser.getParcelableExtra<Intent>(Intent.EXTRA_INTENT)!!
        assertEquals(originalFlags, chooser.flags)
        assertEquals(Intent.FLAG_ACTIVITY_NEW_TASK, target.flags)
        assertEquals("Log", target.getStringExtra(Intent.EXTRA_SUBJECT))
        assertEquals("First line\nSecond line", target.getStringExtra(Intent.EXTRA_TEXT))
    }

    fun testTextViewAndIncomingSharesKeepTheirOwnLaunchFlags() {
        val text = Intent(Intent.ACTION_SEND).setType("text/plain").putExtra(Intent.EXTRA_TEXT, "note")
        val incomingText = Intent(Intent.ACTION_SEND)
            .setType("text/plain")
            .putExtra(Intent.EXTRA_SUBJECT, "Log")
            .putExtra(Intent.EXTRA_TEXT, "note")
        val view = Intent(Intent.ACTION_VIEW, file)
        val incoming = Intent(Intent.ACTION_SEND).putExtra(Intent.EXTRA_STREAM, file)
        separateShareRecipientTask(Intent.createChooser(text, null))
        separateShareRecipientTask(Intent.createChooser(view, null))
        separateShareRecipientTask(incoming)
        separateShareRecipientTask(incomingText)
        for (intent in listOf(text, view, incoming, incomingText)) assertEquals(0, intent.flags)
    }
}
