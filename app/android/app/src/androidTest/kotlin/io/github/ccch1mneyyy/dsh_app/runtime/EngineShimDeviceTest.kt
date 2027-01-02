@file:Suppress("DEPRECATION")

package io.github.ccch1mneyyy.dsh_app.runtime

import android.system.Os
import android.system.OsConstants.S_IXGRP
import android.system.OsConstants.S_IXOTH
import android.system.OsConstants.S_IXUSR
import android.test.InstrumentationTestCase
import java.io.File
import java.nio.file.Files
import java.security.MessageDigest

class EngineShimDeviceTest : InstrumentationTestCase() {
    fun testMissingGuestShellInsideAppStorage() {
        val root = Files.createTempDirectory(instrumentation.targetContext.filesDir.toPath(), "shell").toFile()
        try {
            val dash = File(root, "usr/bin/dash")
            assertTrue(dash.parentFile!!.mkdirs())
            dash.writeText("#!/bin/sh\nexit 0\n")
            assertTrue(dash.setExecutable(true, true))
            Os.symlink("usr/bin", File(root, "bin").path)
            assertTrue(restoreMissingGuestShell(root))
            assertEquals("dash", Os.readlink(File(root, "bin/sh").path))
            assertFalse(restoreMissingGuestShell(root))
        } finally {
            root.deleteRecursively()
        }
    }

    fun testOwnerModeRecoveryInsideAppStorage() {
        val root = Files.createTempDirectory(instrumentation.targetContext.filesDir.toPath(), "shim").toFile()
        try {
            val shim = File(root, "usr/local/bin/dsh")
            shim.parentFile!!.mkdirs()
            shim.writeText("#!/bin/sh\nexit 0\n")
            assertTrue(shim.setExecutable(false, false))
            val digest = MessageDigest.getInstance("SHA-256").digest(shim.readBytes())
                .joinToString("") { "%02x".format(it) }
            assertTrue(restoreEngineShimMode(root, digest))
            val mode = Os.stat(shim.path).st_mode
            assertEquals(S_IXUSR, mode and (S_IXUSR or S_IXGRP or S_IXOTH))
            assertFalse(restoreEngineShimMode(root, digest))
        } finally {
            root.deleteRecursively()
        }
    }
}
