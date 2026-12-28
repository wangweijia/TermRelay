package com.termrelay.android.feature.remote

import androidx.compose.foundation.layout.Arrangement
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
import com.termrelay.android.core.peer.Conversation
import com.termrelay.android.core.peer.PeerApproval
import com.termrelay.android.core.peer.PeerLaunch
import com.termrelay.android.core.peer.PeerQuestions

@Composable
internal fun LaunchSessionDialog(
    tools: List<String>, enabled: Boolean, onDismiss: () -> Unit, onCreate: (PeerLaunch) -> Unit,
) {
    var tool by rememberSaveable { mutableStateOf(tools.singleOrNull().orEmpty()) }
    var name by rememberSaveable { mutableStateOf("") }
    var directory by rememberSaveable { mutableStateOf("") }
    var folder by rememberSaveable { mutableStateOf("") }
    val launch = PeerLaunch(tool, name.trim(), directory.trim(), folder.trim())
    AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text("新建 ACP 会话") },
        text = {
            Column(Modifier.heightIn(max = 440.dp).verticalScroll(rememberScrollState()),
                verticalArrangement = Arrangement.spacedBy(8.dp)) {
                Text("会话在当前 Mac 工作区运行，手机只负责控制。")
                Text("选择工具", style = MaterialTheme.typography.titleSmall)
                tools.forEach { option ->
                    FilterChip(selected = tool == option, onClick = { tool = option }, label = { Text(option) })
                }
                OutlinedTextField(name, { name = it }, Modifier.fillMaxWidth(), label = { Text("显示名称（可选）") }, singleLine = true)
                OutlinedTextField(directory, { directory = it }, Modifier.fillMaxWidth(), label = { Text("已有相对子目录（可选）") },
                    supportingText = { Text("留空使用工作区根目录，不接受绝对路径或 ..") }, singleLine = true)
                OutlinedTextField(folder, { folder = it }, Modifier.fillMaxWidth(),
                    label = { Text("在所选目录下新建文件夹（可选）") }, singleLine = true)
                if (tool.isNotEmpty() && !launch.valid) {
                    Text("请检查名称长度和相对目录格式。", color = MaterialTheme.colorScheme.error)
                }
            }
        },
        confirmButton = { Button(onClick = { onCreate(launch) }, enabled = enabled && launch.valid && tool in tools) { Text("创建会话") } },
        dismissButton = { TextButton(onClick = onDismiss) { Text("取消") } },
    )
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
