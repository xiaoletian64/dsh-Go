package io.github.ccch1mneyyy.dsh_app.share

import io.github.ccch1mneyyy.dsh_app.i18n.AppStrings
import io.github.ccch1mneyyy.dsh_app.R
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Handler
import android.os.Looper
import android.provider.OpenableColumns
import android.view.DragAndDropPermissions
import android.view.DragEvent
import android.view.View
import android.webkit.MimeTypeMap
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.embedding.engine.plugins.activity.ActivityAware
import io.flutter.embedding.engine.plugins.activity.ActivityPluginBinding
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.PluginRegistry
import java.io.File
import java.io.FileNotFoundException
import java.util.concurrent.Executors

/**
 * Text, images and files shared to the app from other apps: MethodChannel `dsh/share`.
 *
 * [ShareActivity] (the share sheet's target) forwards every ACTION_SEND / ACTION_SEND_MULTIPLE / ACTION_VIEW / ACTION_PROCESS_TEXT
 * to MainActivity as [ACTION_SHARE]; this plugin takes it from the launch intent (cold start) or
 * onNewIntent, copies the shared files into `cache/share/<slot>/` off the main thread (photos
 * scaled to [ShareImages.MAX_SIDE], see there) and pushes one `share` call to Dart:
 *
 * ```
 * {text, subject, sessionHint?,
 *  files:   [{path, name, mime, size}],              // readable with dart:io
 *  skipped: [{name, reason: too_large | unreadable | too_many}]}
 * ```
 *
 * Dart calls `ready` once its handler is set; shares that arrive before are held and delivered
 * in order on `ready` (the same contract as links/LinksPlugin).
 *
 * Only `content:` URIs of other apps are read: a `file:` URI or one of this app's own providers
 * would let any app have dsh-go attach its private files to a message.
 */
class SharePlugin : FlutterPlugin, ActivityAware, MethodChannel.MethodCallHandler, PluginRegistry.NewIntentListener {

    private lateinit var context: Context
    private lateinit var methods: MethodChannel
    private var activity: ActivityPluginBinding? = null
    private var ready = false
    private val pending = ArrayList<Map<String, Any?>>()
    private val main = Handler(Looper.getMainLooper())
    private var slotSeq = 0

