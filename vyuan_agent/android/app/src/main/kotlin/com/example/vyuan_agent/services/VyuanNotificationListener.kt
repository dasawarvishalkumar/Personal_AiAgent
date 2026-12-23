package com.example.vyuan_agent.services

import android.app.Notification
import android.app.RemoteInput
import android.content.Context
import android.content.Intent
import android.os.Bundle
import android.provider.Settings
import android.service.notification.NotificationListenerService
import android.service.notification.StatusBarNotification
import android.util.Log
import java.util.concurrent.ConcurrentHashMap

/**
 * Opt-in notification listener. Captures message notifications (sender + text)
 * and replies through the notification's inline RemoteInput — the only legal
 * automation path for WhatsApp-style replies.
 *
 * The user must grant access in Settings > Notifications > Notification access.
 */
class VyuanNotificationListener : NotificationListenerService() {

    companion object {
        private const val TAG = "VyuanNotifListener"
        private const val MAX_RECENT = 50

        /** key -> RemoteInput action that can send a reply */
        private val replyActions = ConcurrentHashMap<String, Notification.Action>()
        private val recent = ArrayDeque<Map<String, Any>>()

        fun isAccessEnabled(context: Context): Boolean {
            val enabled = Settings.Secure.getString(
                context.contentResolver, "enabled_notification_listeners",
            ) ?: return false
            return enabled.contains(context.packageName)
        }

        fun recentNotifications(): List<Map<String, Any>> =
            synchronized(recent) { recent.toList() }

        /** Send [text] through the stored inline-reply action for [key]. */
        fun reply(key: String, text: String): Boolean {
            val action = replyActions[key] ?: return false
            val remoteInputs = action.remoteInputs ?: return false
            return try {
                val bundle = Bundle()
                remoteInputs.forEach { bundle.putCharSequence(it.resultKey, text) }
                val intent = Intent()
                RemoteInput.addResultsToIntent(remoteInputs, intent, bundle)
                action.actionIntent.send(null, 0, intent)
                replyActions.remove(key)
                true
            } catch (e: Exception) {
                Log.w(TAG, "reply failed: ${e.message}")
                false
            }
        }
    }

    override fun onNotificationPosted(sbn: StatusBarNotification) {
        val n = sbn.notification ?: return
        if (n.category == Notification.CATEGORY_CALL && sbn.packageName != packageName) {
            CallGuard.notificationCall(sbn.key, true) // WhatsApp / Instagram / dialer ringing or ongoing
        }
        val extras = n.extras
        val title = extras.getCharSequence(Notification.EXTRA_TITLE)?.toString() ?: ""
        val text = extras.getCharSequence(Notification.EXTRA_TEXT)?.toString() ?: ""

        synchronized(recent) {
            recent.addFirst(
                mapOf(
                    "key" to sbn.key,
                    "package" to sbn.packageName,
                    "title" to title,
                    "text" to text,
                ),
            )
            while (recent.size > MAX_RECENT) recent.removeLast()
        }

        // Store the inline reply action if the notification offers one.
        n.actions?.forEach { action ->
            if (!action.remoteInputs.isNullOrEmpty()) {
                replyActions[sbn.key] = action
            }
        }
    }

    override fun onNotificationRemoved(sbn: StatusBarNotification) {
        replyActions.remove(sbn.key)
        CallGuard.notificationCall(sbn.key, false)
    }
}
