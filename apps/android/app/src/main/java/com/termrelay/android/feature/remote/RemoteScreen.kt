package com.termrelay.android.feature.remote

import android.Manifest
import android.content.ActivityNotFoundException
import android.content.Intent
import android.graphics.Bitmap
import android.net.Uri
import android.os.Build
import androidx.activity.compose.BackHandler
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.Image
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawingPadding
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.ArrowBack
import androidx.compose.material.icons.filled.MoreVert
import androidx.compose.material.icons.filled.Settings
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.Button
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.LinearProgressIndicator
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateMapOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.runtime.snapshotFlow
import androidx.compose.ui.Alignment
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.compose.LocalLifecycleOwner
import com.termrelay.android.core.model.ConnectionSettings
import com.termrelay.android.core.network.AuthorizationLost
import com.termrelay.android.core.network.Pairing
import com.termrelay.android.core.network.PairingEnded
import com.termrelay.android.core.network.RemoteFailure
import com.termrelay.android.core.network.RemoteProtocol
import com.termrelay.android.core.network.json
import com.termrelay.android.core.network.uuid
import com.termrelay.android.core.peer.Conversation
import com.termrelay.android.core.peer.PeerApproval
import com.termrelay.android.core.peer.PeerAttachment
import com.termrelay.android.core.peer.PeerLaunch
import com.termrelay.android.core.peer.PeerQuestions
import com.termrelay.android.core.peer.PeerWorkbench
import com.termrelay.android.core.peer.RemoteSession
import com.termrelay.android.core.peer.Workspace
import com.termrelay.android.core.peer.encodePeerCommand
import com.termrelay.android.core.peer.attachmentThumbnail
import com.termrelay.android.core.peer.deleteAttachment
import com.termrelay.android.core.peer.uploadAttachment
import com.termrelay.android.core.peer.workspaces
import com.termrelay.android.core.storage.PeerCredentials
import com.termrelay.android.core.storage.PendingLaunch
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.TimeoutCancellationException
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.awaitCancellation
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.flow.collectLatest
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull
import org.json.JSONArray
import java.io.IOException

