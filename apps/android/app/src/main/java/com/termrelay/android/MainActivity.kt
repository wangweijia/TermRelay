package com.termrelay.android

import android.os.Build
import android.os.Bundle
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.darkColorScheme
import androidx.compose.material3.lightColorScheme
import androidx.compose.ui.graphics.Color
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.saveable.rememberSaveableStateHolder
import androidx.compose.runtime.setValue
import com.termrelay.android.core.model.ConnectionSettings
import com.termrelay.android.core.storage.ConnectionSettingsStore
import com.termrelay.android.core.storage.PeerCredentials
import com.termrelay.android.feature.onboarding.SetupScreen
import com.termrelay.android.feature.remote.RemoteScreen
import com.termrelay.android.feature.remote.WorkbenchTab

class MainActivity : ComponentActivity() {
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        enableEdgeToEdge()
        val store = ConnectionSettingsStore(this)
        val credentials = PeerCredentials(this)
        setContent {
            MaterialTheme(colorScheme = if (isSystemInDarkTheme()) Dark else Light) {
                var server by rememberSaveable { mutableStateOf<String?>(null) }
                var name by rememberSaveable { mutableStateOf(Build.MODEL) }
                var resumeOnLaunch by rememberSaveable { mutableStateOf(true) }
                var tab by rememberSaveable { mutableStateOf(WorkbenchTab.Sessions) }
                val settingsState = rememberSaveableStateHolder()
                val address = server
                if (address == null) {
                    SetupScreen(store = store, defaultName = Build.MODEL, onSettingsLoaded = {
                        if (resumeOnLaunch && (credentials.hasPairing(it.serverAddress) || credentials.hasCredential(it.serverAddress))) {
                            name = it.deviceName
                            server = it.serverAddress
                        }
                        resumeOnLaunch = false
                    }, onConnect = {
                        name = it.deviceName
                        server = it.serverAddress
                    })
                } else {
                    key(address) {
                        RemoteScreen(ConnectionSettings(name, address), tab, onTab = { tab = it }) {
                            settingsState.SaveableStateProvider("connection-settings") {
                                SetupScreen(store, defaultName = Build.MODEL, embedded = true, onSaved = {
                                    name = it.deviceName
                                    server = it.serverAddress
                                })
                            }
                        }
                    }
                }
            }
        }
    }
}

private val Light = lightColorScheme(primary = Color(0xFF006B5B), surface = Color(0xFFF7FAF8))
private val Dark = darkColorScheme(primary = Color(0xFF80D6C1), surface = Color(0xFF101A18))
