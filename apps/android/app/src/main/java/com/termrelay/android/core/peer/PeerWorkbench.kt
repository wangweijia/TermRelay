package com.termrelay.android.core.peer

import android.content.Context
import android.util.Base64
import android.util.Log
import com.termrelay.android.BuildConfig
import com.google.crypto.tink.subtle.Ed25519Verify
import com.termrelay.android.core.network.RemoteFailure
import com.termrelay.android.core.network.SignalConnection
import com.termrelay.android.core.network.json
import com.termrelay.android.core.network.uuid
import com.termrelay.android.core.storage.PeerIdentity
import com.termrelay.android.core.storage.decode
import java.nio.ByteBuffer
import kotlin.coroutines.resume
import kotlin.coroutines.resumeWithException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.withTimeout
import kotlinx.coroutines.withTimeoutOrNull
import kotlinx.coroutines.withContext
import org.json.JSONObject
import org.webrtc.DataChannel
import org.webrtc.IceCandidate
import org.webrtc.MediaConstraints
import org.webrtc.MediaStream
import org.webrtc.PeerConnection
import org.webrtc.PeerConnectionFactory
import org.webrtc.RTCStatsReport
import org.webrtc.RtpReceiver
import org.webrtc.SdpObserver
import org.webrtc.SessionDescription

internal data class Workspace(val route: String, val name: String, val device: String, val key: String,
    val workspaceId: String = "", val deviceId: String = "")
internal data class WorkspaceDirectoryPage(val children: List<String>, val absolutePath: String?)
internal data class RemoteSession(val id: String, val name: String, val mode: String, val tool: String = "", val state: String = "")
internal data class SessionCatalog(val sessions: List<RemoteSession>, val launchTools: List<String>, val toolsAvailable: Boolean)
internal data class ChatMessage(val id: String, val role: String, val text: String, val title: String = "",
    val attachments: List<PeerAttachment> = emptyList())
internal data class PeerApproval(val id: String, val turn: String, val title: String, val detail: String?, val allowOnce: Boolean, val deny: Boolean)
internal data class PeerChoice(val label: String, val description: String)
internal data class PeerQuestion(val id: String, val title: String, val prompt: String, val options: List<PeerChoice>, val allowsOther: Boolean, val secret: Boolean)
internal data class PeerQuestions(val id: String, val turn: String, val questions: List<PeerQuestion>)
internal data class PeerTodo(val id: String, val text: String)
internal data class PeerLaunch(val toolKey: String, val name: String, val subdirectory: String, val newFolder: String) {
    val valid: Boolean get() = toolKey.isNotBlank() && name.length <= 128 &&
        (subdirectory.isEmpty() || validRelativeDirectory(subdirectory)) &&
        (newFolder.isEmpty() || newFolder.length <= 255 && '/' !in newFolder && validRelativeDirectory(newFolder))
}

private fun validRelativeDirectory(path: String): Boolean =
    path.length <= 1_024 && path.split('/').all { it.isNotBlank() && it != "." && it != ".." } &&
        path.none { it == '\\' || it.isISOControl() }

internal data class PeerReceipt(val status: String, val message: String?)
internal data class Conversation(
    val ready: Boolean,
    val turn: String?,
    val steering: Boolean,
    val messages: List<ChatMessage>,
    val olderCursor: String?,
    val readingHistory: Boolean,
    val excerpt: Boolean,
    val needsAttention: Boolean,
    val approvals: List<PeerApproval> = emptyList(),
    val questions: List<PeerQuestions> = emptyList(),
    val todos: List<PeerTodo> = emptyList(),
    val runningTodo: PeerTodo? = null,
    val supportsTodo: Boolean = false,
)

internal const val CONVERSATION_PAGE_SIZE = 20

internal fun JSONObject.list(key: String) = getJSONArray(key).let { entries ->
    List(entries.length()) { entries.getJSONObject(it) }
}

