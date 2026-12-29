package com.termrelay.android.feature.remote

import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.LazyListState
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.List
import androidx.compose.material.icons.automirrored.filled.Send
import androidx.compose.material.icons.filled.Add
import androidx.compose.material.icons.filled.KeyboardArrowDown
import androidx.compose.material.icons.filled.Phone
import androidx.compose.material.icons.filled.Settings
import androidx.compose.material3.Card
import androidx.compose.material3.CardDefaults
import androidx.compose.material3.Badge
import androidx.compose.material3.BadgedBox
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.FilledIconButton
import androidx.compose.material3.FilledTonalIconButton
import androidx.compose.material3.IconButton
import androidx.compose.material3.FilledTonalButton
import androidx.compose.material3.FilterChip
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.NavigationBar
import androidx.compose.material3.NavigationBarItem
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.derivedStateOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.runtime.snapshotFlow
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.unit.dp
import com.termrelay.android.core.peer.ChatMessage
import com.termrelay.android.core.peer.PeerAttachment
import com.termrelay.android.core.peer.Conversation
import com.termrelay.android.core.peer.RemoteSession
import com.termrelay.android.core.peer.Workspace
import kotlinx.coroutines.launch

internal enum class WorkbenchTab { Sessions, Devices, Settings }

@Composable
internal fun WorkbenchNavigation(tab: WorkbenchTab, enabled: Boolean, onTab: (WorkbenchTab) -> Unit) {
    NavigationBar {
        NavigationBarItem(selected = tab == WorkbenchTab.Sessions, enabled = enabled, modifier = Modifier.testTag("workbench-sessions"),
            onClick = { onTab(WorkbenchTab.Sessions) },
            icon = { Icon(Icons.AutoMirrored.Filled.List, contentDescription = null) }, label = { Text("会话") })
        NavigationBarItem(selected = tab == WorkbenchTab.Devices, enabled = enabled, modifier = Modifier.testTag("workbench-devices"),
            onClick = { onTab(WorkbenchTab.Devices) },
            icon = { Icon(Icons.Default.Phone, contentDescription = null) }, label = { Text("设备") })
        NavigationBarItem(selected = tab == WorkbenchTab.Settings, enabled = enabled, modifier = Modifier.testTag("workbench-settings"),
            onClick = { onTab(WorkbenchTab.Settings) },
            icon = { Icon(Icons.Default.Settings, contentDescription = null) }, label = { Text("设置") })
    }
}

@Composable
internal fun WorkspaceDirectory(
    catalog: List<Workspace>, active: Workspace?, loading: Boolean, failed: Boolean,
    modifier: Modifier = Modifier, listState: LazyListState, onWorkspace: (Workspace) -> Unit,
) {
    LazyColumn(modifier, state = listState, contentPadding = PaddingValues(bottom = 12.dp),
        verticalArrangement = Arrangement.spacedBy(10.dp)) {
        item {
            Text("可用工作区", style = MaterialTheme.typography.titleMedium)
            Text("设备已授权。选择 Mac 工作区后建立直连。",
                style = MaterialTheme.typography.bodyMedium, color = MaterialTheme.colorScheme.onSurfaceVariant)
        }
        if (catalog.isEmpty() && !loading && !failed) item {
            WorkbenchNotice("未发现工作区", "确认远端 Mac 已联网并开启「跨网连接」。")
        }
        items(catalog, key = { it.route }) { workspace ->
            Card(onClick = { onWorkspace(workspace) }, enabled = !loading,
                colors = CardDefaults.cardColors(containerColor = MaterialTheme.colorScheme.surfaceContainer),
                modifier = Modifier.fillMaxWidth()) {
                Column(Modifier.padding(16.dp), verticalArrangement = Arrangement.spacedBy(4.dp)) {
                    Text(workspace.name, style = MaterialTheme.typography.titleMedium)
                    Text(workspace.device, style = MaterialTheme.typography.bodyMedium)
                    Text(if (workspace == active) "当前工作区" else "已发现 · 尚未建立直连",
                        style = MaterialTheme.typography.labelMedium, color = MaterialTheme.colorScheme.primary)
                }
            }
        }
    }
}

