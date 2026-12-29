package com.termrelay.android

import androidx.activity.compose.setContent
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.material3.MaterialTheme
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.test.assertIsNotEnabled
import androidx.compose.ui.test.junit4.createEmptyComposeRule
import androidx.compose.ui.test.onNodeWithContentDescription
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.test.core.app.ActivityScenario
import androidx.test.platform.app.InstrumentationRegistry
import com.termrelay.android.core.model.ConnectionSettings
import com.termrelay.android.core.network.json
import com.termrelay.android.core.peer.decodeConversation
import com.termrelay.android.core.storage.ConnectionSettingsStore
import com.termrelay.android.feature.remote.ChatContent
import com.termrelay.android.feature.remote.ChatComposer
import kotlinx.coroutines.runBlocking
import org.json.JSONArray
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test

class WorkbenchConversationTest {
    @get:Rule val compose = createEmptyComposeRule()

    @Test
    fun keepsLatestTwentyRowsAndPreservesAttentionOutsideTheWindow() {
        val rows = JSONArray().put(json("userInput" to json("_0" to json("request" to json("id" to "pending")))))
        for (index in 1..5_000) rows.put(message(index))
        val snapshot = decodeConversation("fixture", json("sessionId" to "fixture", "ready" to true,
            "timeline" to rows, "olderCursor" to "message:4981"))
        assertEquals((4981..5000).map { "message:$it" }, snapshot.messages.map { it.id })
        assertEquals("message:4981", snapshot.olderCursor)
        assertTrue(snapshot.needsAttention)
    }

    @Test
    fun historyActionKeepsCachedLatestReachableWhenDisconnected() {
        val context = InstrumentationRegistry.getInstrumentation().targetContext
        val settings = ConnectionSettingsStore(context)
        val original = runBlocking { settings.load(android.os.Build.MODEL) }
        val latest = decodeConversation("fixture", json("sessionId" to "fixture", "ready" to true,
            "timeline" to JSONArray().put(message(21)), "olderCursor" to "message:21"))
        val older = decodeConversation("fixture", json("sessionId" to "fixture", "ready" to true,
            "timeline" to JSONArray().put(message(20)), "readingHistory" to true))
        try {
            runBlocking { settings.save(ConnectionSettings("Chat fixture", "wss://127.0.0.1:1/ws/client-public")) }
            ActivityScenario.launch(MainActivity::class.java).use { scenario ->
                scenario.onActivity { activity ->
                    activity.setContent {
                        MaterialTheme {
                            var history by remember { mutableStateOf(false) }
                            ChatContent(latest, older.takeIf { history }, connected = !history, pageBusy = false,
                                timeline = rememberLazyListState(), modifier = Modifier.fillMaxSize(),
                                onOlder = { cursor ->
                                    assertEquals("message:21", cursor)
                                    history = true
                                }, onLatest = { history = false })
                        }
                    }
                }
                compose.onNodeWithText("消息 21").assertExists()
                compose.onNodeWithText("查看更早消息").performClick()
                compose.onNodeWithText("消息 20").assertExists()
                compose.onNodeWithContentDescription("返回最新消息").performClick()
                compose.onNodeWithText("消息 21").assertExists()
            }
        } finally {
            runBlocking { settings.save(original) }
        }
    }

    private fun message(index: Int) = json("message" to json("_0" to
        json("id" to index.toString(), "role" to "assistant", "text" to "消息 $index")))

    @Test
    fun composerChangesActionWithTurnAndBlocksNewWorkUntilReceiptIsResolved() {
        val context = InstrumentationRegistry.getInstrumentation().targetContext
        val settings = ConnectionSettingsStore(context)
        val original = runBlocking { settings.load(android.os.Build.MODEL) }
        val idle = decodeConversation("fixture", json("sessionId" to "fixture", "ready" to true, "timeline" to JSONArray()))
        var sends = 0
        var interrupts = 0
        try {
            runBlocking { settings.save(ConnectionSettings("Composer fixture", "wss://127.0.0.1:1/ws/client-public")) }
            ActivityScenario.launch(MainActivity::class.java).use { scenario ->
                scenario.onActivity { activity ->
                    activity.setContent {
                        MaterialTheme {
                            var current by remember { mutableStateOf(idle) }
                            var pending by remember { mutableStateOf(false) }
                            ChatComposer("fixture draft", {}, current, connected = true, busy = false, hasReceipt = pending,
                                onSend = {
                                    sends++
                                    if (current.turn == null) current = current.copy(ready = false, turn = "fixture-turn", steering = true)
                                    else pending = true
                                }, onInterrupt = { interrupts++ }, onReceipt = { pending = false })
                        }
                    }
                }
                compose.onNodeWithContentDescription("发送任务").performClick()
                compose.onNodeWithText("中断任务").performClick()
                compose.onNodeWithContentDescription("回复当前任务").performClick()
                compose.onNodeWithContentDescription("回复当前任务").assertIsNotEnabled()
                compose.onNodeWithText("核对上次操作").performClick()
                compose.onNodeWithText("中断任务").assertExists()
                assertEquals(2, sends)
                assertEquals(1, interrupts)
            }
        } finally {
            runBlocking { settings.save(original) }
        }
    }
}
