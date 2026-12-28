package com.termrelay.android.core.storage

import android.content.Context
import androidx.datastore.preferences.core.edit
import androidx.datastore.preferences.core.stringPreferencesKey
import androidx.datastore.preferences.preferencesDataStore
import com.termrelay.android.core.model.ConnectionSettings
import com.termrelay.android.core.model.DEFAULT_SERVER_ADDRESS
import kotlinx.coroutines.flow.first

private val Context.settingsDataStore by preferencesDataStore(name = "connection")

class ConnectionSettingsStore(context: Context) {
    private val dataStore = context.applicationContext.settingsDataStore

    suspend fun load(defaultName: String): ConnectionSettings {
        val saved = dataStore.data.first()
        return ConnectionSettings(
            saved[deviceName] ?: defaultName,
            saved[serverAddress]?.takeUnless { it.isBlank() } ?: DEFAULT_SERVER_ADDRESS,
        )
    }

    suspend fun save(settings: ConnectionSettings) {
        dataStore.edit { saved ->
            saved[deviceName] = settings.deviceName
            saved[serverAddress] = settings.serverAddress
        }
    }

    private companion object {
        val deviceName = stringPreferencesKey("device_name")
        val serverAddress = stringPreferencesKey("server_address")
    }
}
