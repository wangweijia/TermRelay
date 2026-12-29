package com.termrelay.android

import androidx.test.platform.app.InstrumentationRegistry
import android.util.Base64
import android.webkit.WebView
import com.termrelay.android.core.network.json
import com.termrelay.android.core.network.uuid
import com.termrelay.android.core.peer.PeerWorkbench
import com.termrelay.android.core.peer.Workspace
import com.termrelay.android.core.peer.GitRequest
import com.termrelay.android.core.peer.PeerAttachment
import com.termrelay.android.core.peer.attachmentTransfer
import com.termrelay.android.core.peer.deleteAttachment
import com.termrelay.android.core.peer.encodePeerCommand
import com.termrelay.android.core.peer.git
import com.termrelay.android.core.peer.readWorkspaceReply
import com.termrelay.android.core.peer.shortcuts
import com.termrelay.android.core.storage.PeerCredentials
import com.termrelay.android.core.network.RemoteFailure
import com.termrelay.android.feature.remote.loadBundledTerminal
import com.termrelay.android.feature.remote.TerminalBridge
import java.net.InetSocketAddress
import java.net.Socket
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.runBlocking
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Assume.assumeTrue
import org.junit.Test

class MacPeerInteropTest {
    @Test
    fun packagedTerminalLoadsAndAcceptsAnsiBytesWithoutNetwork() {
        val driver = InstrumentationRegistry.getInstrumentation()
        val ready = CountDownLatch(1)
        val written = CountDownLatch(1)
        lateinit var web: WebView
        driver.runOnMainSync {
            web = WebView(driver.targetContext)
            web.loadBundledTerminal(TerminalBridge(didReady = { ready.countDown() }, didWrite = { written.countDown() }))
        }
        try {
            assertTrue("The offline terminal JavaScript must be loaded", ready.await(8, TimeUnit.SECONDS))
            driver.runOnMainSync {
                val encoded = Base64.encodeToString("\u001b[32m中文".toByteArray(), Base64.NO_WRAP)
                web.evaluateJavascript("writeTerminalPage(${JSONObject.quote(encoded)},true)", null)
            }
            assertTrue("xterm must consume ANSI/UTF-8 terminal output", written.await(5, TimeUnit.SECONDS))
        } finally {
            driver.runOnMainSync { web.destroy() }
        }
    }

    @Test
    fun workspaceReplyReassemblesUtf8AndRejectsAnUnexpectedOffset() = runBlocking {
        val id = uuid()
        val output = "中文".repeat(6_000)
        val body = json("type" to "peer.read.result", "requestId" to id, "gitOutput" to json("diff" to output))
            .toString().toByteArray()
        val split = body.indexOfFirst { it < 0 } + 1
        fun part(offset: Int, bytes: ByteArray, last: Boolean) = json("type" to "workspace.reply.part",
            "requestId" to id, "offset" to offset, "bytes" to Base64.encodeToString(bytes, Base64.NO_WRAP), "isLast" to last)
        val second = body.copyOfRange(split, 32 * 1024)
        val third = body.copyOfRange(32 * 1024, body.size)
        val queue = ArrayDeque(listOf(part(0, body.copyOfRange(0, split), false), part(split, second, false),
            part(32 * 1024, third, true)))
        val next = mutableListOf<Int>()
        assertEquals(output, readWorkspaceReply(id, { queue.removeFirst() }, { next.add(it) }).getJSONObject("gitOutput").getString("diff"))
        assertEquals(listOf(split, 32 * 1024), next)
        val invalid = runCatching { readWorkspaceReply(id, { part(1, third, true) }, { error("unexpected continuation") }) }
        assertTrue(invalid.exceptionOrNull() is RemoteFailure)
    }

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
                    val catalog = peer.sessionCatalog()
                    val session = catalog.sessions.single { it.mode == "acp" }
                    val terminal = catalog.sessions.single { it.mode == "pty" }
                    assertTrue(catalog.toolsAvailable)
                    assertEquals("Mac fixture", session.name)
                    val status = peer.git(session.id, GitRequest.status(fetch = true), null)
                    val root = status.getString("root")
                    assertEquals("main", status.getJSONObject("snapshot").getString("branch"))
                    assertEquals(33_000, peer.git(session.id, GitRequest.diff("test.txt", false), root).getString("diff").length)
                    assertEquals("Fixture task", peer.shortcuts().single().getString("name"))
                    val firstPage = peer.terminal(terminal.id, null)
                    assertTrue(firstPage.getBoolean("reset"))
                    assertEquals("\u001b[32m中文", String(Base64.decode(firstPage.getString("data"), Base64.NO_WRAP)))
                    peer.terminalInput(terminal.id, bytes = byteArrayOf(3), columns = 80, rows = 24)
                    assertEquals(firstPage.getLong("next"), peer.terminal(terminal.id, firstPage.getLong("next")).getLong("start"))
                    val attachment = PeerAttachment(uuid(), "test.txt", "text/plain", 5)
                    peer.attachmentTransfer("upload", "fixture", session.id, attachment.id, 0) {
                        put("attachment", attachment.encode())
                        put("data", "aGVsbG8=")
                        put("final", true)
                    }
                    val latest = peer.conversation(session.id)
                    assertEquals("Ready on Mac helper", latest.messages.single().text)
                    val older = peer.conversation(session.id, checkNotNull(latest.olderCursor))
                    assertTrue(older.readingHistory)
                    assertEquals("Older fixture message", older.messages.single().text)
                    val command = uuid()
                    assertEquals("completed", peer.sendCommandFrame(session.id, command, encodePeerCommand("turn.start",
                        session.id, command, "synthetic task", attachmentIds = listOf(attachment.id))).status)
                    peer.deleteAttachment("fixture", session.id, attachment.id)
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
