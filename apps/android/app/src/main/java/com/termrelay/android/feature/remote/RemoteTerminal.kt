package com.termrelay.android.feature.remote

import android.annotation.SuppressLint
import android.util.Base64
import android.webkit.JavascriptInterface
import android.webkit.WebResourceRequest
import android.webkit.WebView
import android.webkit.WebViewClient
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.rememberScrollState
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.viewinterop.AndroidView
import com.termrelay.android.core.network.RemoteFailure
import com.termrelay.android.core.peer.PeerWorkbench
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.TimeoutCancellationException
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.delay
import kotlinx.coroutines.withTimeout
import org.json.JSONObject

@SuppressLint("SetJavaScriptEnabled")
internal fun WebView.loadBundledTerminal(bridge: TerminalBridge) {
    settings.apply {
        javaScriptEnabled = true
        allowFileAccess = false
        allowContentAccess = false
        blockNetworkLoads = true
    }
    webViewClient = object : WebViewClient() {
        override fun shouldOverrideUrlLoading(view: WebView, request: WebResourceRequest) = true
    }
    addJavascriptInterface(bridge, "TermRelayTerminal")
    loadUrl("file:///android_asset/terminal/index.html")
}

internal class TerminalBridge(
    private val didReady: () -> Unit,
    private val didWrite: () -> Unit,
    private val sendText: (String) -> Unit = {},
    private val sendBinary: (String) -> Unit = {},
    private val didResize: (Int, Int) -> Unit = { _, _ -> },
) {
    @JavascriptInterface fun ready() = didReady()
    @JavascriptInterface fun written() = didWrite()
    @JavascriptInterface fun input(text: String) = sendText(text)
    @JavascriptInterface fun binary(encoded: String) = sendBinary(encoded)
    @JavascriptInterface fun resize(columns: Int, rows: Int) = didResize(columns, rows)
}

@Composable
internal fun RemoteTerminal(peer: PeerWorkbench, sessionId: String, modifier: Modifier = Modifier) {
    val finished = remember { Channel<Unit>(Channel.CONFLATED) }
    var view by remember { mutableStateOf<WebView?>(null) }
    var ready by remember { mutableStateOf(false) }
    var terminalState by remember { mutableStateOf<String?>(null) }
    var error by remember { mutableStateOf<String?>(null) }
    var ctrl by remember { mutableStateOf(false) }
    val running = terminalState == "running"
    fun input(bytes: ByteArray) {
        if (terminalState != "running" || bytes.isEmpty()) return
        if (bytes.size > 24 * 1024) {
            error = "终端一次最多发送 24 KiB，请分段粘贴。"
            return
        }
        try { peer.terminalInput(sessionId, bytes) }
        catch (reason: RemoteFailure) { error = reason.message }
    }

    LaunchedEffect(peer, sessionId, view, ready) {
        val terminal = view ?: return@LaunchedEffect
        if (!ready) return@LaunchedEffect
        var offset: Long? = null
        try {
            while (true) {
                val page = peer.terminal(sessionId, offset)
                val encoded = page.getString("data")
                val bytes = Base64.decode(encoded, Base64.NO_WRAP)
                val start = page.getLong("start")
                val next = page.getLong("next")
                val reset = page.getBoolean("reset")
                if (start < 0 || next < start || next - start != bytes.size.toLong() ||
                    bytes.size > 24 * 1024 || (!reset && start != offset)) {
                    throw RemoteFailure("终端输出偏移不正确，请重新打开会话。")
                }
                terminalState = page.getString("state")
                if (reset || bytes.isNotEmpty()) {
                    terminal.evaluateJavascript("writeTerminalPage(${JSONObject.quote(encoded)},$reset)", null)
                    withTimeout(5_000) { finished.receive() }
                }
                offset = next
                if (bytes.isEmpty() && terminalState in setOf("failed", "finished")) return@LaunchedEffect
                if (bytes.size < 24 * 1024) delay(180)
            }
        } catch (reason: Exception) {
            if (reason is CancellationException && reason !is TimeoutCancellationException) throw reason
            terminalState = null
            error = if (reason is RemoteFailure) reason.message else "无法读取终端，请重新打开会话。"
        }
    }

    Column(modifier) {
        Text(error ?: terminalState?.let { "终端 · $it" } ?: "正在打开终端…",
            color = if (error == null) MaterialTheme.colorScheme.onSurfaceVariant else MaterialTheme.colorScheme.error)
        AndroidView(
            modifier = Modifier.weight(1f).fillMaxWidth(),
            factory = { context ->
                WebView(context).also { web ->
                    view = web
                    web.loadBundledTerminal(TerminalBridge(
                        didReady = { web.post { if (view === web) ready = true } },
                        didWrite = { finished.trySend(Unit) },
                        sendText = { text ->
                            web.post {
                                if (view === web) {
                                    val key = text.singleOrNull()?.uppercaseChar()
                                    val bytes = if (ctrl && key != null && key in '@'..'_')
                                        byteArrayOf((key.code and 31).toByte()) else text.toByteArray()
                                    ctrl = false
                                    input(bytes)
                                }
                            }
                        },
                        sendBinary = { encoded ->
                            if (encoded.length <= 32 * 1024) web.post {
                                if (view === web) input(Base64.decode(encoded, Base64.NO_WRAP))
                            }
                        },
                        didResize = { columns, rows ->
                            web.post {
                                if (view === web && columns in 2..400 && rows in 2..240) {
                                    try { peer.terminalInput(sessionId, columns = columns, rows = rows) }
                                    catch (reason: RemoteFailure) { error = reason.message }
                                }
                            }
                        },
                    ))
                }
            },
            onRelease = { web ->
                ready = false
                view = null
                web.removeJavascriptInterface("TermRelayTerminal")
                web.destroy()
            },
        )
        Row(Modifier.horizontalScroll(rememberScrollState())) {
            TextButton(onClick = { ctrl = !ctrl }, enabled = running) { Text(if (ctrl) "Ctrl ✓" else "Ctrl") }
            for ((label, sequence) in listOf("Esc" to "\u001b", "Tab" to "\t", "↑" to "\u001b[A", "↓" to "\u001b[B",
                "←" to "\u001b[D", "→" to "\u001b[C", "Ctrl-C" to "\u0003")) {
                TextButton(onClick = { input(sequence.toByteArray()) }, enabled = running) { Text(label) }
            }
        }
    }
}
