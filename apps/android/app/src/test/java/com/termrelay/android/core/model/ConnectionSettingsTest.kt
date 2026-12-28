package com.termrelay.android.core.model

import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class ConnectionSettingsTest {
    @Test
    fun acceptsMacStyleLocalAndPublicAddresses() {
        listOf("ws://192.168.1.20:3000/ws/client", "wss://relay.example.com/ws/client-public", " ws://[::1]:3000 ")
            .forEach { assertTrue(it, isServerAddress(it)) }
    }

    @Test
    fun rejectsMalformedAddressesAndEmbeddedCredentials() {
        listOf("", "https://relay.example.com", "wss://", "ws://localhost:", "ws://localhost:65536",
            "wss://user:password@relay.example.com", "wss://relay.example.com/#fragment", "wss://relay.example.com/?token=x")
            .forEach { assertFalse(it, isServerAddress(it)) }
    }
}
