package com.termrelay.android.core.peer

import com.termrelay.android.core.network.RemoteFailure
import com.termrelay.android.core.network.json
import org.json.JSONArray
import org.json.JSONObject

internal fun encodePeerCommand(
    type: String, sessionId: String, id: String, text: String? = null, turn: String? = null,
    launch: PeerLaunch? = null, value: String? = null, approval: PeerApproval? = null, decision: String? = null,
    questions: PeerQuestions? = null, answers: Map<String, String> = emptyMap(), attachmentIds: List<String> = emptyList(),
): String {
    val body = json("type" to type, "sessionId" to sessionId, "commandId" to id)
    if (turn != null) body.put("turnId", turn)
    if (value != null) body.put("value", value)
    if (launch != null) {
        if (!launch.valid) throw RemoteFailure("新建会话的名称、工具或目录不合法。")
        body.put("launch", json("toolKey" to launch.toolKey).apply {
            if (launch.name.isNotEmpty()) put("displayName", launch.name)
            if (launch.subdirectory.isNotEmpty()) put("subdirectory", launch.subdirectory)
            if (launch.newFolder.isNotEmpty()) put("newFolder", launch.newFolder)
        })
    }
    if (approval != null) {
        if (!(decision == "allowOnce" && approval.allowOnce || decision == "deny" && approval.deny)) {
            throw RemoteFailure("这条审批不支持所选操作。")
        }
        body.put("approvalId", approval.id).put("turnId", approval.turn).put("decision", decision)
    }
    if (questions != null) {
        if (answers.keys != questions.questions.map { it.id }.toSet() || questions.questions.any { question ->
                val answer = answers.getValue(question.id)
                answer.isBlank() || (!question.allowsOther && question.options.isNotEmpty() &&
                    question.options.none { it.label == answer })
            }) throw RemoteFailure("请完成当前请求中的每个问题。")
        body.put("userInputID", questions.id).put("turnId", questions.turn)
            .put("answers", JSONObject(answers.mapValues { JSONArray(listOf(it.value)) }))
    }
    if (text != null) {
        if (text.toByteArray().size > 48 * 1024) throw RemoteFailure("消息超过远端大小限制。")
        body.put("text", text)
    }
    if (attachmentIds.isNotEmpty()) {
        if (type != "turn.start" || attachmentIds.size > 8) throw RemoteFailure("附件只能随新任务发送，每条最多 8 个。")
        body.put("attachmentIDs", JSONArray(attachmentIds))
    }
    val encoded = body.toString()
    if (encoded.toByteArray().size > 52 * 1024) throw RemoteFailure("操作数据超过直连大小限制。")
    return encoded
}
