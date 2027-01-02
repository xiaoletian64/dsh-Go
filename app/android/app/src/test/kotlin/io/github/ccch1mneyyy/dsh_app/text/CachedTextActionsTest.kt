package io.github.ccch1mneyyy.dsh_app.text

import io.flutter.embedding.engine.systemchannels.ProcessTextChannel
import io.flutter.plugin.common.MethodChannel
import org.junit.Assert.*
import org.junit.Test

class CachedTextActionsTest {
    private class Engine : ProcessTextChannel.ProcessTextMethodHandler {
        var asked = 0
        var label = "翻译"
        val processed = mutableListOf<Triple<String, String, Boolean>>()

        override fun queryTextActions(): Map<String, String> {
            asked++
            return mapOf("translate" to label)
        }

        override fun processTextAction(id: String, text: String, readOnly: Boolean, result: MethodChannel.Result) {
            processed += Triple(id, text, readOnly)
            result.success("done")
        }
    }

    private class Result : MethodChannel.Result {
        var value: Any? = null

        override fun success(result: Any?) {
            value = result
        }

        override fun error(errorCode: String, errorMessage: String?, errorDetails: Any?) = fail(errorCode)

        override fun notImplemented() = fail("notImplemented")
    }

    private class Reply : MethodChannel.Result {
        val replies = mutableListOf<Any?>()
        override fun success(result: Any?) { replies += result }
        override fun error(errorCode: String, errorMessage: String?, errorDetails: Any?) { replies += errorCode }
        override fun notImplemented() { replies += "notImplemented" }
    }

    private class TextActivities : ProcessTextChannel.ProcessTextMethodHandler {
        val callbacks = mutableListOf<MethodChannel.Result>()
        override fun queryTextActions() = mapOf("search" to "Search", "translate" to "Translate")
        override fun processTextAction(id: String, text: String, readOnly: Boolean, result: MethodChannel.Result) {
            callbacks += result
            if (id == "search") throw IllegalStateException("Cannot start activity")
        }
    }

    @Test fun aLateCancellationDoesNotReplyAgainOrReplaceAnotherSelection() {
        val engine = TextActivities()
        val actions = CachedTextActions(engine)
        val first = Reply()
        // Match ProcessTextChannel's handling of a failed activity launch.
        try {
            actions.processTextAction("search", "first", true, first)
        } catch (error: IllegalStateException) {
            first.error("error", error.message, null)
        }
        assertEquals(listOf("error"), first.replies)
        actions.forget()
        val next = Reply()
        actions.processTextAction("translate", "next", false, next)
        engine.callbacks.first().success(null)
        assertEquals(listOf("error"), first.replies)
        assertTrue(next.replies.isEmpty())
        engine.callbacks.last().success("translated")
        assertEquals(listOf("translated"), next.replies)
    }

    @Test fun cancelledSelectionRemainsCancelledWhenAReturnArrivesTwice() {
        val engine = TextActivities()
        val result = Reply()
        CachedTextActions(engine).processTextAction("translate", "selected", false, result)
        val callback = engine.callbacks.single()
        callback.success(null)
        callback.success("late")
        assertEquals(listOf(null), result.replies)
    }

    @Test fun theEngineIsAskedOnceUntilForgotten() {
        val engine = Engine()
        val cache = CachedTextActions(engine)
        repeat(20) { assertEquals(mapOf("translate" to "翻译"), cache.queryTextActions()) }
        assertEquals(1, engine.asked)

        engine.label = "Translate"
        cache.forget()
        assertEquals(mapOf("translate" to "Translate"), cache.queryTextActions())
        assertEquals(mapOf("translate" to "Translate"), cache.queryTextActions())
        assertEquals(2, engine.asked)
    }

    @Test fun runningAnActionIsTheEngines() {
        val engine = Engine()
        val cache = CachedTextActions(engine)
        val result = Result()
        cache.processTextAction("translate", "你好", true, result)
        assertEquals(listOf(Triple("translate", "你好", true)), engine.processed)
        assertEquals("done", result.value)
        assertEquals(0, engine.asked)
    }
}
