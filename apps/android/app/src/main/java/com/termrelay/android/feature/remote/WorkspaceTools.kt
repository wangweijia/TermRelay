package com.termrelay.android.feature.remote

import androidx.activity.compose.BackHandler
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import androidx.compose.material3.LinearProgressIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.unit.dp
import com.termrelay.android.core.network.RemoteFailure
import com.termrelay.android.core.peer.GitRequest
import com.termrelay.android.core.peer.PeerWorkbench
import com.termrelay.android.core.peer.git
import com.termrelay.android.core.peer.list
import com.termrelay.android.core.peer.optionalString
import com.termrelay.android.core.peer.shortcuts
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.TimeoutCancellationException
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import org.json.JSONObject

internal enum class WorkspaceTool { Git, Shortcuts }

private val conflictCodes = setOf("DD", "AU", "UD", "UA", "DU", "AA", "UU")

private fun toolError(reason: Exception, writes: Boolean): String = when {
    reason is RemoteFailure -> reason.message.orEmpty()
    writes -> "操作结果未知，请刷新核对；不会自动重发。"
    reason is TimeoutCancellationException -> "读取远端状态超时。"
    else -> "无法读取远端状态，请刷新重试。"
}

@Composable
internal fun GitPanel(peer: PeerWorkbench, sessionId: String?, onClose: () -> Unit) {
    var root by remember { mutableStateOf<String?>(null) }
    var snapshot by remember { mutableStateOf<JSONObject?>(null) }
    var diff by remember { mutableStateOf<String?>(null) }
    var commit by remember { mutableStateOf("") }
    var unknown by remember { mutableStateOf(false) }
    var busy by remember { mutableStateOf(false) }
    var error by remember { mutableStateOf<String?>(null) }
    val scope = rememberCoroutineScope()
    fun run(request: GitRequest) {
        if (busy) return
        busy = true
        scope.launch {
            try {
                error = null
                val response = peer.git(sessionId, request, root)
                root = response.optionalString("root") ?: root
                diff = response.optionalString("diff")
                response.optJSONObject("snapshot")?.let { snapshot = it; unknown = false }
                if (request.writes) {
                    if (request.body.has("commit")) commit = ""
                    if (response.isNull("snapshot")) {
                        unknown = true
                        snapshot = peer.git(sessionId, GitRequest.status(), root).getJSONObject("snapshot")
                        unknown = false
                    }
                }
            } catch (reason: Exception) {
                if (reason is CancellationException && reason !is TimeoutCancellationException) throw reason
                if (request.writes) unknown = true
                error = toolError(reason, request.writes)
            } finally { busy = false }
        }
    }
    LaunchedEffect(peer, sessionId) { run(GitRequest.status(fetch = true)) }
    val back = { if (!busy) { if (diff != null) diff = null else onClose() } }
    BackHandler(onBack = back)
    Column(Modifier.fillMaxSize(), verticalArrangement = Arrangement.spacedBy(8.dp)) {
        Row {
            TextButton(onClick = back, enabled = !busy) { Text(if (diff == null) "返回工作台" else "返回变更") }
            TextButton(onClick = { run(GitRequest.status(fetch = true)) }, enabled = !busy) { Text("刷新 / Fetch") }
        }
        Text("Git", style = MaterialTheme.typography.titleLarge)
        if (busy) LinearProgressIndicator(Modifier.fillMaxWidth())
        error?.let { Text(it, color = MaterialTheme.colorScheme.error) }
        val patch = diff
        if (patch != null) {
            LazyColumn(Modifier.weight(1f).fillMaxWidth()) {
                item { MonospaceOutput(patch.ifEmpty { "没有文本差异。" }) }
            }
        } else snapshot?.let { state ->
            val files = state.list("files")
            val conflicts = files.any { it.getString("code") in conflictCodes }
            val canWrite = !busy && !unknown && root != null
            val target = state.optJSONObject("target")
            val token = state.optionalString("commitToken")
            Text(listOfNotNull(state.optionalString("branch"), state.optionalString("upstream"),
                state.optionalString("ahead")?.let { "领先 $it" },
                state.optionalString("behind")?.let { "落后 $it" }).joinToString(" · "))
            Row {
                TextButton(onClick = { run(GitRequest.stageAll()) }, enabled = canWrite && !conflicts &&
                    (state.optBoolean("truncated") || files.any { !it.getString("code").endsWith('.') })) { Text("全部暂存") }
                if (target != null) {
                    TextButton(onClick = { run(GitRequest.pull(target)) }, enabled = canWrite && !conflicts) { Text("Pull") }
                    TextButton(onClick = { run(GitRequest.push(target)) }, enabled = canWrite && !conflicts) { Text("Push") }
                }
            }
            if (token != null && !conflicts) {
                OutlinedTextField(commit, { commit = it }, Modifier.fillMaxWidth(), label = { Text("提交信息") }, singleLine = true)
                Button(onClick = { run(GitRequest.commit(commit.trim(), token)) },
                    enabled = canWrite && commit.isNotBlank()) { Text("提交暂存内容") }
            }
            if (state.optBoolean("truncated")) Text("仅显示部分文件。")
            LazyColumn(Modifier.weight(1f).fillMaxWidth(), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                if (files.isEmpty()) item { Text("没有变更。") }
                items(files, key = { it.getString("path") }) { file ->
                    val path = file.getString("path")
                    val code = file.getString("code")
                    val staged = code != "??" && !code.startsWith('.')
                    val unstaged = code != "??" && !code.endsWith('.')
                    Text("$code  $path")
                    Row {
                        if (staged) {
                            TextButton(onClick = { run(GitRequest.diff(path, true)) }, enabled = !busy) { Text("暂存 Diff") }
                            TextButton(onClick = { run(GitRequest.unstage(path)) }, enabled = canWrite && code !in conflictCodes) { Text("取消暂存") }
                        }
                        if (unstaged) TextButton(onClick = { run(GitRequest.diff(path, false)) }, enabled = !busy) { Text("未暂存 Diff") }
                        if (unstaged || code == "??") TextButton(onClick = { run(GitRequest.stage(path)) },
                            enabled = canWrite && code !in conflictCodes) { Text("暂存") }
                    }
                }
            }
        }
    }
}