internal fun workspaces(snapshot: JSONObject, identity: PeerIdentity): List<Workspace> =
    snapshot.list("grants").mapNotNull { item ->
        val controller = item.getJSONObject("controller")
        val host = item.getJSONObject("host")
        if (controller.optString("id") != identity.id || controller.optString("publicKey") != identity.publicKey) null
        else Workspace(item.getString("id"), item.getString("workspaceName"), host.getString("name"),
            host.getString("publicKey"), item.getString("workspaceId"), host.getString("id"))
    }.also { routes ->
        if (BuildConfig.DEBUG) {
            val received = snapshot.list("grants").distinctBy { it.getJSONObject("host").getString("id") }.size
            Log.d("TermRelayPeer", "discovery hosts=$received matched=${routes.distinctBy { it.deviceId }.size} routes=${routes.size}")
        }
    }

internal class PeerWorkbench(context: Context) : AutoCloseable {
    private val factory = createFactory(context)
    private val gathered = CompletableDeferred<Boolean>()
    private val firstCandidate = CompletableDeferred<Unit>()
    private val mappedCandidate = CompletableDeferred<Unit>()
    private val opened = CompletableDeferred<Unit>()
    private val inbox = Channel<String>(8)
    // All request types consume the same inbox, so only one can await a reply at a time.
    private val requests = Mutex()
    private val peer = factory.createPeerConnection(
        PeerConnection.RTCConfiguration(listOf(PeerConnection.IceServer.builder("stun:stun.cloudflare.com:3478").createIceServer())),
        object : PeerConnection.Observer {
            override fun onIceGatheringChange(state: PeerConnection.IceGatheringState) {
                if (state == PeerConnection.IceGatheringState.COMPLETE) gathered.complete(firstCandidate.isCompleted)
            }
            override fun onSignalingChange(state: PeerConnection.SignalingState) {}
            override fun onIceConnectionChange(state: PeerConnection.IceConnectionState) {
                if (BuildConfig.DEBUG) Log.d("TermRelayPeer", "ICE state=$state")
                if (state == PeerConnection.IceConnectionState.FAILED || state == PeerConnection.IceConnectionState.CLOSED) {
                    val failure = RemoteFailure("P2P 直连失败。请检查两台设备之间的网络连通性。")
                    opened.completeExceptionally(failure)
                    inbox.close(failure)
                }
            }
            override fun onIceConnectionReceivingChange(receiving: Boolean) {}
            override fun onIceCandidate(candidate: IceCandidate) {
                firstCandidate.complete(Unit)
                if (" typ srflx " in candidate.sdp || candidate.sdp.endsWith(" typ srflx")) {
                    mappedCandidate.complete(Unit)
                }
            }
            override fun onIceCandidatesRemoved(candidates: Array<IceCandidate>) {}
            override fun onAddStream(stream: MediaStream) {}
            override fun onRemoveStream(stream: MediaStream) {}
            override fun onDataChannel(channel: DataChannel) { channel.close() }
            override fun onRenegotiationNeeded() {}
            override fun onAddTrack(receiver: RtpReceiver, streams: Array<MediaStream>) {}
        },
    ) ?: run {
        factory.dispose()
        throw RemoteFailure("Could not initialize WebRTC.")
    }
    private val data = peer.createDataChannel("termrelay-peer-v1", DataChannel.Init())

    init {
        data.registerObserver(object : DataChannel.Observer {
            override fun onBufferedAmountChange(previousAmount: Long) {}
            override fun onStateChange() {
                when (data.state()) {
                    DataChannel.State.OPEN -> opened.complete(Unit)
                    DataChannel.State.CLOSED -> inbox.close(RemoteFailure("P2P channel closed."))
                    else -> Unit
                }
            }
            override fun onMessage(buffer: DataChannel.Buffer) {
                if (buffer.binary || buffer.data.remaining() > 64 * 1024) {
                    inbox.close(RemoteFailure("Invalid P2P frame."))
                    return
                }
                val bytes = ByteArray(buffer.data.remaining()).also { buffer.data.get(it) }
                if (inbox.trySend(bytes.toString(Charsets.UTF_8)).isFailure) inbox.close(RemoteFailure("P2P inbox exceeded limit."))
            }
        })
    }