    /** One share at a time, in arrival order. */
    private val worker = Executors.newSingleThreadExecutor { r -> Thread(r, "dsh-share").apply { isDaemon = true } }

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        context = binding.applicationContext
        methods = MethodChannel(binding.binaryMessenger, CHANNEL).also { it.setMethodCallHandler(this) }
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        methods.setMethodCallHandler(null)
        ready = false
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "ready" -> {
                ready = true
                val held = ArrayList(pending)
                pending.clear()
                result.success(true)
                for (event in held) methods.invokeMethod("share", event)
            }
            else -> result.notImplemented()
        }
    }

    // ActivityAware

    override fun onAttachedToActivity(binding: ActivityPluginBinding) {
        activity = binding
        binding.addOnNewIntentListener(this)
        binding.activity.findViewById<View>(android.R.id.content)?.setOnDragListener { _, event ->
            when (event.action) {
                DragEvent.ACTION_DRAG_STARTED -> ready && event.localState == null
                DragEvent.ACTION_DROP -> takeDrop(event)
                else -> false
            }
        }
        val launch = binding.activity.intent ?: return
        if ((launch.flags and Intent.FLAG_ACTIVITY_LAUNCHED_FROM_HISTORY) != 0) return
        take(launch)
    }

    override fun onDetachedFromActivityForConfigChanges() = onDetachedFromActivity()

    override fun onReattachedToActivityForConfigChanges(binding: ActivityPluginBinding) = onAttachedToActivity(binding)

    override fun onDetachedFromActivity() {
        activity?.activity?.findViewById<View>(android.R.id.content)?.setOnDragListener(null)
        activity?.removeOnNewIntentListener(this)
        activity = null
    }

    override fun onNewIntent(intent: Intent): Boolean = take(intent)

    /** Starts reading what [intent] shares; false when it isn't a share. */
    private fun take(intent: Intent): Boolean {
        if (intent.action != ACTION_SHARE) return false
        // A warm launch can become the next activity binding's launch intent.
        if (intent.getBooleanExtra(EXTRA_TAKEN, false)) return true
        intent.putExtra(EXTRA_TAKEN, true)
        val share = Received(
            text = textOf(intent),
            subject = intent.getStringExtra(Intent.EXTRA_SUBJECT)?.trim()?.takeIf { it.isNotEmpty() },
            streams = streamsOf(intent),
            type = intent.type,
        )
        if (share.text == null && share.streams.isEmpty()) return true
        // A sender may suggest a search in the destination picker. It cannot
        // name a draft directly as a local drag-and-drop event can.
        val action = intent.getStringExtra(EXTRA_SENT_AS)
        val sessionHint = if (action == Intent.ACTION_SEND) {
            intent.getStringExtra(EXTRA_SESSION_ID)?.trim()?.ifEmpty { null }
        } else null
        enqueue(share, sessionHint = sessionHint, selection = action == Intent.ACTION_PROCESS_TEXT)
        return true
    }

    /** Only a real drop can target the open draft. Capture it before copying,
     * and hold the system's temporary URI grant only until that copy finishes. */
    private fun takeDrop(event: DragEvent): Boolean {
        val clip = event.clipData ?: return false
        val streams = (0 until clip.itemCount).mapNotNull { clip.getItemAt(it).uri }.distinct()
        if (streams.isEmpty()) return false
        val grant = activity?.activity?.requestDragAndDropPermissions(event) ?: return false
        val share = Received(null, null, streams, null)
        methods.invokeMethod("dropTarget", null, object : MethodChannel.Result {
            override fun success(result: Any?) = enqueue(share, result as? String, grant)
            override fun error(code: String, message: String?, details: Any?) = success(null)
            override fun notImplemented() = success(null)
        })
        return true
    }

    private fun enqueue(
        share: Received,
        target: String? = null,
        grant: DragAndDropPermissions? = null,
        sessionHint: String? = null,
        selection: Boolean = false,
    ) {
        worker.execute {
            val event = try {
                read(share)
            } catch (_: Throwable) {
                mapOf("text" to share.text, "subject" to share.subject, "files" to emptyList<Any>(),
                    "skipped" to share.streams.map { skip(null, "unreadable") })
            }
            main.post {
                grant?.release()
                deliver(when {
                    selection -> event + ("selection" to true)
                    target != null -> event + ("dropTarget" to target)
                    sessionHint != null -> event + ("sessionHint" to sessionHint)
                    else -> event
                })
            }
        }
    }

    private class Received(val text: String?, val subject: String?, val streams: List<Uri>, val type: String?)

    // Reading

    private fun read(share: Received): Map<String, Any?> {
        val files = ArrayList<Map<String, Any?>>()
        val skipped = ArrayList<Map<String, Any?>>()
        if (share.streams.isNotEmpty()) {
            val dir = File(context.cacheDir, "share").apply { mkdirs() }
            ShareNames.pruneSlots(dir, KEEP_SLOTS - 1)
            val slot = File(dir, "${System.currentTimeMillis().toString(36)}-${slotSeq++}").apply { mkdirs() }
            var total = 0L
            for ((index, uri) in share.streams.withIndex()) {
                if (index >= MAX_ITEMS) {
                    skipped += skip(null, "too_many")
                    continue
                }
                val item = readOne(uri, slot, if (share.streams.size == 1) share.type else null)
                if (item.file == null) {
                    skipped += skip(item.name, item.problem ?: "unreadable")
                    continue
                }
                val nextTotal = total + item.file.length()
                if (nextTotal > MAX_TOTAL_BYTES) {
                    item.file.delete()
                    skipped += skip(item.name, "too_large")
                    continue
                }
                total = nextTotal
                files += mapOf(
                    "path" to item.file.absolutePath,
                    "name" to item.file.name,
                    "mime" to item.mime,
                    "size" to item.file.length(),
                )
            }
        }
        return mapOf("text" to share.text, "subject" to share.subject, "files" to files, "skipped" to skipped)
    }

    private class Item(val file: File?, val name: String?, val mime: String?, val problem: String? = null)

    private fun readOne(uri: Uri, slot: File, fallbackType: String?): Item {
        if (!externalShareSource(uri.scheme, uri.authority, context.packageName)) {
            return Item(null, null, null, "unreadable")
        }
        val resolver = context.contentResolver
        var name: String? = null
        var size = -1L
        try {
            resolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME, OpenableColumns.SIZE), null, null, null)?.use {
                if (it.moveToFirst()) {
                    val n = it.getColumnIndex(OpenableColumns.DISPLAY_NAME)
                    val s = it.getColumnIndex(OpenableColumns.SIZE)
                    if (n >= 0 && !it.isNull(n)) name = it.getString(n)
                    if (s >= 0 && !it.isNull(s)) size = it.getLong(s)
                }
            }
        } catch (_: Exception) {
            // Some providers answer only openInputStream.
        }
        val mime = (try { resolver.getType(uri) } catch (_: Exception) { null })
            ?: fallbackType?.takeUnless { it.contains('*') }
        val shown = ShareNames.withExtension(
            ShareNames.safeName(name ?: uri.lastPathSegment ?: ShareNames.fallbackName(mime,
                AppStrings.get(context, R.string.share_file), AppStrings.get(context, R.string.share_image),
                AppStrings.get(context, R.string.share_video), AppStrings.get(context, R.string.share_audio),
                AppStrings.get(context, R.string.share_text))),
            extensionOf(mime),
        )
        val target = ShareNames.unique(slot, shown)

        val image = ShareImages.scalable(mime)
        fun resized(source: Uri): File? = try {
            ShareImages.prepare(resolver, source, target)
        } catch (_: Throwable) {
            // Undecodable here: keep the original when it fits.
            null
        }
        val copy = try {
            if (size > MAX_FILE_BYTES) null else copySharedFile(
                target, MAX_FILE_BYTES,
                prepare = if (image) { raw -> resized(Uri.fromFile(raw)) } else null,
            ) {
                try {
                    resolver.openInputStream(uri)
                } catch (missing: FileNotFoundException) {
                    // A virtual image may only be available through its typed representation.
                    if (!image) throw missing
                    resolver.openTypedAssetFileDescriptor(uri, "image/*", null)?.createInputStream()
                }
            }
        } catch (_: Exception) {
            return Item(null, shown, mime, "unreadable")
        }
        if (copy == null) {
            // Oversize photos can still fit after sampling directly from the source.
            if (image) resized(uri)?.let { return Item(it, shown, ShareImages.mimeOf(it)) }
            return Item(null, shown, mime, "too_large")
        }
        return Item(copy.file, shown, if (copy.resized) ShareImages.mimeOf(copy.file) else mime)
    }

    private fun extensionOf(mime: String?): String? = when (mime) {
        null -> null
        ShareNames.SHARE_CODE_MIME -> ShareNames.SHARE_CODE_EXTENSION
        else -> MimeTypeMap.getSingleton().getExtensionFromMimeType(mime)
    }

    private fun skip(name: String?, reason: String): Map<String, Any?> = mapOf("name" to name, "reason" to reason)

    // Delivery

    private fun deliver(event: Map<String, Any?>) {
        if (ready) methods.invokeMethod("share", event) else pending += event
    }

    companion object {
        const val CHANNEL = "dsh/share"
        const val ACTION_SHARE = "io.github.ccch1mneyyy.dsh_app.action.SHARE"

        /** The action the sender used (ACTION_SEND / ACTION_SEND_MULTIPLE / ACTION_VIEW / ACTION_PROCESS_TEXT). */
        const val EXTRA_SENT_AS = "io.github.ccch1mneyyy.dsh_app.share.SENT_AS"
        private const val EXTRA_SESSION_ID = "io.github.ccch1mneyyy.dsh_app.extra.SESSION_ID"
        private const val EXTRA_TAKEN = "io.github.ccch1mneyyy.dsh_app.share.TAKEN"

        /** The composer's limit (lib/state/attachments.dart `maxAttachments`). */
        const val MAX_ITEMS = 20

        /** `maxFileBytes` there. */
        const val MAX_FILE_BYTES = 200L * 1024 * 1024

        /** All files of one share: the memory budget on the Dart side until sent. */
        const val MAX_TOTAL_BYTES = 400L * 1024 * 1024
        const val MAX_TEXT_CHARS = 200_000
        private const val KEEP_SLOTS = 4

        /** The shared streams: EXTRA_STREAM (one or a list), else the ClipData URIs. */
        @Suppress("DEPRECATION")
        fun streamsOf(intent: Intent): List<Uri> {
            val found = LinkedHashSet<Uri>()
            val extra: Any? = try {
                intent.extras?.get(Intent.EXTRA_STREAM)
            } catch (_: Exception) {
                null
            }
            when (extra) {
                is Uri -> found += extra
                is ArrayList<*> -> for (item in extra) if (item is Uri) found += item
            }
            if (found.isEmpty()) {
                val clip = intent.clipData
                if (clip != null) for (i in 0 until clip.itemCount) clip.getItemAt(i).uri?.let { found += it }
            }
            return found.toList()
        }

        /** EXTRA_TEXT (one, or a list for SEND_MULTIPLE), else ClipData text; capped. */
        fun textOf(intent: Intent): String? {
            val parts = ArrayList<String>()
            intent.getCharSequenceExtra(Intent.EXTRA_TEXT)?.let { parts += it.toString() }
            if (parts.isEmpty()) {
                intent.getCharSequenceArrayListExtra(Intent.EXTRA_TEXT)?.forEach { parts += it.toString() }
            }
            if (parts.isEmpty()) {
                val clip = intent.clipData
                if (clip != null) {
                    for (i in 0 until clip.itemCount) {
                        val item = clip.getItemAt(i)
                        if (item.uri == null) item.text?.let { parts += it.toString() }
                    }
                }
            }
            val text = parts.map { it.trim() }.filter { it.isNotEmpty() }.joinToString("\n\n")
            return plainShareText(text)
        }
    }
}

/** Bound the Binder handoff without cutting a supplementary character in half. */
internal fun plainShareText(input: CharSequence?): String? {
    val text = input?.toString()?.trim()?.takeIf { it.isNotEmpty() } ?: return null
    val limit = SharePlugin.MAX_TEXT_CHARS
    if (text.length <= limit) return text
    val split = text[limit - 1].isHighSurrogate() && text[limit].isLowSurrogate()
    return text.take(if (split) limit - 1 else limit)
}

/** Only another app's content: URI. A provider can have an Android user prefix (0@authority). */
internal fun externalShareSource(scheme: String?, authority: String?, own: String): Boolean {
    if (scheme?.lowercase() != "content" || authority.isNullOrEmpty()) return false
    return authority.substringAfterLast('@').split(';').none { it == own || it.startsWith("$own.") }
}
