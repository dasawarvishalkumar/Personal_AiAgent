package com.example.vyuan_agent.services

import android.app.PendingIntent
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.graphics.drawable.Icon
import android.os.Build
import android.service.quicksettings.Tile
import android.service.quicksettings.TileService
import com.example.vyuan_agent.R
import com.example.vyuan_agent.VoiceCommandActivity

/**
 * The "vyuan" tile in the quick-settings panel (next to Wi-Fi, Bluetooth…).
 * Tap it to talk; tap again to stop. Lives in the system panel, so unlike a
 * floating button it never shows up in screenshots or screen recordings.
 */
class VyuanTileService : TileService() {

    companion object {
        /** idle | listening | working — mirrors the app's state. */
        @Volatile private var current = "idle"

        fun refresh(ctx: Context, state: String) {
            current = state
            try {
                requestListeningState(ctx, ComponentName(ctx, VyuanTileService::class.java))
            } catch (_: Exception) {}
        }
    }

    override fun onStartListening() = render()
    override fun onTileAdded() = render()

    private fun render() {
        val t = qsTile ?: return
        t.label = "vyuan"
        t.icon = Icon.createWithResource(this, R.drawable.ic_tile_mic)
        t.state = if (current == "idle") Tile.STATE_INACTIVE else Tile.STATE_ACTIVE
        if (Build.VERSION.SDK_INT >= 29) {
            t.subtitle = when (current) {
                "listening" -> "Listening…"
                "working" -> "Working…"
                else -> "Tap to talk"
            }
        }
        t.updateTile()
    }

    override fun onClick() {
        val go = Runnable {
            val i = Intent(this, VoiceCommandActivity::class.java)
                .setAction(VoiceCommandActivity.ACTION_TILE)
                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            if (Build.VERSION.SDK_INT >= 34) {
                startActivityAndCollapse(
                    PendingIntent.getActivity(this, 7, i, PendingIntent.FLAG_IMMUTABLE),
                )
            } else {
                @Suppress("DEPRECATION")
                startActivityAndCollapse(i)
            }
        }
        if (isLocked) unlockAndRun(go) else go.run()
    }
}