    suspend fun connect(signal: SignalConnection, identity: PeerIdentity, workspace: Workspace) =
        connect(identity, workspace, signal::exchange)

    suspend fun connect(identity: PeerIdentity, workspace: Workspace, exchange: suspend (JSONObject) -> JSONObject) {
        val id = uuid()
        val offer = suspendCancellableCoroutine<SessionDescription> { continuation ->
            peer.createOffer(object : DescriptionObserver() {
                override fun onCreateSuccess(description: SessionDescription) = continuation.resume(description)
                override fun onCreateFailure(error: String) = continuation.resumeWithException(RemoteFailure("Could not create P2P offer."))
            }, MediaConstraints())
        }
        val gatheredWithCandidate = connectStage("收集本机网络地址") {
            setDescription(offer, local = true)
            gathered.await()
        }
        if (!gatheredWithCandidate) {
            if (BuildConfig.DEBUG) Log.d("TermRelayPeer", "initial gathering completed without a local candidate")
            // Android can report COMPLETE before its first network arrives. Give late STUN candidates a chance too.
            if (withTimeoutOrNull(8_000) { firstCandidate.await() } != null) {
                withTimeoutOrNull(6_000) { mappedCandidate.await() }
            }
        }
        val sdp = peer.localDescription.description
        logCandidates("offer", sdp)
        if (!sdp.hasIceCandidates()) throw RemoteFailure("Android 未收集到可用于 P2P 的本机网络地址，尚未向远端发起直连。")
        if (sdp.toByteArray().size > 32_768) throw RemoteFailure("P2P offer exceeds limit.")
        val issuedAt = System.currentTimeMillis()
        val answer = connectStage("等待远端响应") {
            exchange(json("grantId" to workspace.route, "connectionId" to id, "kind" to "offer",
                "issuedAt" to issuedAt, "sdp" to sdp, "signature" to identity.sign(signatureBytes(workspace.route, id, "offer", issuedAt, sdp))))
        }
        val time = answer.getLong("issuedAt")
        val remote = answer.getString("sdp")
        val age = System.currentTimeMillis() - time
        if (answer.optString("grantId") != workspace.route || answer.optString("connectionId") != id ||
            answer.optString("kind") != "answer" || age !in -60_000..60_000 || remote.toByteArray().size > 32_768) {
            throw RemoteFailure("P2P reply does not match the requested connection.")
        }
        Ed25519Verify(decode(workspace.key)).verify(decode(answer.getString("signature")),
            signatureBytes(workspace.route, id, "answer", time, remote))
        logCandidates("verified answer", remote)
        try {
            connectStage("建立设备直连") {
                setDescription(SessionDescription(SessionDescription.Type.ANSWER, remote), local = false)
                opened.await()
                send("ping:$id")
                if (inbox.receive() != "pong:$id") throw RemoteFailure("P2P handshake could not be verified.")
            }
        } catch (reason: RemoteFailure) {
            if (BuildConfig.DEBUG) logIceStats()
            throw reason
        }
    }

    private fun String.hasIceCandidates() = lineSequence().any { it.startsWith("a=candidate:") }

    private fun logCandidates(stage: String, sdp: String) {
        if (!BuildConfig.DEBUG) return
        val counts = sdp.lineSequence().filter { it.startsWith("a=candidate:") }.map { line ->
            val fields = line.trimEnd().split(' ')
            val protocol = fields.getOrNull(2)?.lowercase()?.takeIf { it == "udp" || it == "tcp" } ?: "other"
            val type = fields.getOrNull(7)?.takeIf { it in setOf("host", "srflx", "prflx", "relay") } ?: "other"
            val address = fields.getOrNull(4).orEmpty()
            val family = when {
                address.endsWith(".local", ignoreCase = true) -> "mdns"
                ':' in address -> "ipv6"
                '.' in address -> "ipv4"
                else -> "other"
            }
            "$type/$protocol/$family"
        }.groupingBy { it }.eachCount()
        Log.d("TermRelayPeer", "$stage candidate counts=$counts")
    }

