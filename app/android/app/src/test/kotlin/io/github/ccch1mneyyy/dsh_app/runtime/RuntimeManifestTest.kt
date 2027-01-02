package io.github.ccch1mneyyy.dsh_app.runtime

import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class RuntimeManifestTest {
    @Test fun spaceChecksCompareExactBytesAndReportDistinctRoundedMegabytes() {
        val mib = 1024L * 1024
        checkRuntimeInstallSpace(640 * mib, 640 * mib)
        checkRuntimeInstallSpace(640 * mib + 1, 640 * mib + 1)
        val short = assertThrows(IllegalStateException::class.java) {
            checkRuntimeInstallSpace(640 * mib + 1, 640 * mib)
        }
        assertEquals("runtime_storage_insufficient:641,640", short.message)
        val full = assertThrows(IllegalStateException::class.java) {
            checkRuntimeInstallSpace(640 * mib, 0)
        }
        assertEquals("runtime_storage_insufficient:640,0", full.message)
    }

    @Test fun checksumFailureIdentifiesOnlyTheLayerAndReadSize() {
        val bytes = ByteArray(131_077) { it.toByte() }
        val hash = java.security.MessageDigest.getInstance("SHA-256").digest(bytes).joinToString("") { "%02x".format(it) }
        val engine = RuntimeArchive("engine-arm64-v8a.tar.xz", bytes.size.toLong(), hash, 0)
        assertNull(engine.checksumFailure(bytes.inputStream()))
        assertEquals("archive_checksum,layer=engine,read=17,expected=131077",
            engine.checksumFailure(bytes.inputStream(0, 17)))
        bytes[0] = 1
        assertEquals("archive_checksum,layer=base,read=131077,expected=131077",
            engine.copy(asset = "base-arm64-v8a.tar.xz").checksumFailure(bytes.inputStream()))
        assertEquals("archive_checksum,layer=rootfs,read=131077,expected=131077",
            engine.copy(asset = "legacy-name.tar.gz").checksumFailure(bytes.inputStream()))
        assertEquals("archive_checksum,layer=rootfs,read=131077",
            engine.copy(asset = "rootfs.tar.gz", bytes = -1).checksumFailure(bytes.inputStream()))
    }

    private fun metadata() = JSONObject().put("runtimeVersion", "new").put("abi", "arm64-v8a")
        .put("launch", JSONObject().put("argv", org.json.JSONArray(listOf("proot", "-r", "{rootfs}")))
            .put("env", JSONObject().put("HOME", "/root")))

    private fun layer(name: String, bytes: Long, unpacked: Long) = JSONObject()
        .put("asset", "$name-arm64-v8a.tar.xz").put("bytes", bytes)
        .put("sha256", "a".repeat(64)).put("uncompressedBytes", unpacked)
        .put("tarBytes", unpacked + 1024).put("tarSha256", "b".repeat(64))

    private fun layered() = metadata().put("schema", 2).put("layers", JSONObject()
        .put("base", layer("base", 100, 1000)).put("engine", layer("engine", 20, 200)))

    @Test fun legacyManifestKeepsOneArchiveAndOptionalDigest() {
        val manifest = RuntimeManifest.fromJson(metadata().put("rootfs", "rootfs.tar.gz"))
        assertEquals(listOf("rootfs.tar.gz"), manifest.archives.map { it.asset })
        assertNull(manifest.archives.single().sha256)
        assertNull(manifest.shimSha256)
        assertEquals(-1L, manifest.archives.single().bytes)
        assertEquals(manifest.archives, manifest.archivesForInstall(true))
        assertEquals(listOf("proot", "-r", "{rootfs}"), manifest.launchArgv)
        assertEquals(mapOf("HOME" to "/root"), manifest.launchEnv)
    }

    @Test fun launcherDigestComesFromLaunchNotArchive() {
        val json = layered()
        val expected = "c".repeat(64)
        json.getJSONObject("launch").put("shimSha256", expected)
        assertEquals(expected, RuntimeManifest.fromJson(json).shimSha256)
    }

    @Test fun layeredManifestSelectsBaseAndEngineForFirstInstallButOnlyEngineForUpgrade() {
        val manifest = RuntimeManifest.fromJson(layered())
        assertEquals(listOf("base-arm64-v8a.tar.xz", "engine-arm64-v8a.tar.xz"),
            manifest.archivesForInstall(false).map { it.asset })
        assertEquals(listOf("engine-arm64-v8a.tar.xz"), manifest.archivesForInstall(true).map { it.asset })
        assertEquals(1380L, requiredRuntimeInstallSpace(manifest.archivesForInstall(false)))
        assertEquals(230L, requiredRuntimeInstallSpace(manifest.archivesForInstall(true)))
    }

    @Test fun incompleteLayeredManifestsCannotFallBackToLegacyExtraction() {
        val missing = layered()
        missing.getJSONObject("layers").remove("base")
        blocked(missing)
        val badDigest = layered()
        badDigest.getJSONObject("layers").getJSONObject("engine").put("sha256", "")
        blocked(badDigest)
        val unknown = metadata().put("schema", 99).put("rootfs", "rootfs.tar.gz")
        blocked(unknown)
    }

    private fun blocked(json: JSONObject) {
        val error = assertThrows(RuntimeUpgradeBlocked::class.java) { RuntimeManifest.fromJson(json) }
        assertEquals("runtime_upgrade_blocked:manifest", error.message)
    }

    @Test fun mixedFormatsWrongAbiNamesAndMissingTarEvidenceAreRejected() {
        blocked(layered().put("rootfs", "rootfs.tar.gz"))
        blocked(layered().put("schema", 1).put("rootfs", "rootfs.tar.gz"))
        val wrongAbi = layered()
        wrongAbi.getJSONObject("layers").getJSONObject("base").put("asset", "base-x86_64.tar.xz")
        blocked(wrongAbi)
        val missingTarDigest = layered()
        missingTarDigest.getJSONObject("layers").getJSONObject("engine").remove("tarSha256")
        blocked(missingTarDigest)
    }

    @Test fun legacyUnknownUnpackedSizeKeepsTheExistingSpaceEstimate() {
        val manifest = RuntimeManifest.fromJson(metadata().put("rootfs", "rootfs.tar.gz"))
        assertEquals(600L * 1024 * 1024 * 115 / 100, requiredRuntimeInstallSpace(manifest.archives))
    }
}
