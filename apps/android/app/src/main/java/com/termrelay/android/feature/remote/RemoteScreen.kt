package com.termrelay.android.feature.remote

import android.content.ActivityNotFoundException
import android.content.Intent
import android.net.Uri
import androidx.activity.compose.BackHandler
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawingPadding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.material3.Button
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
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
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.unit.dp
import com.termrelay.android.core.model.ConnectionSettings
import com.termrelay.android.core.network.AuthorizationLost
import com.termrelay.android.core.network.Pairing
import com.termrelay.android.core.network.RemoteFailure
import com.termrelay.android.core.network.RemoteProtocol
import com.termrelay.android.core.network.json
import com.termrelay.android.core.network.uuid
import com.termrelay.android.core.peer.Conversation
import com.termrelay.android.core.peer.PeerWorkbench
import com.termrelay.android.core.peer.RemoteSession
import com.termrelay.android.core.peer.Workspace
import com.termrelay.android.core.peer.workspaces
import com.termrelay.android.core.storage.PeerCredentials
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.TimeoutCancellationException
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeout
import org.json.JSONArray
import java.io.IOException

@Composable
internal fun RemoteScreen(settings: ConnectionSettings, onSettings: () -> Unit) {
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    val storage = remember { PeerCredentials(context) }
    val address = settings.serverAddress
    var started by remember { mutableStateOf(false) }
    var credential by remember { mutableStateOf<String?>(null) }
    var authorization by remember { mutableStateOf<Pairing?>(null) }
    var pairAttempt by remember { mutableIntStateOf(0) }
    var generation by remember { mutableIntStateOf(0) }
    var workspace by remember { mutableStateOf<Workspace?>(null) }
    var catalog by remember { mutableStateOf(emptyList<Workspace>()) }
    var peer by remember { mutableStateOf<PeerWorkbench?>(null) }
    var sessions by remember { mutableStateOf(emptyList<RemoteSession>()) }
    var selected by remember { mutableStateOf<RemoteSession?>(null) }
    var conversation by remember { mutableStateOf<Conversation?>(null) }
    var draft by remember(selected?.id) { mutableStateOf("") }
    var receipt by remember { mutableStateOf<String?>(null) }
    var status by remember { mutableStateOf<String?>(null) }
    var error by remember { mutableStateOf<String?>(null) }
    var connecting by remember { mutableStateOf(false) }
    var operating by remember { mutableStateOf(false) }

    fun report(reason: Exception) {
        error = when (reason) {
            is TimeoutCancellationException -> "连接或操作超时，请核对网络和远端状态。"
            is RemoteFailure -> reason.message
            is IOException -> "网络或本地存储暂不可用，请重试。"
            else -> "无法处理远端响应或读取本机凭据。"
        }
    }

    LaunchedEffect(address) {
        try {
            credential = withContext(Dispatchers.IO) { storage.credential(address) }
        } catch (reason: Exception) {
            if (reason is CancellationException) throw reason
            report(reason)
        } finally {
            started = true
        }
    }

    LaunchedEffect(pairAttempt) {
        if (pairAttempt == 0) return@LaunchedEffect
        error = null
        connecting = true
        try {
            val protocol = RemoteProtocol(address)
            val identity = withContext(Dispatchers.IO) { storage.identity() }
            val info = protocol.pair(identity.id, settings.deviceName, "0.1.0")
            authorization = info
            withTimeout(info.expiresIn * 1000L) {
                var delivered: String? = null
                while (delivered == null) {
                    delay(info.pollInterval * 1000L)
                    delivered = protocol.exchange(info)
                }
                withContext(Dispatchers.IO) { storage.saveCredential(address, delivered) }
                credential = delivered
            }
        } catch (reason: TimeoutCancellationException) {
            error = "配对请求已过期，请重新发起。"
        } catch (reason: Exception) {
            if (reason is CancellationException) throw reason
            report(reason)
        } finally {
            authorization = null
            connecting = false
        }
    }

    LaunchedEffect(credential, workspace, generation) {
        val token = credential ?: return@LaunchedEffect
        val destination = workspace
        catalog = emptyList()
        sessions = emptyList()
        connecting = true
        error = null
        try {
            val identity = withContext(Dispatchers.IO) { storage.identity() }
            RemoteProtocol(address).signal(identity.id, token).use { signal ->
                signal.send("peer.enroll", json("publicKey" to identity.publicKey, "hostingEnabled" to false, "workspaces" to JSONArray()))
                catalog = workspaces(signal.expect("peer.authorizations"), identity)
                if (destination == null) {
                    connecting = false
                    while (true) catalog = workspaces(signal.expect("peer.authorizations", deadline = false), identity)
                } else {
                    if (destination !in catalog) throw RemoteFailure("远端工作区已不可用。")
                    PeerWorkbench(context).use { direct ->
                        direct.connect(signal, identity, destination)
                        sessions = direct.sessions()
                        peer = direct
                        try {
                            connecting = false
                            while (true) {
                                val next = workspaces(signal.expect("peer.authorizations", deadline = false), identity)
                                if (destination !in next) throw RemoteFailure("远端已关闭直连或工作区已不可用。")
                            }
                        } finally {
                            peer = null
                        }
                    }
                }
            }
        } catch (_: AuthorizationLost) {
            try {
                withContext(Dispatchers.IO) { storage.forgetCredential(address) }
                credential = null
                workspace = null
                selected = null
                status = null
                error = "设备授权无效，请重新配对。"
            } catch (reason: IOException) {
                report(reason)
            }
        } catch (reason: Exception) {
            if (reason is CancellationException && reason !is TimeoutCancellationException) throw reason
            conversation = null
            report(reason)
            catalog = emptyList()
        } finally {
            connecting = false
        }
    }

    val session = selected
    val direct = peer
    val receiptScope = if (workspace != null && session != null) "$address:${workspace?.route}:${session.id}" else null
    LaunchedEffect(session, direct) {
        conversation = null
        receipt = null
        if (session == null || direct == null || receiptScope == null) return@LaunchedEffect
        try {
            receipt = withContext(Dispatchers.IO) { storage.pending(receiptScope) }
            while (true) {
                if (!operating) {
                    operating = true
                    try { conversation = direct.conversation(session.id) } finally { operating = false }
                }
                delay(1_500)
            }
        } catch (reason: Exception) {
            if (reason is CancellationException && reason !is TimeoutCancellationException) throw reason
            conversation = null
            report(reason)
        }
    }
    fun execute(type: String, text: String? = null, turn: String? = null) {
        if (operating || direct == null || session == null || receiptScope == null) return
        if (text != null && (text.toByteArray().size > 48 * 1024 ||
                json("type" to type, "sessionId" to session.id, "commandId" to uuid(), "text" to text)
                    .toString().toByteArray().size > 52 * 1024 - 128)) {
            error = "消息超过远端大小限制。"
            return
        }
        operating = true
        val checking = type == "turn.status"
        val id = if (checking) receipt ?: run { operating = false; return } else uuid()
        scope.launch {
            error = null
            status = null
            try {
                if (!checking) {
                    withContext(Dispatchers.IO) { storage.savePending(receiptScope, id) }
                    receipt = id
                }
                if (direct !== peer || selected != session) throw RemoteFailure("会话已切换，请核对原操作。")
                when (direct.command(type, session.id, id, text, turn)) {
                    "completed" -> {
                        withContext(Dispatchers.IO) { storage.clearPending(receiptScope) }
                        receipt = null
                        if (text != null) draft = ""
                        status = "远端已确认操作。"
                    }
                    "rejected" -> {
                        withContext(Dispatchers.IO) { storage.clearPending(receiptScope) }
                        receipt = null
                        error = "远端拒绝操作。"
                    }
                    else -> status = "结果未知；请核对原操作，不会自动重发。"
                }
            } catch (reason: Exception) {
                if (reason is CancellationException && reason !is TimeoutCancellationException) throw reason
                report(reason)
            } finally {
                operating = false
            }
        }
    }

    val goBack = {
        if (!operating) {
            when {
                selected != null -> { selected = null; status = null; error = null; generation++ }
                workspace != null -> workspace = null
                else -> onSettings()
            }
        }
    }
    BackHandler(onBack = goBack)

    Surface(Modifier.fillMaxSize()) {
        Column(Modifier.safeDrawingPadding().imePadding().padding(20.dp), verticalArrangement = Arrangement.spacedBy(12.dp)) {
            Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                OutlinedButton(onClick = goBack, enabled = !operating) { Text("返回") }
                if (credential != null && !connecting) OutlinedButton(onClick = { generation++ }, enabled = !operating) { Text("重新连接") }
            }
            Text(session?.name ?: workspace?.name ?: "远程工作台", style = MaterialTheme.typography.headlineSmall)
            error?.let { Text(it, color = MaterialTheme.colorScheme.error) }
            status?.let { Text(it, color = MaterialTheme.colorScheme.primary) }
            if (connecting && authorization == null) CircularProgressIndicator()
            if (credential == null) {
                val info = authorization
                if (info != null) {
                    Text("配对码：${info.userCode} · 在浏览器确认同一个配对码")
                    Button(onClick = {
                        try { context.startActivity(Intent(Intent.ACTION_VIEW, Uri.parse(info.verification.toString()))) }
                        catch (_: ActivityNotFoundException) { error = "没有可打开设备授权页的浏览器。" }
                    }) { Text("打开浏览器授权") }
                } else if (started && !connecting) {
                    Button(onClick = { pairAttempt++ }) { Text("发起设备配对") }
                }
            } else if (session != null) {
                val snapshot = conversation
                Text(if (direct == null) "P2P 未连接" else "P2P 已连接 · 最近消息")
                LazyColumn(Modifier.weight(1f), reverseLayout = true, verticalArrangement = Arrangement.spacedBy(8.dp)) {
                    items(snapshot?.messages.orEmpty().asReversed(), key = { it.id }) { message ->
                        Text("${if (message.role == "user") "你" else "助手"} · ${message.text}")
                    }
                }
                if (receipt != null) {
                    OutlinedButton(onClick = { execute("turn.status") }, enabled = direct != null && !operating) { Text("核对上次操作") }
                } else if (direct != null && snapshot != null) {
                    val turn = snapshot.turn
                    val canSend = if (turn == null) snapshot.ready else snapshot.steering
                    if (canSend) {
                        OutlinedTextField(draft, { draft = it }, Modifier.fillMaxWidth(), label = { Text("远程消息") })
                        Button(onClick = { execute(if (turn == null) "turn.start" else "turn.steer", draft.trim(), turn) },
                            enabled = !operating && draft.isNotBlank()) { Text(if (turn == null) "发送任务" else "回复当前任务") }
                    }
                    if (turn != null) OutlinedButton(onClick = { execute("turn.interrupt", turn = turn) }, enabled = !operating) { Text("中断任务") }
                }
            } else if (workspace != null) {
                if (direct != null) Text("P2P 已连接")
                if (!connecting && error == null && sessions.isEmpty()) Text("没有打开的会话。")
                LazyColumn(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                    items(sessions, key = { it.id }) { item ->
                        OutlinedButton(onClick = { selected = item }, enabled = direct != null && item.mode == "acp",
                            modifier = Modifier.fillMaxWidth()) { Text(if (item.mode == "acp") item.name else "${item.name} · 此版本暂不支持终端") }
                    }
                }
            } else {
                if (!connecting && error == null && catalog.isEmpty()) Text("未发现开启 P2P 的远端 Mac 工作区。")
                LazyColumn(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                    items(catalog, key = { it.route }) { item ->
                        OutlinedButton(onClick = { workspace = item }, modifier = Modifier.fillMaxWidth()) { Text("${item.device} · ${item.name}") }
                    }
                }
            }
        }
    }
}