    private suspend fun logIceStats() {
        val report = withTimeoutOrNull(1_000) {
            suspendCancellableCoroutine<RTCStatsReport> { continuation ->
                peer.getStats { continuation.resume(it) }
            }
        } ?: return
        val pairs = report.statsMap.values.filter { it.type == "candidate-pair" }
        fun total(field: String) = pairs.sumOf { (it.members[field] as? Number)?.toLong() ?: 0L }
        val succeeded = pairs.count { it.members["state"] == "succeeded" }
        Log.d("TermRelayPeer", "ICE pairs=${pairs.size}, succeeded=$succeeded, " +
            "requestsSent=${total("requestsSent")}, responsesReceived=${total("responsesReceived")}, " +
            "requestsReceived=${total("requestsReceived")}")
    }

    private suspend fun <T : Any> connectStage(stage: String, block: suspend () -> T): T =
        withTimeoutOrNull(20_000) { block() }
            ?: throw RemoteFailure("P2P：${stage}超时。请检查两台设备网络后重试。")

    suspend fun sessions(): List<RemoteSession> = sessionCatalog().sessions

    suspend fun sessionCatalog(): SessionCatalog {
        val result = read("sessions.list") { put("supportsTerminal", true) }
        val sessions = result.list("sessions").map {
            RemoteSession(it.getString("id"), it.getString("name"), it.optString("runtimeMode"), it.optString("toolKey"), it.optString("state"))
        }
        val tools = result.optJSONObject("workspaceFeatures")?.optJSONArray("launchTools")
        val toolKeys = if (tools == null) emptyList() else List(tools.length(), tools::getString)
        return SessionCatalog(sessions, toolKeys.distinct(),
            result.optJSONObject("workspaceFeatures") != null)
    }

    suspend fun conversation(id: String, before: String? = null): Conversation = withContext(Dispatchers.Default) {
        val snapshot = read("session.read", id) {
            put("supportsTimeline", true)
            if (before != null) put("beforeItemID", before)
        }.getJSONObject("conversation")
        decodeConversation(id, snapshot)
    }

    suspend fun subdirectories(path: String): WorkspaceDirectoryPage {
        val result = workspaceCall("workspace.directories") {
            if (path.isNotEmpty()) put("subdirectory", path)
        }
        val children = result.getJSONArray("subdirectories")
        val absolutePath = result.optString("directoryPath").takeIf { it.startsWith('/') }
        return WorkspaceDirectoryPage(List(children.length(), children::getString), absolutePath)
    }

    suspend fun workspaceCall(type: String, sessionId: String? = null, requestId: String = uuid(),
        payload: JSONObject.() -> Unit): JSONObject =
        withContext(Dispatchers.Default) {
            requests.withLock {
                withTimeout(90_000) {
                    val id = requestId
                    val body = json("type" to type, "requestId" to id)
                    if (sessionId != null) body.put("sessionId", sessionId)
                    body.payload()
                    send(body.toString())
                    checkReadError(readWorkspaceReply(id, receive = { JSONObject(inbox.receive()) }, next = { offset ->
                        send(json("type" to "workspace.reply.next", "requestId" to id, "replyOffset" to offset).toString())
                    }))
                }
            }
        }

    suspend fun command(type: String, sessionId: String, id: String, text: String? = null, turn: String? = null): String =
        sendCommand(type, sessionId, id, text, turn).status

    suspend fun sendCommand(
        type: String, sessionId: String, id: String, text: String? = null, turn: String? = null,
        launch: PeerLaunch? = null, value: String? = null, approval: PeerApproval? = null, decision: String? = null,
        questions: PeerQuestions? = null, answers: Map<String, String> = emptyMap(), timeout: Long = 15_000L,
    ): PeerReceipt = sendCommandFrame(sessionId, id,
        encodePeerCommand(type, sessionId, id, text, turn, launch, value, approval, decision, questions, answers), timeout)

