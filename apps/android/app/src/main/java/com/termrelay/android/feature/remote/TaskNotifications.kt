package com.termrelay.android.feature.remote

import android.Manifest
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.os.Build
import com.termrelay.android.MainActivity
import com.termrelay.android.R
import com.termrelay.android.core.peer.Conversation

internal class TaskNotifications(private val context: Context) {
    private val preferences = context.getSharedPreferences("task_notifications", Context.MODE_PRIVATE)
    var enabled: Boolean
        get() = preferences.getBoolean("enabled", false)
        set(value) { preferences.edit().putBoolean("enabled", value).apply() }

    fun observe(sessionId: String, previous: Conversation?, current: Conversation) {
        if (!enabled || previous == null ||
            (Build.VERSION.SDK_INT >= 33 && context.checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) !=
                PackageManager.PERMISSION_GRANTED)) return
        val text = when {
            current.approvals.any { item -> previous.approvals.none { it.id == item.id } } -> "远端任务等待审批"
            current.questions.any { item -> previous.questions.none { it.id == item.id } } -> "远端任务需要回答"
            previous.turn != null && previous.turn != current.turn -> "远端任务已结束"
            else -> return
        }
        val manager = context.getSystemService(NotificationManager::class.java)
        if (!manager.areNotificationsEnabled()) return
        val channel = "remote_tasks"
        manager.createNotificationChannel(NotificationChannel(channel, "远端任务", NotificationManager.IMPORTANCE_DEFAULT))
        val open = PendingIntent.getActivity(context, 0,
            Intent(context, MainActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP),
            PendingIntent.FLAG_IMMUTABLE)
        manager.notify(sessionId.hashCode(), Notification.Builder(context, channel)
            .setSmallIcon(R.drawable.ic_termrelay)
            .setContentTitle("TermRelay")
            .setContentText(text)
            .setVisibility(Notification.VISIBILITY_PRIVATE)
            .setContentIntent(open)
            .setAutoCancel(true)
            .build())
    }
}