@Composable
internal fun SessionDirectory(
    workspace: Workspace, sessions: List<RemoteSession>, connected: Boolean, loading: Boolean, failed: Boolean,
    modifier: Modifier = Modifier, listState: LazyListState, onSession: (RemoteSession) -> Unit, onDevices: () -> Unit,
) {
    var query by rememberSaveable(workspace.route) { mutableStateOf("") }
    var runningOnly by rememberSaveable(workspace.route) { mutableStateOf(false) }
    val visible = remember(sessions, query, runningOnly) {
        sessions.filter {
            (!runningOnly || it.state == "running") &&
                (it.name.contains(query.trim(), ignoreCase = true) || it.tool.contains(query.trim(), ignoreCase = true))
        }.sortedByDescending { it.state == "running" }
    }
    LazyColumn(modifier, state = listState, contentPadding = PaddingValues(bottom = 12.dp),
        verticalArrangement = Arrangement.spacedBy(10.dp)) {
        item {
            Text(workspace.name, style = MaterialTheme.typography.titleLarge)
            Text("${workspace.device} · ${if (connected) "P2P 已连接" else "P2P 未连接"}",
                color = MaterialTheme.colorScheme.onSurfaceVariant)
            TextButton(onClick = onDevices) { Text("切换工作区") }
        }
        if (connected) {
            item {
                OutlinedTextField(query, { query = it }, Modifier.fillMaxWidth(),
                    label = { Text("搜索会话或工具") }, singleLine = true)
                FilterChip(runningOnly, { runningOnly = !runningOnly }, label = { Text("仅运行中") })
            }
            if (visible.isEmpty()) item {
                WorkbenchNotice(
                    if (sessions.isEmpty()) "没有打开的会话" else "未找到匹配会话",
                    if (sessions.isEmpty()) "先在远端 Mac 打开一个会话。" else "试试其他关键词或清除筛选。",
                )
            }
        } else if (!loading && !failed) {
            item { WorkbenchNotice("会话尚未同步", "连接远端后才会显示会话。") }
        }
        items(visible, key = { it.id }) { session ->
            Card(onClick = { onSession(session) }, enabled = connected && session.mode in setOf("acp", "pty"),
                colors = CardDefaults.cardColors(containerColor = MaterialTheme.colorScheme.surfaceContainer),
                modifier = Modifier.fillMaxWidth()) {
                Column(Modifier.padding(16.dp), verticalArrangement = Arrangement.spacedBy(4.dp)) {
                    Text(session.name, style = MaterialTheme.typography.titleMedium)
                    Text(listOfNotNull(session.tool.takeIf(String::isNotBlank),
                        if (session.mode == "pty") "终端" else if (session.state == "running") "运行中" else "ACP")
                        .joinToString(" · "), style = MaterialTheme.typography.labelMedium,
                        color = MaterialTheme.colorScheme.onSurfaceVariant)
                }
            }
        }
    }
}

@Composable
internal fun WorkbenchNotice(title: String, description: String) {
    Surface(Modifier.fillMaxWidth(), shape = MaterialTheme.shapes.medium, color = MaterialTheme.colorScheme.surfaceContainer) {
        Column(Modifier.padding(16.dp), verticalArrangement = Arrangement.spacedBy(4.dp)) {
            Text(title, style = MaterialTheme.typography.titleMedium)
            Text(description, style = MaterialTheme.typography.bodyMedium, color = MaterialTheme.colorScheme.onSurfaceVariant)
        }
    }
}

