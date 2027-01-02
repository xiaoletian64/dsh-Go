package io.github.ccch1mneyyy.dsh_app.runtime

import io.github.ccch1mneyyy.dsh_app.files.GuestFiles
import java.io.File
import java.nio.file.Files
import java.nio.file.LinkOption.NOFOLLOW_LINKS
import java.security.MessageDigest
import org.json.JSONObject

/** Inspect a legacy swap without touching either tree. Only log fixed names, never user paths or marker contents. */
internal fun checkLegacyRootfs(base: File, onLog: (String) -> Unit = {}): File? {
    fun interrupted(evidence: String): Nothing {
        onLog("[dsh-app] legacy runtime swap interrupted: $evidence")
        throw RuntimeUpgradeBlocked("legacy_interrupted")
    }
    val rootfs = File(base, "rootfs")
    if (Files.isSymbolicLink(rootfs.toPath())) interrupted("rootfs is a symbolic link")
    if (!Files.notExists(File(base, "home.carry").toPath(), NOFOLLOW_LINKS)) interrupted("home.carry present or unreadable")
    val retired = File(base, "rootfs.old")
    if (Files.notExists(retired.toPath(), NOFOLLOW_LINKS)) return null
    if (!Files.isDirectory(retired.toPath(), NOFOLLOW_LINKS) || !rootfs.isDirectory) {
        interrupted("rootfs.old without a complete rootfs pair")
    }
    // Legacy activation published its marker after restoring home and syncing, before deleting rootfs.old.
    val marker = File(base, "rootfs.version")
    val committed = if (Files.isRegularFile(marker.toPath(), NOFOLLOW_LINKS)) runCatching { marker.readText() }.getOrNull() else null
    if (committed.isNullOrEmpty()) interrupted("rootfs.old with missing or unreadable rootfs.version")
    if (committed != readRuntimeInfo(rootfs).optString("runtimeVersion")) {
        interrupted("rootfs.old with rootfs.version different from rootfs metadata")
    }
    return retired
}

internal fun checkEngineCompatibility(
    baseDir: File, raw: JSONObject, version: String, abi: String,
    payloadTree: File = File(baseDir, "staging"),
    onLog: (String) -> Unit = {},
): EngineUpgradeSpec {
    val rootfs = File(baseDir, "rootfs")
    val retired = checkLegacyRootfs(baseDir, onLog)
    val next = parseUpgrade(raw)
    val shipped = readRuntimeInfo(payloadTree)
    if (parseUpgrade(shipped) != next || shipped.optString("runtimeVersion") != version) {
        throw RuntimeUpgradeBlocked("manifest")
    }
    val base = if (raw.optInt("schema", 1) == 2) {
        parseBaseCompatibility(raw).also {
            if (parseBaseCompatibility(shipped) != it) throw RuntimeUpgradeBlocked("manifest")
        }
    } else null
    fun incompatible(field: String): Nothing {
        // Keep the public error stable. Never include values from user-managed files.
        onLog("[dsh-app] runtime base check failed: $field")
        throw RuntimeUpgradeBlocked("base")
    }

    val previous = readRuntimeInfo(rootfs)
    if (previous.optString("abi") != abi || shipped.optString("abi") != abi) incompatible("abi")
    val installedOs = osIdentity(rootfs) ?: incompatible("os-release")
    if (installedOs != (base?.osRelease ?: osIdentity(payloadTree))) incompatible("os-release")
    if (previous.has("upgrade")) {
        if (parseUpgrade(previous).baseId != next.baseId) incompatible("baseId")
    } else {
        // One-time adoption of old bundles. Do not infer compatibility just
        // from rNN or Node versions. Keep Python and all user pip packages.
        if (previous.optString("ubuntuVersion") != next.ubuntuVersion) incompatible("ubuntuVersion")
        val pythonMatches = if (base != null) matchesPython(rootfs, base.python3Sha256) else samePython(rootfs, payloadTree)
        if (!pythonMatches) incompatible("python3")
    }
    retired?.deleteRecursivelySafely()
    return next
}

