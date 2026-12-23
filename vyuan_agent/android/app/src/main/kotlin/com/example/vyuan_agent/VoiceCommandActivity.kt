package com.example.vyuan_agent

import android.app.Activity
import android.content.Intent
import android.os.Build
import android.os.Bundle
import com.example.vyuan_agent.services.AgentControl
import com.example.vyuan_agent.services.VyuanVoiceService

/**
 * Entry point for the watch / Bluetooth-headset voice button.
 *
 * It has no UI: it asks vyuan to start listening and finishes at once, so the
 * app the user is in stays in front (like Siri / "Hey Google"). The listening
 * pill is drawn over the current app by the accessibility overlay.
 */
class VoiceCommandActivity : Activity() {
    companion object {
        /** Sent by the quick-settings tile (phone mic, tap-to-toggle). */
        const val ACTION_TILE = "com.example.vyuan_agent.ACTION_TILE"
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        if (Build.VERSION.SDK_INT >= 27) {
            // light the screen if the phone is locked; vyuan stays invisible
            setShowWhenLocked(true)
            setTurnScreenOn(true)
        }
        // The microphone service may only be started while we are visible.
        try { VyuanVoiceService.start(this) } catch (_: Exception) {}

        // watch / headset button → the watch mic; quick-settings tile → the phone's
        val kind = if (intent?.action == ACTION_TILE) "tile" else "voice_command"
        val dart = AgentControl.dartChannel
        if (dart != null) {
            MainActivity.requestAssist(kind)
            dart.invokeMethod("assistPing", null)
        } else {
            // vyuan isn't running: start it, but have it step back once listening.
            startActivity(
                Intent(this, MainActivity::class.java)
                    .setAction(Intent.ACTION_VOICE_COMMAND)
                    .putExtra("hide", true)
                    .putExtra("kind", kind)
                    .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP),
            )
        }
        finish()
        overridePendingTransition(0, 0)
    }
}
