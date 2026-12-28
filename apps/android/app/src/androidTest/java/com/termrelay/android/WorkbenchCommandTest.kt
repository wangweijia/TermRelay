package com.termrelay.android

import com.termrelay.android.core.network.RemoteFailure
import com.termrelay.android.core.network.json
import com.termrelay.android.core.peer.PeerLaunch
import com.termrelay.android.core.peer.decodeConversation
import com.termrelay.android.core.peer.encodePeerCommand
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class WorkbenchCommandTest {
    @Test
    fun launchAndTodoUseMacCommandFieldsAndRejectOutOfWorkspacePaths() {
        val launch = JSONObject(encodePeerCommand("session.create", "session", "command",
            launch = PeerLaunch("codex", "Work", "existing/project", "new-folder")))
        assertEquals("session", launch.getString("sessionId"))
        assertEquals("existing/project", launch.getJSONObject("launch").getString("subdirectory"))
        assertEquals("new-folder", launch.getJSONObject("launch").getString("newFolder"))
        assertTrue(runCatching {
            encodePeerCommand("session.create", "session", "command", launch = PeerLaunch("codex", "", "../outside", ""))
        }.exceptionOrNull() is RemoteFailure)
        val remove = JSONObject(encodePeerCommand("todo.remove", "session", "other", value = "pending-id"))
        assertEquals("pending-id", remove.getString("value"))
    }

    @Test
    fun onlyCurrentTurnApprovalAndCompleteAnswersCanBeSubmitted() {
        val questions = json("requestID" to "question", "turnID" to "current", "questions" to JSONArray().put(
            json("id" to "method", "header" to "方法", "question" to "选择方法",
                "allowsOther" to false, "isSecret" to false, "options" to JSONArray().put(json("label" to "A", "description" to "First")))))
        fun approval(id: String, turn: String) = json("id" to id, "turnId" to turn, "title" to "审阅", "canAllowOnce" to false, "canDeny" to true)
        val snapshot = decodeConversation("session", json(
            "sessionId" to "session", "ready" to false, "activeTurnId" to "current",
            "timeline" to JSONArray().put(json("userInput" to json("_0" to json("request" to questions)))),
            "approvals" to JSONArray().put(approval("stale", "old")).put(approval("review", "current")),
            "todo" to json("pending" to JSONArray().put(json("id" to "task", "text" to "Later"))),
        ))
        val review = snapshot.approvals.single()
        assertEquals("review", review.id)
        assertEquals("task", snapshot.todos.single().id)
        val denial = JSONObject(encodePeerCommand("approval.resolve", "session", "deny", approval = review, decision = "deny"))
        assertEquals("current", denial.getString("turnId"))
        assertEquals("review", denial.getString("approvalId"))
        assertTrue(runCatching {
            encodePeerCommand("approval.resolve", "session", "deny", approval = review, decision = "allowOnce")
        }.exceptionOrNull() is RemoteFailure)
        val input = snapshot.questions.single()
        assertTrue(runCatching {
            encodePeerCommand("userInput.resolve", "session", "reply", questions = input, answers = mapOf("method" to "invalid"))
        }.exceptionOrNull() is RemoteFailure)
        val answer = JSONObject(encodePeerCommand("userInput.resolve", "session", "reply", questions = input, answers = mapOf("method" to "A")))
        assertEquals("question", answer.getString("userInputID"))
        assertEquals("A", answer.getJSONObject("answers").getJSONArray("method").getString(0))
    }
}
