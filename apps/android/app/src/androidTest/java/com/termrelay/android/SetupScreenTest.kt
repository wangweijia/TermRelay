package com.termrelay.android

import androidx.compose.ui.test.assertTextContains
import androidx.compose.ui.test.assertIsSelected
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
import com.termrelay.android.core.storage.ConnectionSettingsStore
import com.termrelay.android.core.storage.PeerCredentials
import kotlinx.coroutines.runBlocking
import java.net.URI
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
    fun settingsIsABottomTabAndKeepsItsDraftAcrossTabSwitches() {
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
                waitForText("设置")
                compose.onNodeWithTag("workbench-settings").performClick().assertIsSelected()
                waitForText(context.getString(R.string.save_settings))
                compose.onNodeWithTag("server-address").performTextReplacement(draft)
                compose.onNodeWithTag("workbench-devices").performClick().assertIsSelected()
                compose.onNodeWithTag("server-address").assertDoesNotExist()
                compose.onNodeWithTag("workbench-settings").performClick().assertIsSelected()
                compose.onNodeWithTag("server-address").assertTextContains(draft)
                compose.onNodeWithText(open).assertDoesNotExist()
            }
        } finally {
            runBlocking { store.save(original) }
        }
    }

    private fun waitForText(value: String) {
        compose.waitUntil(5_000) {
            compose.onAllNodesWithText(value).fetchSemanticsNodes().isNotEmpty()
        }
    }
}