@Composable
internal fun ChatContent(
    latest: Conversation?, history: Conversation?, connected: Boolean, pageBusy: Boolean, timeline: LazyListState,
    modifier: Modifier = Modifier, onOlder: (String) -> Unit, onLatest: () -> Unit, onAttention: (() -> Unit)? = null,
    onPreviewAttachment: ((PeerAttachment) -> Unit)? = null,
) {
    val scope = rememberCoroutineScope()
    val page = history ?: latest
    val rows = remember(page?.messages) { page?.messages.orEmpty().asReversed() }
    val newest = latest?.messages?.lastOrNull()
    var hasNew by remember { mutableStateOf(false) }
    var followsLatest by remember { mutableStateOf(true) }
    val nearLatest by remember(timeline) {
        derivedStateOf { timeline.firstVisibleItemIndex == 0 && timeline.firstVisibleItemScrollOffset <= 24 }
    }
    LaunchedEffect(timeline) {
        snapshotFlow { timeline.isScrollInProgress }.collect { scrolling ->
            if (!scrolling) {
                followsLatest = nearLatest
                if (followsLatest) hasNew = false
            }
        }
    }
    LaunchedEffect(history, newest) {
        if (history == null) {
            if (followsLatest && !timeline.isScrollInProgress) {
                if (rows.isNotEmpty()) timeline.scrollToItem(0)
                hasNew = false
            } else if (newest != null) {
                hasNew = true
            }
        }
    }
    Column(modifier) {
        if (latest?.needsAttention == true) {
            if (onAttention == null) WorkbenchNotice("远端需要处理", "有审批或问题等待处理。")
            else FilledTonalButton(onClick = onAttention) { Text("处理审批或问答") }
        }
        if (page == null) {
            Box(Modifier.weight(1f).fillMaxWidth(), contentAlignment = Alignment.Center) {
                Text(if (connected) "正在读取对话…" else "连接远端后读取历史", color = MaterialTheme.colorScheme.onSurfaceVariant)
            }
        } else {
            Box(Modifier.weight(1f).fillMaxWidth()) {
                LazyColumn(Modifier.matchParentSize(), state = timeline, reverseLayout = true,
                    contentPadding = PaddingValues(vertical = 6.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                    itemsIndexed(rows, key = { _, message -> message.id }) { index, message ->
                        ChatRow(
                            message,
                            showAuthor = message.role == "assistant" && rows.getOrNull(index + 1)?.role != message.role,
                            previewEnabled = connected && !pageBusy,
                            onPreviewAttachment = onPreviewAttachment,
                        )
                    }
                    item(key = "history-heading") {
                        val cursor = page.olderCursor
                        if (cursor != null) {
                            TextButton(onClick = { onOlder(cursor) }, enabled = connected && !pageBusy,
                                modifier = Modifier.fillMaxWidth()) { Text(if (pageBusy) "正在读取…" else "查看更早消息") }
                        } else {
                            Text(when {
                                page.excerpt -> "远端仅提供近期消息节选"
                                rows.isEmpty() -> "暂无可显示的消息"
                                else -> "已到可读取记录的开头"
                            }, color = MaterialTheme.colorScheme.onSurfaceVariant, style = MaterialTheme.typography.labelMedium)
                        }
                    }
                }
                if (history != null || !nearLatest) {
                    FilledTonalIconButton(
                        onClick = {
                            if (history != null) onLatest() else scope.launch {
                                timeline.animateScrollToItem(0)
                                followsLatest = true
                                hasNew = false
                            }
                        },
                        modifier = Modifier.align(Alignment.BottomEnd).padding(6.dp).size(48.dp),
                    ) {
                        BadgedBox(badge = { if (hasNew) Badge() }) {
                            Icon(Icons.Default.KeyboardArrowDown, contentDescription = when {
                                hasNew -> "有新消息，返回最新消息"
                                history != null -> "返回最新消息"
                                else -> "跳到末尾"
                            })
                        }
                    }
                }
            }
        }
    }
}

@Composable
private fun ChatRow(
    message: ChatMessage, showAuthor: Boolean, previewEnabled: Boolean,
    onPreviewAttachment: ((PeerAttachment) -> Unit)?,
) {
    val user = message.role == "user"
    val detail = message.role == "detail"
    var expanded by rememberSaveable(message.id) { mutableStateOf(false) }
    Row(Modifier.fillMaxWidth(), horizontalArrangement = if (user) Arrangement.End else Arrangement.Start) {
        Column(if (user) Modifier.fillMaxWidth(.84f) else Modifier.fillMaxWidth(), verticalArrangement = Arrangement.spacedBy(4.dp)) {
            if (showAuthor) Text("远端助手", style = MaterialTheme.typography.labelSmall,
                color = MaterialTheme.colorScheme.onSurfaceVariant)
            Surface(shape = MaterialTheme.shapes.large,
                color = if (user) MaterialTheme.colorScheme.primaryContainer else MaterialTheme.colorScheme.surfaceContainer) {
                if (detail) {
                    Column(Modifier.fillMaxWidth()) {
                        TextButton(onClick = { expanded = !expanded }, enabled = message.text.isNotBlank(),
                            modifier = Modifier.fillMaxWidth()) { Text((if (expanded) "收起 · " else "展开 · ") + message.title) }
                        if (expanded) ChatText(message.text, Modifier.padding(12.dp))
                    }
                } else Column(Modifier.padding(horizontal = 12.dp, vertical = 8.dp)) {
                    if (message.text.isNotBlank()) ChatText(message.text)
                    for (attachment in message.attachments) {
                        if (onPreviewAttachment != null && attachment.mimeType.startsWith("image/")) {
                            TextButton(onClick = { onPreviewAttachment(attachment) }, enabled = previewEnabled) {
                                Text("预览 · ${attachment.name}")
                            }
                        } else Text("附件 · ${attachment.name}", style = MaterialTheme.typography.labelLarge)
                    }
                }
            }
        }
    }
}

@Composable
private fun ChatText(text: String, modifier: Modifier = Modifier) {
    val blocks = remember(text) { text.split("```") }
    SelectionContainer {
        Column(modifier, verticalArrangement = Arrangement.spacedBy(8.dp)) {
            blocks.forEachIndexed { index, block ->
                if (block.isNotBlank()) {
                    if (index % 2 == 1) {
                        val firstLine = block.substringBefore('\n').trim()
                        val hasLanguage = '\n' in block && firstLine.matches(Regex("[\\w+#.\\-]{1,24}"))
                        Surface(shape = MaterialTheme.shapes.small, color = MaterialTheme.colorScheme.surface) {
                            Text(if (hasLanguage) block.substringAfter('\n').trimEnd('\n') else block.trim('\n'),
                                Modifier.widthIn(max = 600.dp).horizontalScroll(rememberScrollState()).padding(10.dp),
                                fontFamily = FontFamily.Monospace, style = MaterialTheme.typography.bodyMedium)
                        }
                    } else Text(block.trim(), style = MaterialTheme.typography.bodyLarge)
                }
            }
        }
    }
}

@Composable
internal fun ChatComposer(
    draft: String, onDraft: (String) -> Unit, latest: Conversation?, connected: Boolean, busy: Boolean, hasReceipt: Boolean,
    onSend: () -> Unit, onInterrupt: () -> Unit, onReceipt: () -> Unit, onTodo: (() -> Unit)? = null,
    attachments: List<PeerAttachment> = emptyList(), uploadProgress: Int? = null,
    onPickAttachment: (() -> Unit)? = null, onRemoveAttachment: (PeerAttachment) -> Unit = {},
) {
    val running = latest?.turn != null
    val canSend = latest?.let { if (running) it.steering else it.ready } == true
    var actionsOpen by remember { mutableStateOf(false) }
    val canAct = connected && !busy && !hasReceipt
    Column(Modifier.fillMaxWidth(), verticalArrangement = Arrangement.spacedBy(4.dp)) {
        HorizontalDivider()
        if (!connected || hasReceipt || running || (latest != null && !canSend)) {
            Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.SpaceBetween) {
                Text(when {
                    !connected -> "已断开 · 草稿保留"
                    hasReceipt -> "上次操作待确认"
                    running -> "正在执行"
                    else -> "远端暂不可发送"
                }, style = MaterialTheme.typography.labelMedium)
                if (connected && !hasReceipt && running) {
                    TextButton(onClick = onInterrupt, enabled = !busy) { Text("中断任务") }
                }
                if (hasReceipt) {
                    TextButton(onClick = onReceipt, enabled = connected && !busy) { Text("核对上次操作") }
                }
            }
        }
        if (uploadProgress != null) Text("正在上传附件：$uploadProgress%")
        if (attachments.isNotEmpty()) {
            Row(Modifier.horizontalScroll(rememberScrollState())) {
                for (file in attachments) TextButton(onClick = { onRemoveAttachment(file) },
                    enabled = connected && !busy && !hasReceipt) { Text("${file.name} ×") }
            }
            if (running) Text("附件仅可随新任务发送。", style = MaterialTheme.typography.bodySmall)
        }
        if (connected && running && !canSend && !hasReceipt) {
            Text(if (onTodo == null) "当前工具不支持运行中回复。草稿会保留。" else "当前工具不支持运行中回复，可以加入待办。",
                style = MaterialTheme.typography.bodySmall)
        }
        Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(6.dp)) {
            if (onPickAttachment != null || onTodo != null) {
                Box {
                    IconButton(onClick = { actionsOpen = true }) {
                        Icon(Icons.Default.Add, contentDescription = "附件和待办")
                    }
                    DropdownMenu(expanded = actionsOpen, onDismissRequest = { actionsOpen = false }) {
                        if (onPickAttachment != null) {
                            DropdownMenuItem(text = { Text("添加附件") },
                                enabled = canAct && !running && latest != null && attachments.size < 8,
                                onClick = { actionsOpen = false; onPickAttachment() })
                        }
                        if (onTodo != null) {
                            DropdownMenuItem(text = { Text("加入待办") }, enabled = canAct && draft.isNotBlank(),
                                onClick = { actionsOpen = false; onTodo() })
                        }
                    }
                }
            }
            OutlinedTextField(draft, onDraft, Modifier.weight(1f),
                placeholder = { Text(if (running) "补充要求" else "输入消息") }, maxLines = 4)
            FilledIconButton(onClick = onSend, enabled = canAct && canSend &&
                (!running || attachments.isEmpty()) && (draft.isNotBlank() || attachments.isNotEmpty())) {
                Icon(Icons.AutoMirrored.Filled.Send, contentDescription = if (running) "回复当前任务" else "发送任务")
            }
        }
    }
}
