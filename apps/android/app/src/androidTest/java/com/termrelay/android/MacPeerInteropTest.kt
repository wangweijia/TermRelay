package com.termrelay.android

import androidx.test.platform.app.InstrumentationRegistry
import com.termrelay.android.core.network.json
import com.termrelay.android.core.network.uuid
import com.termrelay.android.core.peer.PeerWorkbench
import com.termrelay.android.core.peer.Workspace
import com.termrelay.android.core.storage.PeerCredentials
import java.net.InetSocketAddress
import java.net.Socket
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.runBlocking
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Assume.assumeTrue
import org.junit.Test

class MacPeerInteropTest {
    @Test
    fun nativeMacDataChannelCarriesSessionReadAndOriginalCommandReceipt() {
        val fixture = InstrumentationRegistry.getArguments().getString("peerFixturePort")?.toIntOrNull()
        assumeTrue("Requires adb reverse and the local Mac helper fixture", fixture != null)
        runBlocking(Dispatchers.IO) {
            val context = InstrumentationRegistry.getInstrumentation().targetContext
            val storage = PeerCredentials(context)
            val android = storage.identity()
            assertEquals(android.publicKey, storage.identity().publicKey)
            Socket().use { socket ->
                socket.connect(InetSocketAddress("127.0.0.1", checkNotNull(fixture)), 4_000)
                socket.soTimeout = 12_000
                val input = socket.getInputStream().bufferedReader()
                val output = socket.getOutputStream().bufferedWriter()
                val key = JSONObject(input.readLine()).getString("hostKey")
                val workspace = Workspace(uuid(), "Fixture", "Mac", key)
                PeerWorkbench(context).use { peer ->
                    peer.connect(android, workspace) { offer ->
                        output.write(json("publicKey" to android.publicKey, "offer" to offer).toString())
                        output.newLine()
                        output.flush()
                        JSONObject(input.readLine())
                    }
                    val session = peer.sessions().single()
                    assertEquals("Mac fixture", session.name)
                    val latest = peer.conversation(session.id)
                    assertEquals("Ready on Mac helper", latest.messages.single().text)
                    val older = peer.conversation(session.id, checkNotNull(latest.olderCursor))
                    assertTrue(older.readingHistory)
                    assertEquals("Older fixture message", older.messages.single().text)
                    val command = uuid()
                    assertEquals("completed", peer.command("turn.start", session.id, command, "synthetic task"))
                    assertEquals("completed", peer.command("turn.status", session.id, command))
                    val running = peer.conversation(session.id)
                    assertEquals("Task received", running.messages.single().text)
                    assertEquals("completed", peer.command("turn.steer", session.id, uuid(), "synthetic follow-up", running.turn))
                    assertEquals("completed", peer.command("turn.interrupt", session.id, uuid(), turn = running.turn))
                    assertEquals(null, peer.conversation(session.id).turn)
                }
            }
        }
    }
}