    suspend fun sendCommandFrame(sessionId: String, id: String, encoded: String, timeout: Long = 15_000L): PeerReceipt = requests.withLock {
        withTimeout(timeout) {
            send(encoded)
            while (true) {
                val reply = JSONObject(inbox.receive())
                if (reply.optString("type") == "turn.ack" && reply.optString("sessionId").equals(sessionId, ignoreCase = true)
                    && reply.optString("commandId").equals(id, ignoreCase = true)) return@withTimeout PeerReceipt(
                    reply.getString("status"), reply.optString("message").takeIf { it.isNotBlank() && !reply.isNull("message") },
                )
            }
            @Suppress("UNREACHABLE_CODE")
            error("Unreachable")
        }
    }

    private suspend fun read(
        type: String, sessionId: String? = null, payload: JSONObject.() -> Unit = {},
    ): JSONObject = requests.withLock {
        withTimeout(12_000) {
            val id = uuid()
            val body = json("type" to type, "requestId" to id)
            if (sessionId != null) body.put("sessionId", sessionId)
            body.payload()
            send(body.toString())
            while (true) {
                val response = JSONObject(inbox.receive())
                if (response.optString("type") != "peer.read.result" || !response.optString("requestId").equals(id, ignoreCase = true)) continue
                return@withTimeout checkReadError(response)
            }
            @Suppress("UNREACHABLE_CODE")
            error("Unreachable")
        }
    }

    private fun checkReadError(response: JSONObject): JSONObject {
        if (!response.isNull("error")) throw RemoteFailure(response.getString("error"))
        return response
    }

    suspend fun terminal(sessionId: String, offset: Long?): JSONObject = read("terminal.read", sessionId) {
        put("supportsTerminal", true)
        if (offset != null) put("terminalOffset", offset)
    }.getJSONObject("terminal")

    fun terminalInput(sessionId: String, bytes: ByteArray? = null, columns: Int? = null, rows: Int? = null) {
        send(json("type" to "terminal.input", "sessionId" to sessionId).apply {
            if (bytes != null) put("bytes", Base64.encodeToString(bytes, Base64.NO_WRAP))
            if (columns != null && rows != null) put("columns", columns).put("rows", rows)
        }.toString())
    }

    private suspend fun setDescription(description: SessionDescription, local: Boolean) =
        suspendCancellableCoroutine<Unit> { continuation ->
            val observer = object : DescriptionObserver() {
                override fun onSetSuccess() = continuation.resume(Unit)
                override fun onSetFailure(error: String) = continuation.resumeWithException(RemoteFailure("WebRTC rejected the session description."))
            }
            if (local) peer.setLocalDescription(observer, description) else peer.setRemoteDescription(observer, description)
        }

    private fun send(text: String) {
        val bytes = text.toByteArray()
        if (bytes.size > 52 * 1024) throw RemoteFailure("P2P request exceeds limit.")
        if (!data.send(DataChannel.Buffer(ByteBuffer.wrap(bytes), false))) throw RemoteFailure("P2P request could not be sent.")
    }

    override fun close() {
        inbox.cancel()
        data.unregisterObserver()
        data.dispose()
        peer.dispose()
        factory.dispose()
    }

    private abstract class DescriptionObserver : SdpObserver {
        override fun onCreateSuccess(description: SessionDescription) {}
        override fun onSetSuccess() {}
        override fun onCreateFailure(error: String) {}
        override fun onSetFailure(error: String) {}
    }

    private companion object {
        var initialized = false
        @Synchronized fun createFactory(context: Context): PeerConnectionFactory {
            if (!initialized) {
                PeerConnectionFactory.initialize(PeerConnectionFactory.InitializationOptions.builder(context.applicationContext)
                    .createInitializationOptions())
                initialized = true
            }
            return PeerConnectionFactory.builder().createPeerConnectionFactory()
        }
    }
}

internal fun signatureBytes(grant: String, id: String, kind: String, time: Long, sdp: String): ByteArray =
    listOf("termrelay-peer-signal-v1", grant, id, kind, time.toString(), sdp).joinToString("\n").toByteArray()
