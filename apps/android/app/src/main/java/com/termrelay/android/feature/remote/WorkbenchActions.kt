package com.termrelay.android.feature.remote

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import androidx.compose.material3.FilterChip
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableStateMapOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.input.PasswordVisualTransformation
import androidx.compose.ui.text.input.VisualTransformation
import androidx.compose.ui.unit.dp
import androidx.compose.ui.Alignment
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.window.DialogProperties
import com.termrelay.android.core.peer.Conversation
import com.termrelay.android.core.peer.PeerApproval
import com.termrelay.android.core.peer.PeerLaunch
import com.termrelay.android.core.peer.PeerQuestions
import com.termrelay.android.core.peer.PeerWorkbench
import com.termrelay.android.core.peer.Workspace
import com.termrelay.android.core.peer.WorkspaceDirectoryPage
import com.termrelay.android.core.network.RemoteFailure
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.TimeoutCancellationException

@Composable
internal fun LaunchSessionDialog(
    roots: List<Workspace>, workspace: Workspace?, tools: List<String>, peer: PeerWorkbench?, busy: Boolean, pending: Boolean,
    error: String?, status: String?, onRoot: (Workspace?) -> Unit, onDismiss: () -> Unit, onReconnect: () -> Unit,
    onReceipt: () -> Unit, onCreate: (PeerLaunch) -> Unit,
) {
    var chosenTool by rememberSaveable { mutableStateOf("") }
    val tool = chosenTool.takeIf { it in tools } ?: tools.singleOrNull().orEmpty()
    var name by rememberSaveable { mutableStateOf("") }
    var directory by rememberSaveable(workspace?.route) { mutableStateOf("") }
    var folder by rememberSaveable(workspace?.route) { mutableStateOf("") }
    var retry by remember { mutableStateOf(0) }
    var page by remember(peer, directory, retry) { mutableStateOf<WorkspaceDirectoryPage?>(null) }
    var directoryError by remember(peer, directory, retry) { mutableStateOf<String?>(null) }
    LaunchedEffect(peer, directory, retry) {
        if (peer == null) return@LaunchedEffect
        try {
            page = peer.subdirectories(directory)
        } catch (failure: Exception) {
            if (failure is CancellationException && failure !is TimeoutCancellationException) throw failure
            directoryError = if (failure is RemoteFailure) failure.message else "无法读取目录，请重试。"
        }
    }

    val launch = PeerLaunch(tool, name.trim(), directory, folder.trim())
    val absolutePath = page?.absolutePath
    val relativeDestination = listOf(directory, launch.newFolder).filter { it.isNotEmpty() }.joinToString("/")
    val destination = when {
        absolutePath != null -> if (launch.newFolder.isEmpty()) absolutePath else "${absolutePath.trimEnd('/')}/${launch.newFolder}"
        page != null -> relativeDestination.ifEmpty { "工作区根目录" }
        else -> "尚未确认目录"
    }
    val directoryPicker: @Composable () -> Unit = {
        SessionDirectoryPicker(
            directory, page?.children,
            if (peer == null) "远端设备未连接。" else directoryError,
            select = { directory = it }, retry = { retry++ },
        )
    }
    val form: @Composable () -> Unit = {
        Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
            Text("选择工具", style = MaterialTheme.typography.titleSmall)
            tools.forEach { option ->
                FilterChip(selected = tool == option, onClick = { chosenTool = option }, label = { Text(option) })
            }
            OutlinedTextField(name, { name = it }, Modifier.fillMaxWidth(),
                label = { Text("显示名称（可选）") }, singleLine = true)
            OutlinedTextField(folder, { folder = it }, Modifier.fillMaxWidth(),
                label = { Text("新建文件夹（可选）") }, singleLine = true)
            if (tool.isNotEmpty() && !launch.valid) {
                Text("请检查会话名称或新文件夹名称。", color = MaterialTheme.colorScheme.error)
            }
        }
    }
    AlertDialog(
        onDismissRequest = { if (!busy) onDismiss() },
        modifier = Modifier.widthIn(max = 760.dp).fillMaxWidth(0.94f),
        properties = DialogProperties(usePlatformDefaultWidth = false),
        title = {
            Column {
                Text("新建远程窗口")
                Text(workspace?.device ?: roots.firstOrNull()?.device.orEmpty(), style = MaterialTheme.typography.bodyMedium)
            }
        },
        text = {
            Column(Modifier.fillMaxWidth().heightIn(max = 480.dp).verticalScroll(rememberScrollState()),
                verticalArrangement = Arrangement.spacedBy(12.dp)) {
                error?.let { Text(it, color = MaterialTheme.colorScheme.error) }
                status?.let { Text(it, color = MaterialTheme.colorScheme.primary) }
                if (workspace != null && !busy) {
                    Row(verticalAlignment = Alignment.CenterVertically) {
                        Text("起始目录：${workspace.name}", Modifier.weight(1f))
                        if (roots.any { it != workspace }) TextButton(onClick = { onRoot(null) }) { Text("更换") }
                    }
                }
                when {
                    busy -> Text(if (pending) "正在等待远端确认…" else "正在提交…")
                    roots.isEmpty() -> Text("设备暂时不可用，请刷新后重试。")
                    workspace == null -> {
                        Text("选择起始目录", style = MaterialTheme.typography.titleSmall)
                        roots.forEach { root ->
                            TextButton(onClick = { onRoot(root) }, modifier = Modifier.fillMaxWidth()) {
                                Text(root.name, Modifier.weight(1f))
                                Text("›")
                            }
                        }
                    }
                    pending -> if (status == null) Text("上次创建还未确认。请核对结果，不要重复创建。") else Unit
                    peer == null && error == null -> Text("正在连接远端 Mac…")
                    peer == null -> Unit
                    tools.isEmpty() -> Text("这台 Mac 没有提供可用于新建窗口的工具。请检查远端的工具设置。")
                    else -> BoxWithConstraints(Modifier.fillMaxWidth()) {
                        val wide = maxWidth >= 520.dp
                        Column(verticalArrangement = Arrangement.spacedBy(12.dp)) {
                            Column {
                                Text("启动目录", style = MaterialTheme.typography.titleSmall)
                                SelectionContainer { Text(destination, style = MaterialTheme.typography.bodyMedium) }
                                if (page != null && absolutePath == null) {
                                    Text("相对于工作区；远端未提供绝对路径。", style = MaterialTheme.typography.bodySmall)
                                }
                            }
                            if (wide) {
                                Row(horizontalArrangement = Arrangement.spacedBy(20.dp)) {
                                    Column(Modifier.weight(1f)) { directoryPicker() }
                                    Column(Modifier.weight(1f)) { form() }
                                }
                            } else {
                                directoryPicker()
                                HorizontalDivider()
                                form()
                            }
                        }
                    }
                }
            }
        },
        confirmButton = {
            when {
                busy -> Unit
                peer == null && error != null -> Button(onClick = onReconnect) { Text("重新连接") }
                pending -> Button(onClick = onReceipt, enabled = peer != null) { Text("核对结果") }
                peer != null && tools.isNotEmpty() -> Button(onClick = { onCreate(launch) },
                    enabled = launch.valid && tool in tools && page != null) { Text("在此创建窗口") }
            }
        },
        dismissButton = { TextButton(onClick = onDismiss, enabled = !busy) { Text(if (pending) "稍后核对" else "取消") } },
    )
}

