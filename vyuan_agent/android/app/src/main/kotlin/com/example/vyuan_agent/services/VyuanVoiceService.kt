package com.example.vyuan_agent.services

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.Service
import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.IntentFilter
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.IBinder

/**
 * Foreground service held while the mic is in use: a push-to-talk session or
 * the "hey buddy" listener. It exists so the microphone use is always visible
 * (persistent notification with a Turn off action) and so Android keeps the
 * process alive while another app is in front.
 */
class VyuanVoiceService : Service() {

    companion object {
        private const val CHANNEL_ID = "vyuan_voice"
        private const val NOTIF_ID = 42
        private const val ACTION_STOP = "com.example.vyuan_agent.STOP_LISTENING"

        fun start(context: Context) {
            val i = Intent(context, VyuanVoiceService::class.java)
            context.startForegroundService(i)
        }

        fun stop(context: Context) {
            context.stopService(Intent(context, VyuanVoiceService::class.java))
        }
    }

    /**
     * Like a phone assistant, vyuan only listens while the screen is on: the
     * "hey buddy" microphone is closed the moment the screen turns off and
     * reopened when it turns on. (Dart is told so it doesn't restart it.)
     */
    private val screenReceiver = object : BroadcastReceiver() {
        override fun onReceive(ctx: Context, intent: Intent) {
            when (intent.action) {
                Intent.ACTION_SCREEN_OFF -> {
                    PaymentGuard.restore(ctx) // screen off = payment finished
                    // "Always listen" (default): keep hearing "hey buddy" with the screen off
                    val always = getSharedPreferences("FlutterSharedPreferences", Context.MODE_PRIVATE)
                        .getBoolean("flutter.always_on_listening", true)
                    if (!always) {
                        Thread { WakeWordEngine.stop() }.start()
                        AgentControl.dartChannel?.invokeMethod("screenState", "off")
                    }
                }
                Intent.ACTION_SCREEN_ON ->
                    AgentControl.dartChannel?.invokeMethod("screenState", "on")
            }
        }
    }
    private var screenRegistered = false

    override fun onCreate() {
        super.onCreate()
        registerReceiver(
            screenReceiver,
            IntentFilter().apply {
                addAction(Intent.ACTION_SCREEN_OFF)
                addAction(Intent.ACTION_SCREEN_ON)
            },
        )
        screenRegistered = true
        CallGuard.start(this)
    }

    override fun onDestroy() {
        CallGuard.stop()
        if (screenRegistered) {
            try { unregisterReceiver(screenReceiver) } catch (_: Exception) {}
            screenRegistered = false
        }
        super.onDestroy()
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (intent?.action == ACTION_STOP) {
            // Turn hands-free off: tell Dart if it's alive, and persist for next launch.
            getSharedPreferences("FlutterSharedPreferences", Context.MODE_PRIVATE)
                .edit().putBoolean("flutter.hands_free_enabled", false).apply()
            AgentControl.dartChannel?.invokeMethod("handsFreeOff", null)
            stopSelf()
            return START_NOT_STICKY
        }
        val stopIntent = PendingIntent.getService(
            this, 1,
            Intent(this, VyuanVoiceService::class.java).setAction(ACTION_STOP),
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
        )
        val mgr = getSystemService(NotificationManager::class.java)
        mgr.createNotificationChannel(
            NotificationChannel(CHANNEL_ID, "vyuan voice", NotificationManager.IMPORTANCE_LOW),
        )
        val notif: Notification = Notification.Builder(this, CHANNEL_ID)
            .setContentTitle("vyuan is ready")
            .setContentText("Tap the bubble or say “hey buddy”")
            .setSmallIcon(android.R.drawable.ic_btn_speak_now)
            .setOngoing(true)
            .addAction(Notification.Action.Builder(null, "Turn off", stopIntent).build())
            .build()
        if (Build.VERSION.SDK_INT >= 34) {
            startForeground(
                NOTIF_ID, notif, ServiceInfo.FOREGROUND_SERVICE_TYPE_MICROPHONE,
            )
        } else {
            startForeground(NOTIF_ID, notif)
        }
        return START_STICKY
    }

    override fun onBind(intent: Intent?): IBinder? = null
}
