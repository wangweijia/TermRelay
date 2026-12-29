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
import com.termrelay.android.core.network.RemoteFailure
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.TimeoutCancellationException

@Composable
internal fun LaunchSessionDialog(
    workspaceName: String, tools: List<String>, peer: PeerWorkbench?, enabled: Boolean,
    onDismiss: () -> Unit, onCreate: (PeerLaunch) -> Unit,
) {
    var tool by rememberSaveable { mutableStateOf(tools.singleOrNull().orEmpty()) }
    var name by rememberSaveable { mutableStateOf("") }
    var directory by rememberSaveable { mutableStateOf("") }
    var folder by rememberSaveable { mutableStateOf("") }
    var retry by remember { mutableStateOf(0) }
    var subdirectories by remember(peer, directory, retry) { mutableStateOf<List<String>?>(null) }
    var directoryError by remember(peer, directory, retry) { mutableStateOf<String?>(null) }
    LaunchedEffect(peer, directory, retry) {
        if (peer == null) return@LaunchedEffect
        try {
            subdirectories = peer.subdirectories(directory)
        } catch (failure: Exception) {
            if (failure is CancellationException && failure !is TimeoutCancellationException) throw failure
            directoryError = if (failure is RemoteFailure) failure.message else "无法读取目录，请重试。"
        }
    }

    val launch = PeerLaunch(tool, name.trim(), directory, folder.trim())
    val destination = listOf(workspaceName, directory, launch.newFolder).filter { it.isNotEmpty() }.joinToString(" / ")
    val directoryPicker: @Composable () -> Unit = {
        SessionDirectoryPicker(
            workspaceName, directory, subdirectories,
            if (peer == null) "远端设备未连接。" else directoryError,
            select = { directory = it }, retry = { retry++ },
        )
    }
    val form: @Composable () -> Unit = {
        Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
            Text("启动目录", style = MaterialTheme.typography.titleSmall)
            Text(destination, style = MaterialTheme.typography.bodyMedium)
            Text("选择工具", style = MaterialTheme.typography.titleSmall)
            tools.forEach { option ->
                FilterChip(selected = tool == option, onClick = { tool = option }, label = { Text(option) })
            }
            OutlinedTextField(name, { name = it }, Modifier.fillMaxWidth(), label = { Text("显示名称（可选）") }, singleLine = true)
            OutlinedTextField(folder, { folder = it }, Modifier.fillMaxWidth(),
                label = { Text("新建文件夹（可选）") }, singleLine = true)
            if (tool.isNotEmpty() && !launch.valid) {
                Text("请检查会话名称或新文件夹名称。", color = MaterialTheme.colorScheme.error)
            }
        }
    }
    AlertDialog(
        onDismissRequest = onDismiss,
        modifier = Modifier.widthIn(max = 760.dp).fillMaxWidth(0.94f),
        properties = DialogProperties(usePlatformDefaultWidth = false),
        title = { Text("新建会话") },
        text = {
            BoxWithConstraints(Modifier.fillMaxWidth().heightIn(max = 480.dp).verticalScroll(rememberScrollState())) {
                if (maxWidth >= 520.dp) {
                    Row(horizontalArrangement = Arrangement.spacedBy(20.dp)) {
                        Column(Modifier.weight(1f)) { directoryPicker() }
                        Column(Modifier.weight(1f)) { form() }
                    }
                } else {
                    Column(verticalArrangement = Arrangement.spacedBy(12.dp)) {
                        directoryPicker()
                        HorizontalDivider()
                        form()
                    }
                }
            }
        },
        confirmButton = {
            Button(onClick = { onCreate(launch) }, enabled = enabled && peer != null && launch.valid && tool in tools
                && (directory.isEmpty() || subdirectories != null)) { Text("在此创建会话") }
        },
        dismissButton = { TextButton(onClick = onDismiss) { Text("取消") } },
    )
}

@Composable
private fun SessionDirectoryPicker(
    workspaceName: String, path: String, directories: List<String>?, error: String?,
    select: (String) -> Unit, retry: () -> Unit,
) {
    Column(verticalArrangement = Arrangement.spacedBy(4.dp)) {
        Text("工作目录", style = MaterialTheme.typography.titleSmall)
        Text(if (path.isEmpty()) workspaceName else "$workspaceName / $path", style = MaterialTheme.typography.bodyMedium)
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
