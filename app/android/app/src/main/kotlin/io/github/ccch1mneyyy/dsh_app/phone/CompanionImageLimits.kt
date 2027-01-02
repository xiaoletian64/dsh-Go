package io.github.ccch1mneyyy.dsh_app.phone

/** Existing clients request 512. Only a saved opt-in plus a capable model allows more. */
internal data class CompanionImageLimits(val maxSide: Int, val maxBytes: Int) {
    companion object {
        fun read(args: Map<*, *>?, detailed: Boolean): CompanionImageLimits? {
            val side = args?.get("max_side") ?: 512
            val bytes = args?.get("max_bytes") ?: 1024 * 1024
            if (side !is Int || side !in 1..(if (detailed) 1024 else 512) ||
                bytes !is Int || bytes !in 1..(1024 * 1024)) return null
            return CompanionImageLimits(side, bytes)
        }
    }
}
