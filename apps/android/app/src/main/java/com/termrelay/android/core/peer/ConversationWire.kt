package com.termrelay.android.core.peer

import com.termrelay.android.core.network.RemoteFailure
import org.json.JSONObject

internal fun decodeConversation(id: String, snapshot: JSONObject): Conversation {
    if (!snapshot.getString("sessionId").equals(id, ignoreCase = true)) throw RemoteFailure("远端返回了其他会话。")
    val timeline = snapshot.optJSONArray("timeline")
    val turn = snapshot.text("activeTurnId")
    val approvals = snapshot.objects("approvals").take(8).mapNotNull { item ->
        val approvalTurn = item.text("turnId") ?: return@mapNotNull null
        if (approvalTurn != turn) return@mapNotNull null
        PeerApproval(item.getString("id"), approvalTurn, item.getString("title"), item.text("detail"),
            item.optBoolean("canAllowOnce"), item.optBoolean("canDeny"))
    }.toList()
    val questions = mutableListOf<PeerQuestions>()
    var attention = (snapshot.optJSONArray("approvals")?.length() ?: 0) > 0
    val seen = mutableSetOf<String>()
    val rows = if (timeline == null) buildList {
        val messages = snapshot.getJSONArray("messages")
        for (index in messages.length() - 1 downTo 0) {
            val row = messages.getJSONObject(index)
            val key = "message:${row.getString("id")}"
            if (seen.add(key)) add(ChatMessage(key, row.getString("role"), row.getString("text")))
            if (size == CONVERSATION_PAGE_SIZE) break
        }
    } else buildList {
        for (index in timeline.length() - 1 downTo 0) {
            val item = timeline.getJSONObject(index)
            val kind = item.keys().asSequence().singleOrNull() ?: continue
            val fields = item.getJSONObject(kind)
            val value = fields.optJSONObject("_0") ?: fields
            if (kind == "approval" || kind == "userInput") {
                if (kind == "approval" || value.isNull("answers")) {
                    attention = true
                    if (kind == "userInput" && questions.size < 8) {
                        value.optJSONObject("request")?.let { request ->
                            val requestId = request.text("requestID")
                            val requestTurn = request.text("turnID")
                            if (requestId != null && requestTurn != null && requestTurn == turn) {
                                val items = request.objects("questions").map { item ->
                                    PeerQuestion(item.getString("id"), item.getString("header"), item.getString("question"),
                                        item.objects("options").map { PeerChoice(it.getString("label"), it.getString("description")) }.toList(),
                                        item.getBoolean("allowsOther"), item.getBoolean("isSecret"))
                                }.toList()
                                if (items.isNotEmpty()) questions.add(PeerQuestions(requestId, requestTurn, items))
                            }
                        }
                    }
                }
                continue
            }
            if (size == CONVERSATION_PAGE_SIZE) continue
            val key = value.optString("id").takeIf { it.isNotBlank() } ?: continue
            val row = when (kind) {
                "message" -> ChatMessage("message:$key", value.getString("role"), value.getString("text"),
                    attachments = if (value.isNull("attachments")) emptyList() else value.list("attachments").map(::decodeAttachment))
                "reasoning" -> ChatMessage("reasoning:$key", "detail", value.getString("text"), "思考摘要")
                "plan" -> ChatMessage("plan:$key", "detail", value.getString("text"), "计划")
                "command" -> ChatMessage("command:$key", "detail", value.getString("output"), value.getString("command").take(160))
                "fileChange" -> ChatMessage("file:$key", "detail", value.getString("summary"), "文件变更")
                "notice" -> ChatMessage("notice:$key", "detail", value.getString("text"), "远端提示")
                else -> ChatMessage("$kind:$key", "detail", "", "此版本暂不支持显示此记录")
            }
            if (seen.add(row.id)) add(row)
        }
    }
    val todo = snapshot.optJSONObject("todo")
    return Conversation(
        ready = snapshot.getBoolean("ready"),
        turn = turn,
        steering = snapshot.optBoolean("supportsSteering"),
        messages = rows.asReversed(),
        olderCursor = if (timeline == null) null else snapshot.optString("olderCursor").takeIf { it.isNotEmpty() && !snapshot.isNull("olderCursor") },
        readingHistory = snapshot.optBoolean("readingHistory"),
        excerpt = timeline == null,
        needsAttention = attention,
        approvals = approvals,
        questions = questions,
        todos = todo?.objects("pending")?.map { it.todo() }?.toList().orEmpty(),
        runningTodo = todo?.optJSONObject("running")?.todo(),
        supportsTodo = todo != null,
    )
}

private fun JSONObject.text(key: String) = optString(key).takeIf { !isNull(key) && it.isNotBlank() }
private fun JSONObject.objects(key: String): Sequence<JSONObject> = optJSONArray(key)?.let { array ->
    (0 until array.length()).asSequence().map(array::getJSONObject)
} ?: emptySequence()

private fun JSONObject.todo() = PeerTodo(getString("id"), getString("text"))
