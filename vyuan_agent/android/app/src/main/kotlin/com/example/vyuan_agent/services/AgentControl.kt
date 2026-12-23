package com.example.vyuan_agent.services

import android.os.Handler
import android.os.Looper
import io.flutter.plugin.common.MethodChannel

/**
 * Global kill switch for an agent run. The notification's Stop action and the
 * on-screen Stop pill both land here: from then on every device action is
 * refused, and the Dart side is told to cancel the stream.
 */
object AgentControl {
    @Volatile var stopped = false
    @Volatile var dartChannel: MethodChannel? = null

    fun reset() { stopped = false }

    /** The floating bubble was tapped: tell the app (or bring it back if it's gone). */
    fun bubbleTapped(ctx: android.content.Context) {
        val dart = dartChannel
        if (dart != null) dart.invokeMethod("bubbleTap", null)
        else com.example.vyuan_agent.MainActivity.relaunchForWake(ctx)
    }

    fun requestStop() {
        stopped = true
        Handler(Looper.getMainLooper()).post {
            VyuanAccessibilityService.instance?.overlay?.hideAll()
            dartChannel?.invokeMethod("agentStop", null)
        }
    }
}
