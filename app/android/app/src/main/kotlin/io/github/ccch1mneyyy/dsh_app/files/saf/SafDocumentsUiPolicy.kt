package io.github.ccch1mneyyy.dsh_app.files.saf

/** Ordered root-view attempts against exported system DocumentsUI activities. */
internal object SafDocumentsUiPolicy {
    data class Candidate(
        val packageName: String,
        val className: String,
        val exported: Boolean,
        val system: Boolean,
    )

    /** True means a system root viewer launch returned successfully; false lets the caller show the manual guide. */
    fun open(
        query: () -> List<Candidate>,
        openRoot: (Candidate) -> Unit,
    ): Boolean {
        // A vendor file manager may claim the root intent but open its own home page.
        // Stable sorting keeps the system's original fallback order.
        val candidates = runCatching(query).getOrDefault(emptyList()).sortedBy {
            when (it.packageName) {
                "com.google.android.documentsui" -> 0
                "com.android.documentsui" -> 1
                else -> 2
            }
        }
        for (candidate in candidates) {
            if (!candidate.exported || !candidate.system) continue
            if (runCatching { openRoot(candidate) }.isSuccess) return true
        }
        return false
    }
}