@Composable
internal fun RemoteScreen(
    settings: ConnectionSettings, tab: WorkbenchTab, onTab: (WorkbenchTab) -> Unit, settingsContent: @Composable () -> Unit,
) {
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    val storage = remember { PeerCredentials(context) }
    val taskNotifications = remember(context) { TaskNotifications(context) }
    var notificationsEnabled by remember { mutableStateOf(taskNotifications.enabled) }
    val requestNotifications = rememberLauncherForActivityResult(ActivityResultContracts.RequestPermission()) { allowed ->
        taskNotifications.enabled = allowed
        notificationsEnabled = allowed
    }
    val address = settings.serverAddress
    var started by remember { mutableStateOf(false) }
    var credential by remember { mutableStateOf<String?>(null) }
    var authorization by remember { mutableStateOf<Pairing?>(null) }
    var pairAttempt by remember { mutableIntStateOf(0) }
    val checkPairing = remember(address) { Channel<Unit>(Channel.CONFLATED) }
    var pairingBusy by remember { mutableStateOf(false) }
    var pollingPairing by remember { mutableStateOf(false) }
    var generation by remember { mutableIntStateOf(0) }
    var workspace by remember { mutableStateOf<Workspace?>(null) }
    val expanded = remember { mutableStateMapOf<String, Boolean>() }
    val inventory = remember { mutableStateMapOf<Workspace, List<RemoteSession>>() }
    val scanErrors = remember { mutableStateMapOf<Workspace, String>() }
    var catalog by remember { mutableStateOf(emptyList<Workspace>()) }
    var peer by remember { mutableStateOf<PeerWorkbench?>(null) }
    var peerWorkspace by remember { mutableStateOf<Workspace?>(null) }
    var launchTools by remember { mutableStateOf(emptyList<String>()) }
    var workspaceToolsAvailable by remember { mutableStateOf(false) }
    var workspaceTool by remember { mutableStateOf<WorkspaceTool?>(null) }
    var pendingLaunch by remember { mutableStateOf<PendingLaunch?>(null) }
    var launchDevice by remember { mutableStateOf<String?>(null) }
    var showActions by remember { mutableStateOf(false) }
    var selected by remember { mutableStateOf<RemoteSession?>(null) }
    var conversation by remember { mutableStateOf<Conversation?>(null) }
    var syncProblem by remember { mutableStateOf(false) }
    var history by remember { mutableStateOf<Conversation?>(null) }
    val drafts = remember(address) { mutableStateMapOf<String, String>() }
    val attachments = remember(address) { mutableStateMapOf<String, List<PeerAttachment>>() }
    val submittedAttachments = remember(address) { mutableMapOf<String, List<String>>() }
    var pickerTarget by remember { mutableStateOf<String?>(null) }
    var uploadProgress by remember { mutableStateOf<Int?>(null) }
    var imagePreview by remember { mutableStateOf<Pair<String, Bitmap>?>(null) }
    val workspaceList = rememberLazyListState()
    val timeline = rememberLazyListState()
    var receipt by remember { mutableStateOf<String?>(null) }
    var status by remember { mutableStateOf<String?>(null) }
    var error by remember { mutableStateOf<String?>(null) }
    var connecting by remember { mutableStateOf(false) }
    var operating by remember { mutableStateOf(false) }

    fun failureMessage(reason: Exception): String =
        when (reason) {
            is TimeoutCancellationException -> "连接或操作超时，请核对网络和远端状态。"
            is RemoteFailure -> reason.message ?: "远端操作失败。"
            is IOException -> "网络或本地存储暂不可用，请重试。"
            else -> "无法处理远端响应或读取本机凭据。"
        }

    fun report(reason: Exception) { error = failureMessage(reason) }

    LaunchedEffect(address) {
        try {
            credential = withContext(Dispatchers.IO) { storage.credential(address) }
            if (credential == null) authorization = withContext(Dispatchers.IO) { storage.pairing(address) }
        } catch (reason: Exception) {
            if (reason is CancellationException) throw reason
            report(reason)
        } finally {
            started = true
        }
    }

    val lifecycle = LocalLifecycleOwner.current.lifecycle
    DisposableEffect(lifecycle, checkPairing) {
        val observer = LifecycleEventObserver { _, event ->
            if (event == Lifecycle.Event.ON_RESUME && authorization != null) checkPairing.trySend(Unit)
        }
        lifecycle.addObserver(observer)
        onDispose { lifecycle.removeObserver(observer) }
    }

    LaunchedEffect(started, pairAttempt) {
        if (!started || credential != null || (pairAttempt == 0 && authorization == null)) return@LaunchedEffect
        error = null
        pairingBusy = true
        pollingPairing = true
        try {
            val protocol = RemoteProtocol(address)
            val info = authorization ?: run {
                val identity = withContext(Dispatchers.IO) { storage.identity() }
                protocol.pair(identity.id, settings.deviceName, "0.1.0").also {
                    withContext(Dispatchers.IO) { storage.savePairing(address, it) }
                }
            }
            authorization = info
            while (true) {
                if (System.currentTimeMillis() >= info.expiresAt) throw PairingEnded("配对请求已过期，请重新发起。")
                val delivered = try {
                    protocol.exchange(info).also { error = null }
                } catch (reason: PairingEnded) {
                    throw reason
                } catch (reason: IOException) {
                    error = if (reason is RemoteFailure) reason.message else "暂时无法查询授权，将继续检查。"
                    null
                }
                if (delivered != null) {
                    withContext(Dispatchers.IO) { storage.saveCredential(address, delivered) }
                    authorization = null
                    credential = delivered
                    return@LaunchedEffect
                }
                pairingBusy = false
                val remaining = info.expiresAt - System.currentTimeMillis()
                withTimeoutOrNull(minOf(info.pollInterval * 1000L, remaining)) { checkPairing.receive() }
                pairingBusy = true
            }
        } catch (reason: PairingEnded) {
            authorization = null
            error = reason.message
            try {
                withContext(Dispatchers.IO) { storage.clearPairing(address) }
            } catch (failure: IOException) {
                report(failure)
            }
        } catch (reason: Exception) {
            if (reason is CancellationException) throw reason
            report(reason)
        } finally {
            pairingBusy = false
            pollingPairing = false
        }
    }

    LaunchedEffect(credential, generation) {
        val token = credential ?: return@LaunchedEffect
        inventory.clear()
        scanErrors.clear()
        connecting = true
        error = null
        try {
            val identity = withContext(Dispatchers.IO) { storage.identity() }
            RemoteProtocol(address).signal(identity.id, token).use { signal ->
                signal.awaitOpen()
                signal.send("peer.enroll", json("publicKey" to identity.publicKey, "hostingEnabled" to false, "workspaces" to JSONArray()))
                suspend fun receiveDevices(initial: Boolean) {
                    val next = workspaces(signal.authorizations(initial), identity)
                    val ids = next.map { it.deviceId }.distinct()
                    if (ids.size == 1 && ids.single() !in expanded) expanded[ids.single()] = true
                    val validRoutes = next.toSet()
                    inventory.keys.retainAll(validRoutes)
                    scanErrors.keys.retainAll(validRoutes)
                    catalog = next
                }
                receiveDevices(true)
                connecting = false
                coroutineScope {
                    // Keep processing discovery updates while a direct connection waits for its answer.
                    launch { while (true) receiveDevices(false) }
                    snapshotFlow {
                        val target = workspace
                        target to if (target == null) catalog.filter { expanded[it.deviceId] == true }
                        else listOfNotNull(target.takeIf { it in catalog })
                    }.collectLatest { (target, routes) ->
                        if (target == null) {
                            for (route in routes) {
                                if (route in inventory || route in scanErrors) continue
                                try {
                                    PeerWorkbench(context).use { probe ->
                                        probe.connect(signal, identity, route)
                                        inventory[route] = probe.sessions()
                                    }
                                } catch (reason: Exception) {
                                    if (reason is CancellationException && reason !is TimeoutCancellationException) throw reason
                                    scanErrors[route] = failureMessage(reason)
                                }
                            }
                            return@collectLatest
                        }
                        connecting = true
                        error = null
                        try {
                            if (routes.isEmpty()) throw RemoteFailure("远端已关闭直连或目录已不可用。")
                            pendingLaunch = withContext(Dispatchers.IO) { storage.pendingLaunch("$address:${target.route}") }
                            PeerWorkbench(context).use { direct ->
                                direct.connect(signal, identity, target)
                                val available = direct.sessionCatalog()
                                inventory[target] = available.sessions
                                scanErrors.remove(target)
                                launchTools = available.launchTools
                                workspaceToolsAvailable = available.toolsAvailable
                                peerWorkspace = target
                                peer = direct
                                connecting = false
                                awaitCancellation()
                            }
                        } catch (reason: Exception) {
                            if (reason is CancellationException && reason !is TimeoutCancellationException) throw reason
                            report(reason)
                        } finally {
                            peer = null
                            peerWorkspace = null
                            workspaceToolsAvailable = false
                            launchTools = emptyList()
                            connecting = false
                        }
                    }
                }
            }
        } catch (_: AuthorizationLost) {
            try {
                withContext(Dispatchers.IO) { storage.forgetCredential(address) }
                credential = null
                workspace = null
                catalog = emptyList()
                launchDevice = null
                workspaceTool = null
                selected = null
                status = null
                error = "设备授权无效，请重新配对。"
            } catch (reason: IOException) {
                report(reason)
            }
        } catch (reason: Exception) {
            if (reason is CancellationException && reason !is TimeoutCancellationException) throw reason
            catalog = emptyList()
            report(reason)
        } finally {
            connecting = false
        }
    }

    val session = selected
    val currentWorkspace = workspace
    val direct = peer.takeIf { peerWorkspace == currentWorkspace }
    val receiptScope = if (currentWorkspace != null && session != null) "$address:${currentWorkspace.route}:${session.id}" else null
    val draft = receiptScope?.let { drafts[it] }.orEmpty()
    val attachmentDraft = receiptScope?.let { attachments[it] }.orEmpty()
    val picker = rememberLauncherForActivityResult(ActivityResultContracts.OpenDocument()) { uri ->
        val target = pickerTarget
        pickerTarget = null
        if (uri != null && target != null && target == receiptScope && direct != null &&
            currentWorkspace != null && session != null && receipt == null && attachmentDraft.size < 8) {
            uploadProgress = 0
            scope.launch {
                try {
                    if (operating) {
                        error = "上一项操作尚未结束，请稍后重新选择附件。"
                        return@launch
                    }
                    operating = true
                    try {
                        error = null
                        val file = direct.uploadAttachment(context, uri, currentWorkspace.workspaceId, session.id) { uploadProgress = it }
                        attachments[target] = attachmentDraft + file
                    } finally { operating = false }
                } catch (reason: Exception) {
                    if (reason is CancellationException && reason !is TimeoutCancellationException) throw reason
                    report(reason)
                } finally { uploadProgress = null }
            }
        } else if (uri != null) {
            error = "会话已切换或附件已达上限，请重新选择。"
        }
    }
    LaunchedEffect(session) {
        conversation = null
        history = null
        showActions = false
        imagePreview = null
        timeline.scrollToItem(0)
    }
    LaunchedEffect(session, direct) {
        syncProblem = false
        receipt = null
        if (session?.mode != "acp" || direct == null || receiptScope == null) return@LaunchedEffect
        conversation = null
        try {
            receipt = withContext(Dispatchers.IO) { storage.pending(receiptScope) }
        } catch (reason: Exception) {
            if (reason is CancellationException) throw reason
            report(reason)
            return@LaunchedEffect
        }

        var failures = 0
        while (true) {
            if (!operating && workspaceTool == null && pickerTarget == null) {
                try {
                    val next = direct.conversation(session.id)
                    if (direct === peer && session == selected) {
                        failures = 0
                        syncProblem = false
                        if (!operating) {
                            taskNotifications.observe(session.id, conversation, next)
                            conversation = next
                        }
                    }
                } catch (reason: Exception) {
                    if (reason is CancellationException && reason !is TimeoutCancellationException) throw reason
                    failures++
                    if (direct === peer && session == selected && (conversation == null || failures >= 2)) {
                        syncProblem = true
                    }
                }
            }
            delay(1_500)
        }
    }

    fun openHistory(cursor: String) {
        if (operating || direct == null || session == null) return
        operating = true
        scope.launch {
            error = null
            try {
                val page = direct.conversation(session.id, cursor)
                if (direct !== peer || session != selected) return@launch
                if (page.readingHistory) {
                    history = page
                } else {
                    history = null
                    conversation = page
                    status = "旧页已不在远端保留范围，已返回最新消息。"
                }
                timeline.requestScrollToItem(0)
            } catch (reason: Exception) {
                if (reason is CancellationException && reason !is TimeoutCancellationException) throw reason
                report(reason)
            } finally { operating = false }
        }
    }

    fun execute(
        type: String, text: String? = null, turn: String? = null, value: String? = null,
        approval: PeerApproval? = null, decision: String? = null,
        questions: PeerQuestions? = null, answers: Map<String, String> = emptyMap(),
    ) {
        if (operating || direct == null || session == null || receiptScope == null) return
        val checking = type == "turn.status"
        if (receipt != null && !checking) return
        operating = true
        val id = if (checking) receipt ?: run { operating = false; return } else uuid()
        scope.launch {
            error = null
            status = null
            try {
                val frame = encodePeerCommand(type, session.id, id, text, turn, value = value,
                    approval = approval, decision = decision, questions = questions, answers = answers,
                    attachmentIds = if (type == "turn.start") attachmentDraft.map { it.id } else emptyList())
                if (!checking) {
                    withContext(Dispatchers.IO) { storage.savePending(receiptScope, id) }
                    if (type == "turn.start" && attachmentDraft.isNotEmpty()) submittedAttachments[id] = attachmentDraft.map { it.id }
                    receipt = id
                }
                if (direct !== peer || selected != session) throw RemoteFailure("会话已切换，请核对原操作。")
                val result = direct.sendCommandFrame(session.id, id, frame)
                when (result.status) {
                    "completed" -> {
                        withContext(Dispatchers.IO) { storage.clearPending(receiptScope) }
                        receipt = null
                        submittedAttachments.remove(id)?.let { sent ->
                            val remaining = attachments[receiptScope].orEmpty().filterNot { it.id in sent }
                            if (remaining.isEmpty()) attachments.remove(receiptScope) else attachments[receiptScope] = remaining
                        }
                        if (text != null && drafts[receiptScope]?.trim() == text) drafts.remove(receiptScope)
                        if (direct === peer) {
                            val next = direct.conversation(session.id)
                            taskNotifications.observe(session.id, conversation, next)
                            conversation = next
                        }
                    }
                    "rejected" -> {
                        withContext(Dispatchers.IO) { storage.clearPending(receiptScope) }
                        receipt = null
                        submittedAttachments.remove(id)
                        error = result.message ?: "远端拒绝操作。"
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

    fun createSession(launch: PeerLaunch?) {
        if (operating || direct == null || currentWorkspace == null) return
        val existing = pendingLaunch
        if (launch != null && (existing != null || !launch.valid || launch.toolKey !in launchTools)) return
        val operation = if (launch != null) PendingLaunch(uuid(), uuid()) else existing ?: return
        val scopeKey = "$address:${currentWorkspace.route}"
        operating = true
        scope.launch {
            error = null
            status = null
            try {
                val frame = encodePeerCommand(if (launch == null) "turn.status" else "session.create",
                    operation.sessionId, operation.commandId, launch = launch)
                if (launch != null) {
                    withContext(Dispatchers.IO) { storage.savePendingLaunch(scopeKey, operation) }
                    pendingLaunch = operation
                }
                if (direct !== peer || currentWorkspace != workspace) throw RemoteFailure("连接已切换，请核对创建结果。")
                val result = direct.sendCommandFrame(operation.sessionId, operation.commandId, frame, timeout = 60_000L)
                when (result.status) {
                    "completed", "rejected" -> {
                        withContext(Dispatchers.IO) { storage.clearPendingLaunch(scopeKey) }
                        pendingLaunch = null
                        if (result.status == "completed") {
                            launchDevice = null
                            expanded[currentWorkspace.deviceId] = true
                            status = "远端已确认创建会话。"
                            val available = direct.sessionCatalog()
                            inventory[currentWorkspace] = available.sessions
                            launchTools = available.launchTools
                            selected = available.sessions.firstOrNull { it.id.equals(operation.sessionId, ignoreCase = true) }
                            if (selected == null) status = "远端已确认创建；新会话尚未出现在列表中。"
                        } else error = result.message ?: "远端拒绝创建会话。"
                    }
                    else -> status = "创建结果未知；请核对原操作，不会自动重新创建。"
                }
            } catch (reason: Exception) {
                if (reason is CancellationException && reason !is TimeoutCancellationException) throw reason
                report(reason)
            } finally {
                operating = false
                if (launchDevice == null && selected == null) workspace = null
            }
        }
    }

    fun switchTarget(target: Workspace?) {
        pendingLaunch = null
        workspace = target
        error = null
        status = null
    }

    val goBack = {
        if (!operating) {
            selected = null
            workspaceTool = null
            launchDevice = null
            switchTarget(null)
            onTab(WorkbenchTab.Sessions)
        }
    }
    BackHandler(enabled = (workspaceTool == null || direct == null || !workspaceToolsAvailable) &&
        (session != null || workspaceTool != null || tab == WorkbenchTab.Settings),
        onBack = goBack)

    Surface(Modifier.fillMaxSize()) {
        Column(Modifier.safeDrawingPadding().imePadding()) {
            val tool = workspaceTool
            if (tool != null && direct != null && workspaceToolsAvailable) {
                val closeTool = {
                    workspaceTool = null
                    if (session == null) switchTarget(null)
                }
                Column(Modifier.fillMaxSize().padding(16.dp)) {
                    when (tool) {
                        WorkspaceTool.Git -> GitPanel(direct, session?.id, closeTool)
                        WorkspaceTool.Shortcuts -> ShortcutPanel(direct, closeTool)
                    }
                }
            } else {
            Column(
                Modifier.weight(1f).padding(
                    horizontal = if (session == null) 16.dp else 10.dp,
                    vertical = if (session == null) 10.dp else 4.dp,
                ),
                verticalArrangement = Arrangement.spacedBy(if (session == null) 8.dp else 4.dp),
            ) {
            if (session != null) {
                SessionHeader(
                    name = session.name,
                    detail = listOfNotNull(workspace?.device, when {
                        connecting -> "正在连接…"
                        direct == null -> "未连接"
                        syncProblem -> "消息同步中断，正在重试"
                        else -> "已连接"
                    }).joinToString(" · "),
                    canGoBack = !operating,
                    canOpenTools = workspaceToolsAvailable && direct != null && !operating,
                    hasTools = workspaceToolsAvailable,
                    hasSessionActions = session.mode == "acp",
                    canOpenSessionActions = conversation != null,
                    canReconnect = !connecting && (direct == null || syncProblem || error != null) && !operating,
                    goBack = goBack,
                    reconnect = { generation++ },
                    openTool = { workspaceTool = it },
                    openActions = { showActions = true },
                )
            } else {
                Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    if (tab == WorkbenchTab.Settings || tool != null) {
                        IconButton(onClick = goBack, modifier = Modifier.testTag("workbench-back")) {
                            Icon(Icons.AutoMirrored.Filled.ArrowBack, contentDescription = "返回工作台")
                        }
                    }
                    Text(when {
                        tab == WorkbenchTab.Settings -> "设置"
                        tool != null -> currentWorkspace?.name.orEmpty()
                        else -> "远程工作台"
                    }, Modifier.weight(1f), style = MaterialTheme.typography.headlineSmall,
                        maxLines = 1, overflow = TextOverflow.Ellipsis)
                    if (tab != WorkbenchTab.Settings && credential != null) {
                        TextButton(onClick = { generation++ }, enabled = !operating && !connecting) { Text("刷新") }
                    }
                    if (tab != WorkbenchTab.Settings && tool == null) {
                        IconButton(onClick = { onTab(WorkbenchTab.Settings) }, enabled = !operating,
                            modifier = Modifier.testTag("workbench-settings")) {
                            Icon(Icons.Default.Settings, contentDescription = "设置")
                        }
                    }
                }
            }
            if (tab == WorkbenchTab.Settings) {
                TextButton(onClick = {
                    if (!notificationsEnabled && Build.VERSION.SDK_INT >= 33) {
                        requestNotifications.launch(Manifest.permission.POST_NOTIFICATIONS)
                    } else {
                        notificationsEnabled = !notificationsEnabled
                        taskNotifications.enabled = notificationsEnabled
                    }
                }) { Text(if (notificationsEnabled) "关闭远端任务通知" else "开启远端任务通知") }
                Text("免费本地通知，只在 App 与当前会话保持连接时生效。", style = MaterialTheme.typography.bodySmall)
                settingsContent()
            } else {
            error?.let { Text(it, color = MaterialTheme.colorScheme.error) }
            status?.let { Text(it, color = MaterialTheme.colorScheme.primary) }
            if (connecting && authorization == null) LinearProgressIndicator(Modifier.fillMaxWidth())
            if (credential == null) {
                val info = authorization
                if (info != null) {
                    Text("配对码：${info.userCode} · 在浏览器确认同一个配对码")
                    Text(if (pairingBusy) "正在检查浏览器授权…" else "浏览器批准后请返回此页面。")
                    Button(onClick = {
                        try { context.startActivity(Intent(Intent.ACTION_VIEW, Uri.parse(info.verification.toString()))) }
                        catch (_: ActivityNotFoundException) { error = "没有可打开设备授权页的浏览器。" }
                    }) { Text("打开浏览器授权") }
                    OutlinedButton(onClick = {
                        if (pollingPairing) checkPairing.trySend(Unit) else pairAttempt++
                    }, enabled = !pairingBusy) { Text("已批准，立即检查") }
                } else if (pairingBusy) {
                    CircularProgressIndicator()
                } else if (started) {
                    Button(onClick = { pairAttempt++ }) { Text("发起设备配对") }
                }
            } else if (session != null) {
                if (session.mode == "pty") {
                    if (direct != null) key(session.id, direct) { RemoteTerminal(direct, session.id, Modifier.weight(1f)) }
                    else Text("连接远端后读取终端。")
                } else {
                ChatContent(conversation, history, direct != null, operating, timeline, Modifier.weight(1f),
                    onOlder = ::openHistory, onLatest = { history = null; timeline.requestScrollToItem(0) }, onAttention = { showActions = true },
                    onPreviewAttachment = { file ->
                        if (!operating && direct != null && currentWorkspace != null) {
                            operating = true
                            scope.launch {
                                try {
                                    error = null
                                    val bitmap = direct.attachmentThumbnail(currentWorkspace.workspaceId, session.id, file.id)
                                    if (direct === peer && session == selected) imagePreview = file.name to bitmap
                                } catch (reason: Exception) {
                                    if (reason is CancellationException && reason !is TimeoutCancellationException) throw reason
                                    report(reason)
                                } finally { operating = false }
                            }
                        }
                    })
                imagePreview?.let { (name, bitmap) ->
                    AlertDialog(onDismissRequest = { imagePreview = null }, title = { Text(name) },
                        text = { Image(bitmap.asImageBitmap(), contentDescription = name, modifier = Modifier.fillMaxWidth()) },
                        confirmButton = { TextButton(onClick = { imagePreview = null }) { Text("关闭") } })
                }
                ChatComposer(draft, { text ->
                    if (receiptScope != null) {
                        if (text.isEmpty()) drafts.remove(receiptScope) else {
                            if (receiptScope !in drafts && drafts.size >= 12) drafts.remove(drafts.keys.first())
                            drafts[receiptScope] = text
                        }
                    }
                }, conversation, direct != null, operating, receipt != null,
                    onSend = {
                        val turn = conversation?.turn
                        execute(if (turn == null) "turn.start" else "turn.steer", draft.trim(), turn)
                    },
                    onInterrupt = { conversation?.turn?.let { execute("turn.interrupt", turn = it) } },
                    onReceipt = { execute("turn.status") },
                    onTodo = if (conversation?.supportsTodo == true && attachmentDraft.isEmpty()) ({ execute("todo.add", draft.trim()) }) else null,
                    attachments = attachmentDraft, uploadProgress = uploadProgress,
                    onPickAttachment = if (workspaceToolsAvailable && direct != null && session.mode == "acp") ({
                        pickerTarget = receiptScope
                        picker.launch(arrayOf("image/png", "image/jpeg", "image/webp", "application/pdf", "text/plain", "text/markdown"))
                    }) else null,
                    onRemoveAttachment = { file ->
                        if (!operating && direct != null && currentWorkspace != null && receiptScope != null) {
                            operating = true
                            scope.launch {
                                try {
                                    error = null
                                    direct.deleteAttachment(currentWorkspace.workspaceId, session.id, file.id)
                                    val remaining = attachmentDraft.filterNot { it.id == file.id }
                                    if (remaining.isEmpty()) attachments.remove(receiptScope) else attachments[receiptScope] = remaining
                                } catch (reason: Exception) {
                                    if (reason is CancellationException && reason !is TimeoutCancellationException) throw reason
                                    report(reason)
                                } finally { operating = false }
                            }
                        }
                    })
                if (showActions) {
                    SessionActionsDialog(conversation, direct != null && !operating && receipt == null,
                        onDismiss = { showActions = false },
                        onRemove = { execute("todo.remove", value = it) },
                        onApproval = { approval, decision -> execute("approval.resolve", approval = approval, decision = decision) },
                        onAnswer = { request, answers -> execute("userInput.resolve", questions = request, answers = answers) },
                        error = error, status = status, canCheckReceipt = direct != null && !operating && receipt != null,
                        onReceipt = { execute("turn.status") })
                }
                }
            } else if (tool != null) {
                if (direct != null && !workspaceToolsAvailable) Text("远端不支持此工具。")
            } else {
                DeviceSessions(catalog, expanded, inventory, scanErrors, connecting || operating, error != null,
                    Modifier.weight(1f), workspaceList,
                    onToggle = { id ->
                        if (expanded[id] != true) {
                            for (route in catalog.filter { it.deviceId == id }) {
                                inventory.remove(route)
                                scanErrors.remove(route)
                            }
                        }
                        expanded[id] = expanded[id] != true
                    },
                    onSession = { route, entry -> switchTarget(route); selected = entry },
                    onCreate = { routes ->
                        launchDevice = routes.first().deviceId
                        switchTarget(routes.singleOrNull())
                    },
                    onTool = { route, action -> switchTarget(route); workspaceTool = action })
            }
            if (launchDevice != null && session == null) {
                LaunchSessionDialog(catalog.filter { it.deviceId == launchDevice }, currentWorkspace, launchTools, direct,
                    operating, pendingLaunch != null, error, status, onRoot = ::switchTarget,
                    onDismiss = goBack, onReconnect = { generation++ },
                    onReceipt = { createSession(null) }, onCreate = { createSession(it) })
            }
            }
            }
            }
        }
    }
}

@Composable
private fun SessionHeader(
    name: String,
    detail: String,
    canGoBack: Boolean,
    canOpenTools: Boolean,
    hasTools: Boolean,
    hasSessionActions: Boolean,
    canOpenSessionActions: Boolean,
    canReconnect: Boolean,
    goBack: () -> Unit,
    reconnect: () -> Unit,
    openTool: (WorkspaceTool) -> Unit,
    openActions: () -> Unit,
) {
    var menuOpen by remember { mutableStateOf(false) }
    Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
        IconButton(onClick = goBack, enabled = canGoBack) {
            Icon(Icons.AutoMirrored.Filled.ArrowBack, contentDescription = "返回")
        }
        Column(Modifier.weight(1f)) {
            Text(name, style = MaterialTheme.typography.titleMedium, maxLines = 1, overflow = TextOverflow.Ellipsis)
            Text(detail, style = MaterialTheme.typography.labelSmall, color = MaterialTheme.colorScheme.onSurfaceVariant,
                maxLines = 1, overflow = TextOverflow.Ellipsis)
        }
        if (hasTools || hasSessionActions || canReconnect) {
            Box {
                IconButton(onClick = { menuOpen = true }) {
                    Icon(Icons.Default.MoreVert, contentDescription = "更多操作")
                }
                DropdownMenu(expanded = menuOpen, onDismissRequest = { menuOpen = false }) {
                    if (hasTools) {
                        DropdownMenuItem(text = { Text("Git") }, enabled = canOpenTools,
                            onClick = { menuOpen = false; openTool(WorkspaceTool.Git) })
                        DropdownMenuItem(text = { Text("快捷任务") }, enabled = canOpenTools,
                            onClick = { menuOpen = false; openTool(WorkspaceTool.Shortcuts) })
                    }
                    if (hasSessionActions) {
                        DropdownMenuItem(text = { Text("会话操作") }, enabled = canOpenSessionActions,
                            onClick = { menuOpen = false; openActions() })
                    }
                    if (canReconnect) {
                        DropdownMenuItem(text = { Text("重新连接") },
                            onClick = { menuOpen = false; reconnect() })
                    }
                }
            }
        }
    }
}
