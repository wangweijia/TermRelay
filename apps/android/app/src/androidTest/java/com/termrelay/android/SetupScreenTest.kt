package com.termrelay.android

import androidx.compose.ui.test.assertTextContains
import androidx.compose.ui.test.junit4.createEmptyComposeRule
import androidx.compose.ui.test.onAllNodesWithText
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performTextReplacement
import androidx.test.core.app.ActivityScenario
import androidx.test.platform.app.InstrumentationRegistry
import com.termrelay.android.core.storage.ConnectionSettingsStore
import kotlinx.coroutines.runBlocking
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

    private fun waitForText(value: String) {
        compose.waitUntil(5_000) {
            compose.onAllNodesWithText(value).fetchSemanticsNodes().isNotEmpty()
        }
    }
}
