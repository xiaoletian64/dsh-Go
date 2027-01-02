package io.github.ccch1mneyyy.dsh_app.runtime

import java.io.File
import java.nio.file.Files
import java.nio.file.Paths
import java.nio.file.attribute.PosixFilePermissions
import java.security.MessageDigest
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

class EngineShimTest {
    @get:Rule val temp = TemporaryFolder()

    private val script = "#!/bin/sh\nprintf ready\n"
    private val expected = MessageDigest.getInstance("SHA-256").digest(script.toByteArray())
        .joinToString("") { "%02x".format(it) }

    private fun install(base: File): File {
        val shim = File(base, "usr/local/bin/dsh")
        shim.parentFile!!.mkdirs()
        shim.writeText(script)
        Files.setPosixFilePermissions(shim.toPath(), PosixFilePermissions.fromString("rw-r-----"))
        return shim
    }

    private fun mergedRoot(): File {
        val root = temp.newFolder()
        val dash = File(root, "usr/bin/dash")
        dash.parentFile!!.mkdirs()
        dash.writeText(script)
        assertTrue(dash.setExecutable(true))
        Files.createSymbolicLink(File(root, "bin").toPath(), Paths.get("usr/bin"))
        return root
    }

    @Test fun restoresOnlyTheMissingUbuntuShellLinkOnce() {
        val root = mergedRoot()
        val sh = File(root, "bin/sh")
        assertTrue(restoreMissingGuestShell(root))
        assertEquals(Paths.get("dash"), Files.readSymbolicLink(sh.toPath()))
        assertTrue(sh.canExecute())
        assertFalse(restoreMissingGuestShell(root))
    }

    @Test fun existingShellFilesAndDanglingLinksSurvive() {
        val root = mergedRoot()
        val sh = File(root, "bin/sh")
        sh.writeText("custom")
        assertFalse(restoreMissingGuestShell(root))
        assertEquals("custom", sh.readText())
        assertTrue(sh.delete())
        Files.createSymbolicLink(sh.toPath(), Paths.get("custom"))
        assertFalse(restoreMissingGuestShell(root))
        assertEquals(Paths.get("custom"), Files.readSymbolicLink(sh.toPath()))
    }

    @Test fun missingExecutableOrRedirectedCommandsDoNotTriggerRepair() {
        val root = mergedRoot()
        val dash = File(root, "usr/bin/dash")
        assertTrue(dash.setExecutable(false, false))
        assertFalse(restoreMissingGuestShell(root))
        assertTrue(dash.delete())
        assertFalse(restoreMissingGuestShell(root))
        val elsewhere = mergedRoot()
        assertTrue(dash.parentFile!!.delete())
        Files.createSymbolicLink(dash.parentFile!!.toPath(), File(elsewhere, "usr/bin").toPath())
        assertFalse(restoreMissingGuestShell(root))
        assertFalse(File(elsewhere, "bin/sh").exists())
    }

    @Test fun restoresOnlyOwnerExecutionForTheOriginalEngineShim() {
        val root = temp.newFolder("rootfs")
        val shim = install(root)
        assertTrue(restoreEngineShimMode(root, expected))
        assertEquals("rwxr-----", PosixFilePermissions.toString(Files.getPosixFilePermissions(shim.toPath())))
        assertEquals(script, shim.readText())
        assertFalse(restoreEngineShimMode(root, expected))
    }

    @Test fun leavesReplacementsLinksAndOlderInstallationsAlone() {
        val root = temp.newFolder("rootfs")
        val shim = install(root)
        assertFalse(restoreEngineShimMode(root, null))
        assertFalse(shim.canExecute())
        shim.appendText("# custom\n")
        assertFalse(restoreEngineShimMode(root, expected))
        assertFalse(shim.canExecute())
        assertTrue(shim.delete())
        assertFalse(restoreEngineShimMode(root, expected))
        val outside = install(temp.newFolder("other"))
        Files.createSymbolicLink(shim.toPath(), outside.toPath())
        assertFalse(restoreEngineShimMode(root, expected))
        assertTrue(shim.delete())
        assertTrue(shim.parentFile!!.delete())
        Files.createSymbolicLink(shim.parentFile!!.toPath(), outside.parentFile!!.toPath())
        assertFalse(restoreEngineShimMode(root, expected))
        assertFalse(outside.canExecute())
    }
}
