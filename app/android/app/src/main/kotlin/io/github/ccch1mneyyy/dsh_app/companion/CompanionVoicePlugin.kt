package io.github.ccch1mneyyy.dsh_app.companion

import android.content.Context
import android.media.AudioAttributes
import android.media.AudioFocusRequest
import android.media.AudioManager
import android.os.Bundle
import android.os.Handler
import android.os.HandlerThread
import android.os.Looper
import android.speech.tts.TextToSpeech
import android.speech.tts.UtteranceProgressListener
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.github.ccch1mneyyy.dsh_app.nativemedia.ClipPlayer
import java.io.File
import java.util.Locale
import java.util.concurrent.Executor

/**
 * Her voice in 伙伴小屋: the phone's own text-to-speech, MethodChannel `dsh/companion_voice`
 * (lib/companion/companion_voice.dart). The app keeps no audio; the system's engine does what it
 * does with the text.
 *
 * `ready` initializes the engine (retrying a failed init on a later call) and answers whether it
 * can speak the language asked for.
 * `speak` queues one sentence under an id (or replaces everything with `flush`); `play` plays one
 * sentence of an external voice from a file the app fetched (lib/companion/companion_voice_source.dart);
 * `stop` drops what is speaking, playing and queued. Progress comes back on the same channel as `event` calls: `start`,
 * `range` (Android 8+: the characters being spoken now, for her mouth), `done`, `stopped`, `error`.
 *
 * Audio focus for the phone's voice: transient, others duck, held while lines are queued or speaking
 * and a moment after (she often talks while operating another app). Losing it ends what she is
 * saying. A refused request still speaks, as before: focus is for the others, not a gate on her voice.
 */
class CompanionVoicePlugin(private val usage: (Boolean) -> Int) : FlutterPlugin, MethodChannel.MethodCallHandler {
    private var methods: MethodChannel? = null
    private lateinit var context: Context
    private val main = Handler(Looper.getMainLooper())
    private var tts: TextToSpeech? = null

    /** The engine's init result; null while it starts. */
    private var status: Int? = null
    private val waiting = mutableListOf<Pair<String, MethodChannel.Result>>()

    private val audio by lazy { context.getSystemService(AudioManager::class.java) }
    private var focus: AudioFocusRequest? = null

