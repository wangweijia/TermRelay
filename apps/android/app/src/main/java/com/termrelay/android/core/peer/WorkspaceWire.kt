package com.termrelay.android.core.peer

import android.util.Base64
import com.termrelay.android.core.network.RemoteFailure
import com.termrelay.android.core.network.json
import java.io.ByteArrayOutputStream
import org.json.JSONObject

internal suspend fun readWorkspaceReply(
    id: String, receive: suspend () -> JSONObject, next: (Int) -> Unit,
): JSONObject {
    val collected = ByteArrayOutputStream()
    while (true) {
        val frame = receive()
        if (!frame.optString("requestId").equals(id, ignoreCase = true)) continue
        if (frame.optString("type") == "peer.read.result" && collected.size() == 0) return frame
        if (frame.optString("type") != "workspace.reply.part" || frame.optInt("offset", -1) != collected.size()) {
            throw RemoteFailure("远端响应分片顺序不正确。")
        }
        val bytes = try {
            Base64.decode(frame.getString("bytes"), Base64.NO_WRAP)
        } catch (_: IllegalArgumentException) {
            throw RemoteFailure("远端响应分片无效。")
        }
        if (bytes.isEmpty() || bytes.size > 32 * 1024 || collected.size() + bytes.size > 512 * 1024) {
            throw RemoteFailure("远端响应分片超过大小限制。")
        }
        collected.write(bytes)
        if (frame.getBoolean("isLast")) {
            val response = JSONObject(collected.toString(Charsets.UTF_8.name()))
            if (response.optString("type") != "peer.read.result" || !response.optString("requestId").equals(id, ignoreCase = true)) {
                throw RemoteFailure("远端响应与请求不匹配。")
            }
            return response
        }
        next(collected.size())
    }
}

internal class GitRequest private constructor(val body: JSONObject, val writes: Boolean = false) {
    companion object {
        fun status(fetch: Boolean = false) = GitRequest(json("overview" to json("fetch" to fetch, "stageAll" to false)))
        fun diff(path: String, staged: Boolean) = GitRequest(json("diff" to json("_0" to path, "staged" to staged)))
        fun stage(path: String) = GitRequest(json("stage" to json("_0" to path)), true)
        fun unstage(path: String) = GitRequest(json("unstage" to json("_0" to path)), true)
        fun stageAll() = GitRequest(json("stageAll" to JSONObject()), true)
        fun commit(message: String, token: String) = GitRequest(json("commit" to json("_0" to message, "token" to token)), true)
        fun pull(target: JSONObject) = GitRequest(json("pull" to json("_0" to target)), true)
        fun push(target: JSONObject) = GitRequest(json("push" to json("_0" to target)), true)
    }
}

internal suspend fun PeerWorkbench.git(sessionId: String?, request: GitRequest, root: String?): JSONObject {
    if (request.writes && root == null) throw RemoteFailure("请先读取 Git 仓库状态。")
    val result = workspaceCall("workspace.git", sessionId) {
        put("git", json("action" to request.body).apply { if (root != null) put("expectedRoot", root) })
    }
    return result.getJSONObject("gitOutput")
}

internal suspend fun PeerWorkbench.shortcuts(
    action: String = "list", id: String? = null, revision: Int? = null, run: String? = null, answer: String? = null,
): List<JSONObject> = workspaceCall("workspace.shortcuts") {
    put("shortcut", json("action" to action).apply {
        if (id != null) put("shortcutID", id)
        if (revision != null) put("revision", revision)
        if (run != null) put("runID", run)
        if (answer != null) put("answer", answer)
    })
}.list("shortcuts")

internal fun JSONObject.optionalString(key: String) =
    if (isNull(key)) null else getString(key)
