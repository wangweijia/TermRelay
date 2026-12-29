package com.termrelay.android.core.network

import android.util.Log
import com.termrelay.android.BuildConfig
import java.io.IOException
import java.net.URI
import java.time.Instant
import java.util.UUID
import java.util.concurrent.TimeUnit
import kotlin.coroutines.resume
import kotlin.coroutines.resumeWithException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.withTimeout
import kotlinx.coroutines.withTimeoutOrNull
import okhttp3.Call
import okhttp3.Callback
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody.Companion.toRequestBody
import okhttp3.Response
import okhttp3.WebSocket
import okhttp3.WebSocketListener
import org.json.JSONObject

internal fun json(vararg entries: Pair<String, Any>): JSONObject = JSONObject(mapOf(*entries))
internal fun uuid() = UUID.randomUUID().toString()

internal data class Pairing(val id: String, val code: String, val userCode: String, val verification: URI,
                            val expiresAt: Long, val pollInterval: Int)

internal class RemoteFailure(message: String) : IOException(message)
internal class PairingEnded(message: String) : IOException(message)
internal class AuthorizationLost : IOException()

internal class RemoteProtocol(private val address: String) {
    private val base = URI(address)

    init {
        if (!base.scheme.equals("wss", ignoreCase = true)) throw RemoteFailure("HTTPS/WSS is required for public pairing.")
    }

    suspend fun pair(id: String, name: String, version: String): Pairing {
        val response = post("/api/client-pairings", json("role" to "controller", "platform" to "android",
            "deviceId" to id, "deviceName" to name, "appVersion" to version))
        if (response.optString("platform") != "android") throw RemoteFailure("Server does not support Android controllers.")
        val verification = URI(response.getString("verificationURL"))
        if (verification.scheme != "https" || verification.userInfo != null ||
            !base.host.equals(verification.host, ignoreCase = true) ||
            effectivePort(verification) != effectivePort(base)) {
            throw RemoteFailure("Server returned an invalid approval URL.")
        }
        return Pairing(response.getString("pairingId"), response.getString("deviceCode"), response.getString("userCode"),
            verification, System.currentTimeMillis() + response.getInt("expiresIn").coerceIn(1, 600) * 1000L,
            response.getInt("pollInterval").coerceIn(1, 30))
    }

    suspend fun exchange(pairing: Pairing): String? {
        val response = post("/api/client-pairings/token", json("pairingId" to pairing.id, "deviceCode" to pairing.code))
        return when (response.getString("status")) {
            "authorization_pending" -> null
            "issued" -> response.getString("credential")
            "access_denied" -> throw PairingEnded("设备配对未获批准，请重新发起。")
            "expired_token" -> throw PairingEnded("配对请求已过期，请重新发起。")
            "invalid_request" -> throw PairingEnded("配对已失效或已被领取，请重新发起。")
            else -> throw RemoteFailure("服务端返回了未知的配对状态。")
        }
    }

    fun signal(id: String, credential: String): SignalConnection {
        val connection = SignalConnection(id)
        connection.socket = client.newWebSocket(
            Request.Builder().url(address).header("Authorization", "Bearer $credential").build(), connection,
        )
        return connection
    }

    private suspend fun post(path: String, body: JSONObject): JSONObject = suspendCancellableCoroutine { continuation ->
        val url = URI("https", null, base.host, base.port, path, null, null).toASCIIString()
        val call = client.newCall(Request.Builder().url(url).header("Cache-Control", "no-store")
            .post(body.toString().toRequestBody(mediaType)).build())
        continuation.invokeOnCancellation { call.cancel() }
        call.enqueue(object : Callback {
            override fun onFailure(call: Call, e: IOException) = continuation.resumeWithException(e)
            override fun onResponse(call: Call, response: Response) {
                val result = runCatching {
                    response.use {
                        if (!it.isSuccessful) throw RemoteFailure("Server rejected pairing (HTTP ${it.code}).")
                        val source = it.body?.source() ?: throw RemoteFailure("The server returned no pairing response.")
                        if (source.request(16_385L)) throw RemoteFailure("The pairing response is too large.")
                        JSONObject(source.readUtf8())
                    }
                }
                continuation.resumeWith(result)
            }
        })
    }

    private companion object {
        fun effectivePort(uri: URI): Int = if (uri.port == -1) 443 else uri.port

        val client = OkHttpClient.Builder().followRedirects(false).followSslRedirects(false)
            .pingInterval(20, TimeUnit.SECONDS).build()
        val mediaType = "application/json".toMediaType()
    }
}

