package com.example.vyuan_agent.services

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.IBinder

/**
 * Foreground service held ONLY while the agent is executing a task the user
 * asked for. Keeps the process (and the stream to the backend) alive while
 * another app is in front, and shows a visible notification with a Stop action.
 */
class VyuanAgentService : Service() {

    companion object {
        private const val CHANNEL_ID = "vyuan_agent"
        private const val NOTIF_ID = 43
        private const val ACTION_STOP = "com.example.vyuan_agent.STOP_AGENT"

        fun start(context: Context) {
            context.startForegroundService(Intent(context, VyuanAgentService::class.java))
        }

        fun stop(context: Context) {
            context.stopService(Intent(context, VyuanAgentService::class.java))
        }
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (intent?.action == ACTION_STOP) {
            AgentControl.requestStop()
            stopSelf()
            return START_NOT_STICKY
        }
        getSystemService(NotificationManager::class.java).createNotificationChannel(
            NotificationChannel(CHANNEL_ID, "vyuan tasks", NotificationManager.IMPORTANCE_LOW),
        )
        val stopIntent = PendingIntent.getService(
            this, 0,
            Intent(this, VyuanAgentService::class.java).setAction(ACTION_STOP),
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
        )
        val notif: Notification = Notification.Builder(this, CHANNEL_ID)
            .setContentTitle("vyuan is working on your task")
            .setContentText("Tap Stop to cancel at any time")
            .setSmallIcon(android.R.drawable.ic_menu_manage)
            .setOngoing(true)
            .addAction(Notification.Action.Builder(null, "Stop", stopIntent).build())
            .build()
        if (Build.VERSION.SDK_INT >= 34) {
            startForeground(NOTIF_ID, notif, ServiceInfo.FOREGROUND_SERVICE_TYPE_SPECIAL_USE)
        } else {
            startForeground(NOTIF_ID, notif)
        }
        return START_NOT_STICKY
    }

    override fun onBind(intent: Intent?): IBinder? = null
}
