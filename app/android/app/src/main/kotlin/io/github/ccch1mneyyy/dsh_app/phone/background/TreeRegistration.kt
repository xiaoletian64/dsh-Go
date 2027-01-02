package io.github.ccch1mneyyy.dsh_app.phone.background

/** Exact platform registration retained across an uncertain RPC; caller serializes access. */
internal class TreeRegistration<C : Any>(private val unregisterClient: (C) -> Unit) {
    companion object {
        /** Resolve the paired cleanup API before any registration can leave a live client. */
        fun forManager(managerType: Class<*>, manager: Any, clientType: Class<*>): TreeRegistration<Any> {
            val remove = managerType.getMethod("unregisterUiTestAutomationService", clientType)
            return TreeRegistration { original -> remove.invoke(manager, original) }
        }
    }

    private var client: C? = null
    private var unregisterAttempts = 0L

    fun register(value: C, registerClient: (C) -> Unit) {
        check(client == null)
        client = value // The remote side may register before its reply fails.
        registerClient(value)
    }

    fun unregister() {
        val original = client ?: return
        unregisterAttempts++
        unregisterClient(original)
        client = null // Only an actual successful call discharges this identity.
    }

    fun close(disconnect: () -> Unit): Boolean {
        val before = unregisterAttempts
        runCatching { disconnect() }
        // UiAutomation sets DISCONNECTED before the remote call. On retry it may return
        // without invoking our proxy at all. Retry the SAME client, at most once per close.
        if (client != null && unregisterAttempts == before) runCatching { unregister() }
        return client == null
    }
}
