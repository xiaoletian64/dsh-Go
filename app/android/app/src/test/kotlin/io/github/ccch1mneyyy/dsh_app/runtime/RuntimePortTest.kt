package io.github.ccch1mneyyy.dsh_app.runtime

import java.net.BindException
import java.net.InetAddress
import java.net.ServerSocket
import org.junit.Assert.assertNotEquals
import org.junit.Test

class RuntimePortTest {
    @Test
    fun skipsAnotherAppsLoopbackPort() {
        val loopback = InetAddress.getByName("127.0.0.1")
        val occupied = try {
            ServerSocket(DshProcess.DEFAULT_PORT, 1, loopback)
        } catch (_: BindException) {
            // A running DSH already holds the default on this machine.
            null
        }
        occupied.use {
            val port = DshProcess.pickPort()
            assertNotEquals(DshProcess.DEFAULT_PORT, port)
            ServerSocket(port, 1, loopback).close()
        }
    }
}
