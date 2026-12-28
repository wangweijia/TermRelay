package com.termrelay.android.feature.onboarding

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawingPadding
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Button
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.unit.dp
import com.termrelay.android.R
import com.termrelay.android.core.model.ConnectionSettings
import com.termrelay.android.core.model.isServerAddress
import com.termrelay.android.core.storage.ConnectionSettingsStore
import java.io.IOException
import kotlinx.coroutines.launch

@Composable
fun SetupScreen(
    store: ConnectionSettingsStore,
    defaultName: String,
    embedded: Boolean = false,
    onSettingsLoaded: (ConnectionSettings) -> Unit = {},
    onSaved: (ConnectionSettings) -> Unit = {},
    onConnect: (ConnectionSettings) -> Unit = {},
) {
    var name by rememberSaveable { mutableStateOf(defaultName) }
    var address by rememberSaveable { mutableStateOf("") }
    var hasDraft by rememberSaveable { mutableStateOf(false) }
    var loading by remember { mutableStateOf(true) }
    var loadFailed by remember { mutableStateOf(false) }
    var retry by remember { mutableIntStateOf(0) }
    var saving by remember { mutableStateOf(false) }
    var submitted by rememberSaveable { mutableStateOf(false) }
    var feedback by remember { mutableStateOf<Int?>(null) }
    val scope = rememberCoroutineScope()
    val invalidName = submitted && name.isBlank()
    val invalidAddress = submitted && !isServerAddress(address)

    LaunchedEffect(store, retry) {
        loading = true
        loadFailed = false
        try {
            val settings = store.load(defaultName)
            if (!hasDraft) {
                name = settings.deviceName
                address = settings.serverAddress
            }
            onSettingsLoaded(settings)
        } catch (_: IOException) {
            loadFailed = true
        } finally {
            loading = false
        }
    }

    Surface(Modifier.fillMaxSize()) {
        Box(
            Modifier.then(if (embedded) Modifier else Modifier.safeDrawingPadding().imePadding()).verticalScroll(rememberScrollState()),
            contentAlignment = Alignment.TopCenter,
        ) {
            Column(
                Modifier.widthIn(max = 520.dp).fillMaxWidth().padding(if (embedded) 4.dp else 24.dp),
                verticalArrangement = Arrangement.spacedBy(16.dp),
            ) {
                if (!embedded) {
                    Text(">_  ${stringResource(R.string.app_name)}", color = MaterialTheme.colorScheme.primary,
                        fontFamily = FontFamily.Monospace, style = MaterialTheme.typography.titleLarge)
                    Text(stringResource(R.string.onboarding_title), style = MaterialTheme.typography.headlineMedium)
                    Text(stringResource(R.string.onboarding_description), color = MaterialTheme.colorScheme.onSurfaceVariant)
                }
                when {
                    loading -> CircularProgressIndicator()
                    loadFailed -> {
                        Text(stringResource(R.string.settings_load_error), color = MaterialTheme.colorScheme.error)
                        Button(onClick = { retry++ }) { Text(stringResource(R.string.retry)) }
                    }
                    else -> Surface(
                        shape = MaterialTheme.shapes.large,
                        color = MaterialTheme.colorScheme.surfaceContainer,
                    ) {
                        Column(Modifier.fillMaxWidth().padding(16.dp), verticalArrangement = Arrangement.spacedBy(12.dp)) {
                            Text(stringResource(R.string.connection_settings), style = MaterialTheme.typography.titleMedium)
                            OutlinedTextField(
                                value = name,
                                onValueChange = { name = it; hasDraft = true; feedback = null },
                                label = { Text(stringResource(R.string.device_name)) },
                                supportingText = if (invalidName) ({ Text(stringResource(R.string.validation_name)) }) else null,
                                isError = invalidName, enabled = !saving, singleLine = true,
                                modifier = Modifier.fillMaxWidth(),
                            )
                            OutlinedTextField(
                                value = address,
                                onValueChange = { address = it; hasDraft = true; feedback = null },
                                label = { Text(stringResource(R.string.server_address)) },
                                supportingText = if (invalidAddress) ({ Text(stringResource(R.string.validation_address)) }) else null,
                                keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Uri),
                                isError = invalidAddress, enabled = !saving, singleLine = true,
                                modifier = Modifier.fillMaxWidth().testTag("server-address"),
                            )
                            Button(
                                onClick = {
                                    submitted = true
                                    if (name.isNotBlank() && isServerAddress(address)) {
                                        val settings = ConnectionSettings(name.trim(), address.trim())
                                        saving = true
                                        feedback = null
                                        scope.launch {
                                            try {
                                                store.save(settings)
                                                name = settings.deviceName
                                                address = settings.serverAddress
                                                hasDraft = false
                                                feedback = R.string.settings_saved
                                                onSaved(settings)
                                            } catch (_: IOException) {
                                                feedback = R.string.settings_save_error
                                            } finally {
                                                saving = false
                                            }
                                        }
                                    }
                                },
                                enabled = !saving,
                                modifier = Modifier.fillMaxWidth(),
                            ) { Text(stringResource(R.string.save_settings)) }
                            if (!embedded) Button(
                                onClick = { onConnect(ConnectionSettings(name.trim(), address.trim())) },
                                enabled = !saving && !hasDraft && name.isNotBlank() && isServerAddress(address),
                                modifier = Modifier.fillMaxWidth(),
                            ) { Text(stringResource(R.string.open_workbench)) }
                            feedback?.let {
                                Text(
                                    stringResource(it), Modifier.semantics { liveRegion = LiveRegionMode.Polite },
                                    color = if (it == R.string.settings_save_error) MaterialTheme.colorScheme.error
                                    else MaterialTheme.colorScheme.primary,
                                )
                            }
                        }
                    }
                }
                Text(stringResource(R.string.connection_scope), color = MaterialTheme.colorScheme.onSurfaceVariant,
                    style = MaterialTheme.typography.bodySmall)
            }
        }
    }
}
