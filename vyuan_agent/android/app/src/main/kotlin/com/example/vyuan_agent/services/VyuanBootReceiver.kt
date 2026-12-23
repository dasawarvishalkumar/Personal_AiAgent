package com.example.vyuan_agent.services

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.util.Log

/** Reschedules vyuan reminders after device reboot (wired in Milestone 5). */
class VyuanBootReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        if (intent.action == Intent.ACTION_BOOT_COMPLETED) {
            Log.i("VyuanBoot", "boot completed — reminder reschedule TODO (M5)")
        }
    }
}
