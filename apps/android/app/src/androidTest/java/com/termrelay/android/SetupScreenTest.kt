package com.termrelay.android

import androidx.activity.compose.setContent
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.material3.MaterialTheme
import androidx.compose.ui.Modifier
import androidx.compose.ui.test.assertTextContains
import androidx.compose.ui.test.junit4.createEmptyComposeRule
import androidx.compose.ui.test.onAllNodesWithText
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performTextReplacement
import androidx.test.core.app.ActivityScenario
import androidx.test.platform.app.InstrumentationRegistry
import com.termrelay.android.core.model.ConnectionSettings
import com.termrelay.android.core.network.Pairing
import com.termrelay.android.core.peer.Workspace
import com.termrelay.android.core.storage.ConnectionSettingsStore
import com.termrelay.android.core.storage.PeerCredentials
import com.termrelay.android.core.peer.RemoteSession
import com.termrelay.android.feature.remote.DeviceSessions
import kotlinx.coroutines.runBlocking
import java.net.URI
import org.junit.Assert.assertEquals
import org.junit.Rule
import org.junit.Test

class SetupScreenTest {
    @get:Rule val compose = createEmptyComposeRule()

    @Test
    fun rejectsInvalidAddressAndRestoresSavedAddressOnReopen() {
        val context = InstrumentationRegistry.getInstrumentation().targetContext
        val store = ConnectionSettingsStore(context)
        val original = runBlocking { store.load(android.os.Build.MODEL) }
        val save = context.getString(R.string.save_settings)
        val invalid = context.getString(R.string.validation_address)
        val saved = context.getString(R.string.settings_saved)
        val address = "wss://relay.example.com/ws/client-public"

        try {
            runBlocking { store.save(ConnectionSettings("Settings fixture", "wss://setup.example.com/ws/client-public")) }
            ActivityScenario.launch(MainActivity::class.java).use {
                waitForText(save)
                compose.onNodeWithTag("server-address").performTextReplacement("not a server address")
                compose.onNodeWithText(save).performClick()
                waitForText(invalid)
                compose.onNodeWithTag("server-address").performTextReplacement(address)
                compose.onNodeWithText(save).performClick()
                waitForText(saved)
            }

            ActivityScenario.launch(MainActivity::class.java).use {
                waitForText(save)
                compose.onNodeWithTag("server-address").assertTextContains(address)
            }
        } finally {
            runBlocking { store.save(original) }
        }
    }

    @Test
    fun coldLaunchResumesPendingPairingWithoutGeneratingAnotherCode() {
        val context = InstrumentationRegistry.getInstrumentation().targetContext
        val store = ConnectionSettingsStore(context)
        val storage = PeerCredentials(context)
        val original = runBlocking { store.load(android.os.Build.MODEL) }
        val address = "wss://127.0.0.1:1/ws/client-public"
        val pairing = Pairing("fixture-id", "fixture-device-code", "TEST-1234",
            URI("https://127.0.0.1:1/client/authorize"), System.currentTimeMillis() + 120_000L, 3)
        try {
            runBlocking { store.save(ConnectionSettings("Pairing fixture", address)) }
            storage.savePairing(address, pairing)
            repeat(2) {
                ActivityScenario.launch(MainActivity::class.java).use {
                    waitForText("配对码：TEST-1234 · 在浏览器确认同一个配对码")
                    compose.onNodeWithText("已批准，立即检查").assertExists()
                }
            }
        } finally {
            storage.clearPairing(address)
            runBlocking { store.save(original) }
        }
    }

    @Test
    fun settingsKeepsItsDraftWhenReturningToWorkbench() {
        val context = InstrumentationRegistry.getInstrumentation().targetContext
        val store = ConnectionSettingsStore(context)
        val original = runBlocking { store.load(android.os.Build.MODEL) }
        val fixture = "wss://settings-tabs.example.com/ws/client-public"
        val draft = "wss://draft.example.com/ws/client-public"
        try {
            runBlocking { store.save(ConnectionSettings("Settings fixture", fixture)) }
            ActivityScenario.launch(MainActivity::class.java).use {
                val open = context.getString(R.string.open_workbench)
                waitForText(open)
                compose.onNodeWithText(open).performClick()
                waitForText("远程工作台")
                compose.onNodeWithTag("workbench-settings").performClick()
                waitForText(context.getString(R.string.save_settings))
                compose.onNodeWithTag("server-address").performTextReplacement(draft)
                compose.onNodeWithTag("workbench-devices").assertDoesNotExist()
                compose.onNodeWithTag("workbench-back").performClick()
                compose.onNodeWithTag("server-address").assertDoesNotExist()
                compose.onNodeWithTag("workbench-settings").performClick()
                compose.onNodeWithTag("server-address").assertTextContains(draft)
                compose.onNodeWithText(open).assertDoesNotExist()
            }
        } finally {
            runBlocking { store.save(original) }
        }
    }

    @Test
    fun deviceCreationDoesNotRequireSelectingASessionAndSessionsKeepTheirRoutes() {
        val first = Workspace("route-a", "Project A", "Mac", "key-a", deviceId = "mac-a")
        val second = first.copy(route = "route-b", name = "Project B")
        val other = Workspace("route-c", "Project C", "Mac", "key-b", deviceId = "mac-b")
        var sessionsTarget: Workspace? = null
        var createTarget: List<Workspace>? = null
        val inventory = mapOf(first to listOf(RemoteSession("1", "Chat A", "acp")),
            second to listOf(RemoteSession("2", "Terminal B", "pty")), other to emptyList())
        ActivityScenario.launch(MainActivity::class.java).use { scenario ->
            scenario.onActivity { activity ->
                activity.setContent {
                    MaterialTheme {
                        DeviceSessions(listOf(first, second, other), mapOf("mac-a" to true), inventory, emptyMap(), loading = false,
                            failed = false, modifier = Modifier.fillMaxSize(), listState = rememberLazyListState(),
                            onToggle = {}, onSession = { route, _ -> sessionsTarget = route },
                            onCreate = { createTarget = it }, onTool = { _, _ -> })
                    }
                }
            }
            waitForText("Chat A")
            compose.onNodeWithText("查看会话").assertDoesNotExist()
            compose.onNodeWithTag("device-create:mac-a").performClick()
            compose.runOnIdle {
                assertEquals(listOf(first, second), createTarget)
                assertEquals(null, sessionsTarget)
            }
            compose.onNodeWithTag("device-create:mac-b").performClick()
            compose.runOnIdle { assertEquals(listOf(other), createTarget) }
            compose.onNodeWithText("Terminal B").performClick()
            compose.runOnIdle { assertEquals(second, sessionsTarget) }
        }
    }

    private fun waitForText(value: String) {
        compose.waitUntil(5_000) {
            compose.onAllNodesWithText(value).fetchSemanticsNodes().isNotEmpty()
        }
    }
}