    /** Lines handed to the engine and not yet ended: focus is held while there are some. */
    private val speaking = HashSet<String>()

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        context = binding.applicationContext
        methods = MethodChannel(binding.binaryMessenger, CHANNEL).also { it.setMethodCallHandler(this) }
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        methods?.setMethodCallHandler(null)
        methods = null
        tts?.stop()
        speaking.clear()
        abandonFocus()
        tts?.shutdown()
        tts = null
        clips?.close()
        clips = null
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "ready" -> ready(call.argument<String>("language") ?: "zh-CN", result)
            "speak" -> result.success(speak(call))
            "play" -> play(call, result)
            "stop" -> {
                tts?.stop()
                speaking.clear()
                abandonFocus()
                clips?.stop { main.post { result.success(null) } } ?: result.success(null)
            }
            else -> result.notImplemented()
        }
    }

    private fun ready(language: String, result: MethodChannel.Result) {
        if (status == TextToSpeech.ERROR) {
            tts?.shutdown()
            tts = null
            status = null
        }
        val engine = tts
        if (engine != null && status != null) {
            result.success(use(engine, language))
            return
        }
        waiting.add(language to result)
        if (engine != null) return
        tts = TextToSpeech(context) { code ->
            main.post {
                status = code
                val started = tts
                started?.setOnUtteranceProgressListener(progress)
                val answers = waiting.toList()
                waiting.clear()
                for ((lang, answer) in answers) answer.success(started != null && use(started, lang))
            }
        }
    }

    private fun use(engine: TextToSpeech, language: String): Boolean {
        if (status != TextToSpeech.SUCCESS) return false
        return runCatching {
            val locale = Locale.forLanguageTag(language)
            val ok = engine.isLanguageAvailable(locale) >= TextToSpeech.LANG_AVAILABLE
            ok && engine.setLanguage(locale) >= TextToSpeech.LANG_AVAILABLE
        }.getOrDefault(false)
    }

    private fun speak(call: MethodCall): Boolean {
        val engine = tts ?: return false
        if (status != TextToSpeech.SUCCESS) return false
        val id = call.argument<String>("id") ?: return false
        val text = call.argument<String>("text") ?: return false
        engine.setSpeechRate((call.argument<Double>("rate") ?: 1.0).toFloat())
        engine.setPitch((call.argument<Double>("pitch") ?: 1.0).toFloat())
        val queue = if (call.argument<Boolean>("flush") == true) TextToSpeech.QUEUE_FLUSH else TextToSpeech.QUEUE_ADD
        if (queue == TextToSpeech.QUEUE_FLUSH) speaking.clear()
        // Others duck before her first word.
        val attributes = attributes(call)
        engine.setAudioAttributes(attributes)
        requestFocus(attributes)
        if (engine.speak(text, queue, Bundle(), id) != TextToSpeech.SUCCESS) {
            if (speaking.isEmpty()) abandonFocus()
            return false
        }
        speaking += id
        return true
    }

    private fun ended(type: String, id: String?) {
        send(type, id)
        main.post {
            if (speaking.remove(id) && speaking.isEmpty()) {
                // Her next line often follows within a moment: others don't bob back up in between.
                main.removeCallbacks(release)
                main.postDelayed(release, 1_000)
            }
        }
    }

    private val release = Runnable { if (speaking.isEmpty()) abandonFocus() }

    private fun requestFocus(attributes: AudioAttributes) {
        if (focus?.audioAttributes?.usage == attributes.usage) return
        if (focus != null) abandonFocus()
        val am = audio ?: return
        lateinit var request: AudioFocusRequest
        request = AudioFocusRequest.Builder(AudioManager.AUDIOFOCUS_GAIN_TRANSIENT_MAY_DUCK)
            .setAudioAttributes(attributes)
            .setOnAudioFocusChangeListener { change ->
                if (change == AudioManager.AUDIOFOCUS_LOSS || change == AudioManager.AUDIOFOCUS_LOSS_TRANSIENT) {
                    // A late event for an already-abandoned request leaves a newer line alone.
                    main.post {
                        if (focus === request) {
                            tts?.stop()
                            speaking.clear()
                            abandonFocus()
                        }
                    }
                }
            }
            .build()
        // Refused: she speaks anyway, and her next line asks again. The refused request is still
        // registered with the system, so it is abandoned now rather than left to pile up.
        if (am.requestAudioFocus(request) == AudioManager.AUDIOFOCUS_REQUEST_GRANTED) focus = request
        else runCatching { am.abandonAudioFocusRequest(request) }
    }

    private fun abandonFocus() {
        main.removeCallbacks(release)
        val request = focus ?: return
        focus = null
        runCatching { audio?.abandonAudioFocusRequest(request) }
    }

    // An external voice's sentence, as an audio file the app fetched: one at a time, through the
    // same player as plugin clips (audio focus, interruptions, late callbacks all handled there).
    private var clips: VoiceClips? = null

    private fun play(call: MethodCall, result: MethodChannel.Result) {
        val id = call.argument<String>("id") ?: return result.success(false)
        val path = call.argument<String>("path") ?: return result.success(false)
        val queue = clips ?: newClips().also { clips = it }
        // Only the main thread reads the current call route. Dart keeps the
        // temporary file until this reply, when setDataSource has returned.
        queue.play(id, File(path), usage(call.argument<Boolean>("call") == true)) { accepted ->
            main.post { result.success(accepted) }
        }
    }

    private fun newClips(): VoiceClips {
        val handler = Handler(HandlerThread("dsh-voice-clips").apply { start() }.looper)
        val app = context
        val channel = methods
        var player: ClipPlayer? = null
        return VoiceClips(
            worker = Executor { handler.post(it) },
            open = { file, usage, listener ->
                val current = player ?: ClipPlayer(app, listener).also { player = it }
                current.play(file, ClipPlayer.speechAttributes(usage))
            },
            release = { player?.release() },
            quit = { handler.looper.quitSafely() },
            send = { type, id -> send(type, id, channel = channel) },
        )
    }

    private fun attributes(call: MethodCall) = ClipPlayer.speechAttributes(usage(call.argument<Boolean>("call") == true))

    private fun send(type: String, id: String?, start: Int? = null, end: Int? = null, channel: MethodChannel? = methods) {
        main.post {
            if (channel === methods) channel?.invokeMethod("event", mapOf("type" to type, "id" to id, "start" to start, "end" to end))
        }
    }

    private val progress =
        object : UtteranceProgressListener() {
            override fun onStart(utteranceId: String?) = send("start", utteranceId)

            override fun onDone(utteranceId: String?) = ended("done", utteranceId)

            override fun onStop(utteranceId: String?, interrupted: Boolean) = ended("stopped", utteranceId)

            @Deprecated("Deprecated in Java")
            override fun onError(utteranceId: String?) = ended("error", utteranceId)

            override fun onError(utteranceId: String?, errorCode: Int) = ended("error", utteranceId)

            override fun onRangeStart(utteranceId: String?, start: Int, end: Int, frame: Int) =
                send("range", utteranceId, start, end)
        }

    companion object {
        private const val CHANNEL = "dsh/companion_voice"
    }
}

/** File opens, MediaPlayer calls, focus events and teardown share one serial looper.
 * A stop cancels queued opens immediately, even while the previous release is blocked. */
internal class VoiceClips(
    private val worker: Executor,
    private val open: (File, Int, ClipPlayer.Listener) -> Boolean,
    private val release: () -> Unit,
    private val quit: () -> Unit,
    private val send: (String, String) -> Unit,
) : ClipPlayer.Listener {
    @Volatile private var generation = 0 // advanced on the platform thread
    private var playing: String? = null // worker only

    fun play(id: String, file: File, usage: Int, reply: (Boolean) -> Unit) {
        val requested = generation
        worker.execute {
            if (requested != generation || !file.isFile) return@execute reply(false)
            playing?.let { send("stopped", it) }
            playing = id
            val accepted = runCatching { open(file, usage, this) }.getOrDefault(false)
            if (!accepted) playing = null
            reply(accepted)
        }
    }

    fun stop(done: () -> Unit) {
        generation++
        worker.execute {
            playing = null
            release()
            done()
        }
    }

    fun close() = stop(quit)

    override fun onStarted() { playing?.let { send("start", it) } }
    override fun onEnded() { take()?.let { send("done", it) } }
    override fun onStopped(reason: String) { take()?.let { send("stopped", it) } }
    override fun onError(reason: String) { take()?.let { send("error", it) } }

    private fun take() = playing.also { playing = null }
}
