package io.github.ccch1mneyyy.dsh_app.phone.background

internal enum class HandoffMoveState(val wire: String) {
    NOT_MOVED("notMoved"), MOVED("moved"), UNCONFIRMED("unconfirmed")
}

/** The display stays owned in every outcome. Only a currently verified foreground app is named. */
internal data class BackgroundTaskHandoff(val state: HandoffMoveState, val packageName: String? = null,
                                         val reason: String? = null)

/** One user handoff per owner, serialized by the existing privileged core lock. */
internal class OwnedTaskHandoff {
    data class Root(val id: Int, val user: Int, val packageName: String, val token: Any)
    companion object {
        /** Some displays report no focused task. Never infer a top task among multiple roots. */
        fun <T : Any> source(rows: List<T>, focused: (T) -> Boolean, visible: (T) -> Boolean,
                             matchesTop: (T) -> Boolean): T? {
            rows.singleOrNull(focused)?.let { return it.takeIf(visible) }
            return rows.singleOrNull()?.takeIf { visible(it) && matchesTop(it) }
        }

        fun isSingleLeaf(task: Int, user: Int, childIds: IntArray?, childUsers: IntArray?): Boolean =
            childIds?.singleOrNull() == task && childUsers?.singleOrNull() == user
    }

    private var attempted: Root? = null
    private var refused = false

    fun unavailable() = BackgroundTaskHandoff(
        if (attempted == null || refused) HandoffMoveState.NOT_MOVED else HandoffMoveState.UNCONFIRMED)

    fun transfer(current: () -> Root?, move: (Root) -> Boolean, onMain: (Root) -> BackgroundTaskHandoff?): BackgroundTaskHandoff {
        var task = attempted
        if (task == null) {
            task = runCatching(current).getOrNull() ?: return unavailable()
            if (runCatching(current).getOrNull() != task) return unavailable()
            attempted = task // Even a lost reply cannot allow a second task to be moved.
            refused = runCatching { !move(task) }.getOrDefault(false)
        }
        return runCatching { onMain(task) }.getOrNull() ?: unavailable()
    }
}