@Composable
private fun SessionDirectoryPicker(
    path: String, directories: List<String>?, error: String?,
    select: (String) -> Unit, retry: () -> Unit,
) {
    Column(verticalArrangement = Arrangement.spacedBy(4.dp)) {
        Text("工作目录", style = MaterialTheme.typography.titleSmall)
        Text(path.ifEmpty { "工作区根目录" }, style = MaterialTheme.typography.bodyMedium)
        if (path.isNotEmpty()) {
            Row {
                TextButton(onClick = { select(path.substringBeforeLast('/', "")) }) { Text("↑ 上一级") }
                if ('/' in path) TextButton(onClick = { select("") }) { Text("回到根目录") }
            }
        }
        when {
            error != null -> {
                Text(error, color = MaterialTheme.colorScheme.error)
                TextButton(onClick = retry) { Text("重试") }
            }
            directories == null -> Text("正在读取目录…")
            directories.isEmpty() -> Text("当前目录没有可选子目录。")
            else -> key(path) {
                LazyColumn(Modifier.fillMaxWidth().heightIn(max = 180.dp)) {
                    items(directories, key = { it }) { child ->
                        TextButton(
                            onClick = { select(if (path.isEmpty()) child else "$path/$child") },
                            modifier = Modifier.fillMaxWidth(),
                        ) {
                            Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically,
                                horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                                Text(child, Modifier.weight(1f), maxLines = 2, overflow = TextOverflow.Ellipsis)
                                Text("›")
                            }
                        }
                    }
                }
            }
        }
    }
}