/** Both layers have been extracted; verify their shared base identity before the first activation. */
internal fun checkLayeredFirstInstall(tree: File, raw: JSONObject, version: String, abi: String) {
    val shipped = readRuntimeInfo(tree)
    if (parseUpgrade(shipped) != parseUpgrade(raw) || shipped.optString("runtimeVersion") != version) {
        throw RuntimeUpgradeBlocked("manifest")
    }
    val base = parseBaseCompatibility(raw)
    if (parseBaseCompatibility(shipped) != base) throw RuntimeUpgradeBlocked("manifest")
    if (shipped.optString("abi") != abi || osIdentity(tree) != base.osRelease) {
        throw RuntimeUpgradeBlocked("base")
    }
    val pythonMatches = if (base.python3Sha256 != null) matchesPython(tree, base.python3Sha256)
        else !Files.exists(File(tree, "opt/python/bin/python3").toPath(), java.nio.file.LinkOption.NOFOLLOW_LINKS)
    if (!pythonMatches) throw RuntimeUpgradeBlocked("base")
}

private data class BaseCompatibility(val osRelease: List<String>, val python3Sha256: String?)

private fun parseBaseCompatibility(raw: JSONObject): BaseCompatibility = try {
    val base = raw.getJSONObject("baseCompatibility")
    if (base.getInt("schema") != 1 || !base.has("python3Sha256")) throw RuntimeUpgradeBlocked("manifest")
    val os = base.getJSONObject("osRelease")
    val python = if (base.isNull("python3Sha256")) null else base.getString("python3Sha256")
    if (python != null && !python.matches(Regex("[0-9a-f]{64}"))) throw RuntimeUpgradeBlocked("manifest")
    BaseCompatibility(listOf(os.getString("ID"), os.getString("VERSION_ID")), python)
} catch (_: Exception) {
    throw RuntimeUpgradeBlocked("manifest")
}

private fun readRuntimeInfo(tree: File): JSONObject = try {
    // An existing image may still hold a tawc backup token before any new launch.
    val file = File(tree, "etc/dsh-app/runtime.json").takeIf { it.isFile }
        ?: GuestFiles.resolve(tree, "/etc/dsh-app/runtime.json", PhoneStorage.GUEST_PATH)
        ?: throw RuntimeUpgradeBlocked("manifest")
    JSONObject(file.readText())
} catch (_: Exception) {
    throw RuntimeUpgradeBlocked("manifest")
}

private fun parseUpgrade(json: JSONObject): EngineUpgradeSpec = try {
    val upgrade = json.getJSONObject("upgrade")
    if (upgrade.getInt("schema") != 1) throw RuntimeUpgradeBlocked("manifest")
    val paths = upgrade.getJSONArray("paths")
    EngineUpgradeSpec(upgrade.getString("baseId"), upgrade.getString("ubuntuVersion"),
        List(paths.length()) { paths.getString(it) }).also { it.validate() }
} catch (_: Exception) {
    throw RuntimeUpgradeBlocked("manifest")
}

private fun osIdentity(tree: File): List<String>? = try {
    GuestFiles.resolve(tree, "/etc/os-release", PhoneStorage.GUEST_PATH)?.readLines()?.let { rows ->
        listOf("ID", "VERSION_ID").map { key ->
            rows.single { it.startsWith("$key=") }.substringAfter('=').trim().trim('"', '\'')
        }
    }
} catch (_: Exception) {
    null
}

private fun pythonDigest(tree: File): List<Byte> {
    val hash = MessageDigest.getInstance("SHA-256")
    // A legacy interpreter can already live in tawc's hard-link store.
    val python = GuestFiles.resolve(tree, "/opt/python/bin/python3", PhoneStorage.GUEST_PATH)
        ?: throw RuntimeUpgradeBlocked("base")
    python.inputStream().use { input ->
        val buffer = ByteArray(65536)
        while (true) {
            val count = input.read(buffer)
            if (count < 0) break
            hash.update(buffer, 0, count)
        }
    }
    return hash.digest().toList()
}

private fun samePython(old: File, next: File): Boolean = try {
    pythonDigest(old) == pythonDigest(next)
} catch (_: Exception) { false }

private fun matchesPython(tree: File, expected: String?): Boolean = try {
    expected != null && pythonDigest(tree).joinToString("") { "%02x".format(it) } == expected
} catch (_: Exception) { false }