@Composable
internal fun ShortcutPanel(peer: PeerWorkbench, onClose: () -> Unit) {
    var shortcuts by remember { mutableStateOf<List<JSONObject>?>(null) }
    var chosen by remember { mutableStateOf<String?>(null) }
    var error by remember { mutableStateOf<String?>(null) }
    var busy by remember { mutableStateOf(false) }
    var confirm by remember { mutableStateOf<JSONObject?>(null) }
    val scope = rememberCoroutineScope()
    suspend fun refresh(action: String = "list", id: String? = chosen, revision: Int? = null,
                        run: String? = null, answer: String? = null) {
        if (busy) return
        busy = true
        try {
            shortcuts = peer.shortcuts(action, id, revision, run, answer)
            error = null
        } catch (reason: Exception) {
            if (reason is CancellationException && reason !is TimeoutCancellationException) throw reason
            error = toolError(reason, action != "list")
        } finally { busy = false }
    }
    LaunchedEffect(peer, chosen) {
        error = null
        while (true) {
            refresh()
            delay(2_000)
        }
    }
    val back = { if (!busy) { if (chosen != null) chosen = null else onClose() } }
    BackHandler(onBack = back)
    Column(Modifier.fillMaxSize(), verticalArrangement = Arrangement.spacedBy(8.dp)) {
        TextButton(onClick = back, enabled = !busy) { Text(if (chosen == null) "返回工作台" else "返回快捷任务") }
        Text("快捷任务", style = MaterialTheme.typography.titleLarge)
        if (busy && shortcuts == null) LinearProgressIndicator(Modifier.fillMaxWidth())
        error?.let { Text(it, color = MaterialTheme.colorScheme.error) }
        val active = shortcuts?.firstOrNull { it.getString("id") == chosen }
        if (active == null) {
            LazyColumn(Modifier.weight(1f).fillMaxWidth()) {
                if (shortcuts?.isEmpty() == true) item { Text("此工作区暂无快捷任务。") }
                items(shortcuts.orEmpty(), key = { it.getString("id") }) { shortcut ->
                    TextButton(onClick = { chosen = shortcut.getString("id") }, enabled = !busy) {
                        Text(shortcut.getString("name"))
                    }
                }
            }
        } else {
            val id = active.getString("id")
            val run = active.optJSONObject("latestRun")
            val running = run?.optString("status") == "running"
            Text(active.getString("name"), style = MaterialTheme.typography.titleMedium)
            Text(active.getString("description"))
            Button(enabled = !busy && !running && error == null, onClick = {
                if (active.getBoolean("requiresConfirmation")) confirm = active
                else scope.launch { refresh("run", id, active.getInt("revision")) }
            }) { Text("运行") }
            if (run != null) {
                Text(listOfNotNull(run.getString("status"), run.optionalString("exitCode")?.let { "退出码 $it" }).joinToString(" · "))
                if (running) {
                    TextButton(enabled = !busy, onClick = { scope.launch { refresh("stop", id, run = run.getString("id")) } }) { Text("停止") }
                    Row(Modifier.horizontalScroll(rememberScrollState())) {
                        for (answer in listOf("y", "n", "yes", "no")) TextButton(enabled = !busy, onClick = {
                            scope.launch { refresh("answer", id, run = run.getString("id"), answer = answer) }
                        }) { Text("发送 $answer") }
                    }
                }
                LazyColumn(Modifier.weight(1f).fillMaxWidth()) {
                    item { MonospaceOutput(run.getString("output").ifEmpty { "暂无输出" }) }
                }
            }
        }
    }
    confirm?.let { action ->
        AlertDialog(onDismissRequest = { confirm = null }, title = { Text("运行「${action.getString("name")}」？") },
            text = { Text("任务会在远端 Mac 上执行。") },
            confirmButton = { TextButton(enabled = !busy, onClick = {
                confirm = null
                scope.launch { refresh("run", action.getString("id"), action.getInt("revision")) }
            }) { Text("运行") } },
            dismissButton = { TextButton(onClick = { confirm = null }) { Text("取消") } })
    }
}

@Composable
private fun MonospaceOutput(text: String) {
    SelectionContainer {
        Text(text, Modifier.horizontalScroll(rememberScrollState()).padding(vertical = 8.dp), fontFamily = FontFamily.Monospace)
    }
}