internal class SignalConnection(private val id: String) : WebSocketListener(), AutoCloseable {
    lateinit var socket: WebSocket
    private val inbox = Channel<JSONObject>(16)
    private class Offer(val connectionId: String) {
        val messageId = uuid()
        val answer = CompletableDeferred<JSONObject>()
    }
    private var waiting: Offer? = null
    private val opened = CompletableDeferred<Unit>()

    override fun onOpen(webSocket: WebSocket, response: Response) {
        if (BuildConfig.DEBUG) Log.d("TermRelayPeer", "signaling open HTTP ${response.code}")
        opened.complete(Unit)
    }

    suspend fun awaitOpen() {
        withTimeoutOrNull(30_000) { opened.await() }
            ?: throw RemoteFailure("连接信令服务器超时，尚未开始 P2P 直连。")
    }

    override fun onMessage(webSocket: WebSocket, text: String) {
        if (text.toByteArray().size > 128 * 1024) return fail(webSocket, RemoteFailure("Server frame exceeds limit."))
        val frame = try { JSONObject(text).getJSONObject("data") } catch (_: org.json.JSONException) {
            return fail(webSocket, RemoteFailure("Invalid server frame."))
        }
        if (BuildConfig.DEBUG) {
            val type = frame.optString("type").takeIf {
                it in setOf("peer.authorizations", "peer.signal", "protocol.error", "client.authorization-revoked")
            } ?: "other"
            Log.d("TermRelayPeer", "signaling received=$type forDevice=${frame.optString("deviceId") == id}")
        }
        if (frame.optString("type") == "client.authorization-revoked") return fail(webSocket, AuthorizationLost())
        if (inbox.trySend(frame).isFailure) fail(webSocket, RemoteFailure("Server messages could not be processed."))
    }

    override fun onFailure(webSocket: WebSocket, t: Throwable, response: Response?) {
        if (BuildConfig.DEBUG) Log.d("TermRelayPeer", "signaling failure HTTP ${response?.code}, error=${t.javaClass.simpleName}")
        val failure = when {
            response?.code == 401 -> AuthorizationLost()
            response != null -> RemoteFailure("信令连接被服务器拒绝（HTTP ${response.code}）。")
            else -> t
        }
        opened.completeExceptionally(failure)
        inbox.close(failure)
    }

    override fun onClosing(webSocket: WebSocket, code: Int, reason: String) {
        inbox.close(if (code == 4003) AuthorizationLost() else RemoteFailure("Server connection closed ($code)."))
        webSocket.close(code, null)
    }

    fun send(type: String, payload: JSONObject, messageId: String = uuid()) {
        val message = json("type" to type, "protocolVersion" to "2", "messageId" to messageId, "deviceId" to id,
            "sentAt" to Instant.now().toString(), "payload" to payload)
        if (!socket.send(json("event" to "message", "data" to message).toString())) throw RemoteFailure("Server connection closed.")
        if (BuildConfig.DEBUG) Log.d("TermRelayPeer", "signaling queued=$type")
    }

    suspend fun exchange(offer: JSONObject): JSONObject {
        val pending = Offer(offer.getString("connectionId"))
        waiting = pending
        try {
            send("peer.signal", offer, pending.messageId)
            return pending.answer.await()
        } finally {
            if (waiting === pending) waiting = null
        }
    }

    suspend fun authorizations(deadline: Boolean = true): JSONObject =
        if (deadline) withTimeout(12_000) { receiveCatalog() } else receiveCatalog()

    private suspend fun receiveCatalog(): JSONObject {
        while (true) {
            val frame = inbox.receive()
            val actual = frame.getString("type")
            if (actual == "protocol.error") {
                val payload = frame.getJSONObject("payload")
                val failure = RemoteFailure(payload.getString("message"))
                val pending = waiting
                if (pending == null || pending.messageId != payload.optString("relatedMessageId")) throw failure
                pending.answer.completeExceptionally(failure)
                continue
            }
            if (frame.optString("deviceId") != id) continue
            if (actual == "peer.authorizations") return frame.getJSONObject("payload")
            if (actual == "peer.signal") {
                val payload = frame.getJSONObject("payload")
                waiting?.takeIf { it.connectionId == payload.optString("connectionId") }?.answer?.complete(payload)
            }
        }
    }

    private fun fail(webSocket: WebSocket, reason: Throwable) {
        inbox.close(reason)
        webSocket.cancel()
    }

    override fun close() {
        opened.cancel()
        inbox.cancel()
        socket.cancel()
    }
}
