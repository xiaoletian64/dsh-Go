@file:Suppress("DEPRECATION")

package io.github.ccch1mneyyy.dsh_app.runtime

import android.test.InstrumentationTestCase
import java.io.File
import java.net.InetAddress
import java.nio.file.Files

class GuestDnsDeviceTest : InstrumentationTestCase() {
    fun testPinThenRestoreTheGuestResolverWithoutChangingTheSystem() {
        val context = instrumentation.targetContext
        val root = Files.createTempDirectory(context.filesDir.toPath(), "dns").toFile()
        try {
            val manual = listOf("2001:db8::53", "192.0.2.53")
            val settings = GuestSetup.decodeDnsServers(manual.map { InetAddress.getByName(it).address })!!
            val target = File(root, "etc/resolv.conf")
            fun servers() = target.readLines().filter { it.startsWith("nameserver ") }.map { it.substringAfter(' ') }

            val first = GuestSetup.writeResolvConf(context, root, settings)
            assertEquals(DnsConfigOutcome.WRITTEN, first.outcome)
            assertEquals(settings, servers())
            assertEquals(DnsConfigOutcome.UNCHANGED, GuestSetup.writeResolvConf(context, root, settings).outcome)
            val automatic = GuestSetup.writeResolvConf(context, root)
            assertEquals(DnsConfigOutcome.WRITTEN, automatic.outcome)
            assertFalse(automatic.requestedServers.isEmpty())
            assertEquals(automatic.requestedServers, servers())
        } finally {
            root.deleteRecursively()
        }
    }
}