@Composable
internal fun SessionActionsDialog(
    snapshot: Conversation?, enabled: Boolean, onDismiss: () -> Unit,
    onRemove: (String) -> Unit, onApproval: (PeerApproval, String) -> Unit,
    onAnswer: (PeerQuestions, Map<String, String>) -> Unit,
    error: String? = null, status: String? = null, canCheckReceipt: Boolean = false, onReceipt: () -> Unit = {},
) {
    AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text("会话操作") },
        text = {
            Column(Modifier.heightIn(max = 460.dp).verticalScroll(rememberScrollState()),
                verticalArrangement = Arrangement.spacedBy(8.dp)) {
                error?.let { Text(it, color = MaterialTheme.colorScheme.error) }
                status?.let { Text(it, color = MaterialTheme.colorScheme.primary) }
                if (canCheckReceipt) TextButton(onClick = onReceipt) { Text("核对上次操作") }
                if (snapshot == null) Text("等待远端会话状态。")
                if (snapshot?.supportsTodo == true) {
                    Text("待办", style = MaterialTheme.typography.titleMedium)
                    snapshot.runningTodo?.let { Text("执行中：${it.text}") }
                    if (snapshot.todos.isEmpty()) Text("没有排队中的待办。")
                    snapshot.todos.forEach { item ->
                        Text(item.text)
                        TextButton(onClick = { onRemove(item.id) }, enabled = enabled) { Text("移除待办") }
                    }
                    HorizontalDivider()
                }
                snapshot?.approvals.orEmpty().forEach { approval ->
                    Text(approval.title, style = MaterialTheme.typography.titleMedium)
                    approval.detail?.let { Text(it) }
                    if (approval.allowOnce) Button(onClick = { onApproval(approval, "allowOnce") }, enabled = enabled) { Text("仅允许一次") }
                    if (approval.deny) TextButton(onClick = { onApproval(approval, "deny") }, enabled = enabled) { Text("拒绝") }
                    HorizontalDivider()
                }
                snapshot?.questions.orEmpty().forEach { request ->
                    key(request.id, request.turn) { QuestionFields(request, enabled, onAnswer) }
                    HorizontalDivider()
                }
                if (snapshot != null && snapshot.approvals.isEmpty() && snapshot.questions.isEmpty()) {
                    Text(if (snapshot.needsAttention) "该请求暂不能在手机处理，请在远端 Mac 查看。" else "当前没有待处理的审批或问答。")
                }
            }
        },
        confirmButton = { TextButton(onClick = onDismiss) { Text("完成") } },
    )
}

@Composable
private fun QuestionFields(request: PeerQuestions, enabled: Boolean, onAnswer: (PeerQuestions, Map<String, String>) -> Unit) {
    val answers = remember { mutableStateMapOf<String, String>() }
    request.questions.forEach { question ->
        Column(Modifier.fillMaxWidth().padding(vertical = 4.dp), verticalArrangement = Arrangement.spacedBy(4.dp)) {
            Text(question.title.ifBlank { "远端提问" }, style = MaterialTheme.typography.titleSmall)
            Text(question.prompt)
            question.options.forEach { option ->
                FilterChip(selected = answers[question.id] == option.label, onClick = { answers[question.id] = option.label },
                    enabled = enabled, label = { Text(option.label) })
                if (option.description.isNotBlank()) Text(option.description, style = MaterialTheme.typography.bodySmall)
            }
            if (question.allowsOther || question.options.isEmpty()) {
                OutlinedTextField(answers[question.id].orEmpty(), { answers[question.id] = it }, Modifier.fillMaxWidth(),
                    enabled = enabled, label = { Text(if (question.secret) "私密回答" else "输入回答") },
                    visualTransformation = if (question.secret) PasswordVisualTransformation() else VisualTransformation.None,
                    keyboardOptions = if (question.secret) KeyboardOptions(keyboardType = KeyboardType.Password) else KeyboardOptions.Default)
            }
        }
    }
    Button(onClick = { onAnswer(request, answers.toMap()) },
        enabled = enabled && request.questions.all { !answers[it.id].isNullOrBlank() }) { Text("提交回答") }
}
