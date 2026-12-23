package com.example.vyuan_agent.services

import android.Manifest
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.app.NotificationManager
import android.media.AudioManager
import android.net.Uri
import android.os.Handler
import android.os.Looper
import android.util.Log
import android.provider.ContactsContract
import android.telecom.TelecomManager
import android.telephony.SmsManager
import android.telephony.TelephonyManager
import androidx.core.content.ContextCompat

/**
 * Voice control of an incoming call: answer, reject, reject with an SMS.
 *
 * Uses the public TelecomManager API (ANSWER_PHONE_CALLS) — no default-dialer
 * role needed. The caller's audio is the normal call audio; vyuan never
 * touches it.
 */
object CallControl {
    private fun has(ctx: Context, p: String) =
        ContextCompat.checkSelfPermission(ctx, p) == PackageManager.PERMISSION_GRANTED

    private val main = Handler(Looper.getMainLooper())

    fun answer(ctx: Context, speaker: Boolean = false): String {
        if (!has(ctx, Manifest.permission.ANSWER_PHONE_CALLS)) {
            return DeviceActions.ERR + "missing permission: answer phone calls"
        }
        return try {
            ctx.getSystemService(TelecomManager::class.java).acceptRingingCall()
            if (speaker) forceSpeaker(ctx.applicationContext)
            if (speaker) "answered on speaker" else "answered"
        } catch (e: Exception) {
            DeviceActions.ERR + (e.message ?: "couldn't answer")
        }
    }

    /** The call needs a moment to connect before the route can be changed: retry. */
    private fun forceSpeaker(app: Context) {
        val am = app.getSystemService(Context.AUDIO_SERVICE) as AudioManager
        for (delay in longArrayOf(400, 900, 1600, 2600)) {
            main.postDelayed({
                try {
                    @Suppress("DEPRECATION")
                    am.isSpeakerphoneOn = true
                } catch (_: Exception) {}
            }, delay)
        }
    }

    // ---- keep silent: mute the ringer without answering or rejecting ----
    private var savedRinger: Int? = null
    private var savedVolume: Int? = null

    fun hasDndAccess(ctx: Context): Boolean =
        ctx.getSystemService(NotificationManager::class.java).isNotificationPolicyAccessGranted

    fun silence(ctx: Context): String {
        val app = ctx.applicationContext
        // 1) the telecom way (only works for the default dialer — harmless to try)
        try {
            app.getSystemService(TelecomManager::class.java).silenceRinger()
            return "silenced"
        } catch (_: Exception) {}
        val am = app.getSystemService(Context.AUDIO_SERVICE) as AudioManager
        // 2) Do Not Disturb access granted: set the ringer to silent
        if (hasDndAccess(app)) {
            try {
                if (savedRinger == null) savedRinger = am.ringerMode
                am.ringerMode = AudioManager.RINGER_MODE_SILENT
                return "silenced"
            } catch (_: Exception) {}
        }
        // 3) no special access: turn the ring volume down like the volume key does
        try {
            if (savedVolume == null) savedVolume = am.getStreamVolume(AudioManager.STREAM_RING)
            repeat(8) {
                am.adjustStreamVolume(AudioManager.STREAM_RING, AudioManager.ADJUST_LOWER, 0)
            }
            if (am.getStreamVolume(AudioManager.STREAM_RING) == 0 ||
                am.ringerMode != AudioManager.RINGER_MODE_NORMAL
            ) return "silenced"
        } catch (_: Exception) {}
        savedVolume = null
        return DeviceActions.ERR + "needs do not disturb access to silence calls"
    }

    /** Put the ringer back the way it was once the call is over. */
    fun restoreRinger(ctx: Context) {
        val app = ctx.applicationContext
        val am = app.getSystemService(Context.AUDIO_SERVICE) as AudioManager
        try {
            savedRinger?.let { am.ringerMode = it }
            savedVolume?.let { am.setStreamVolume(AudioManager.STREAM_RING, it, 0) }
        } catch (_: Exception) {}
        savedRinger = null
        savedVolume = null
    }

    fun reject(ctx: Context): String {
        if (!has(ctx, Manifest.permission.ANSWER_PHONE_CALLS)) {
            return DeviceActions.ERR + "missing permission: answer phone calls"
        }
        return try {
            val ok = ctx.getSystemService(TelecomManager::class.java).endCall()
            if (ok) "rejected" else DeviceActions.ERR + "no ringing call to reject"
        } catch (e: Exception) {
            DeviceActions.ERR + (e.message ?: "couldn't reject")
        }
    }

    fun sendSms(ctx: Context, number: String, text: String): String {
        if (number.isBlank()) return DeviceActions.ERR + "unknown caller number"
        if (!has(ctx, Manifest.permission.SEND_SMS)) {
            return DeviceActions.ERR + "missing permission: send SMS"
        }
        return try {
            val sms = ctx.getSystemService(SmsManager::class.java)
            val parts = sms.divideMessage(text)
            sms.sendMultipartTextMessage(number, null, parts, null, null)
            "sms sent"
        } catch (e: Exception) {
            DeviceActions.ERR + (e.message ?: "sms failed")
        }
    }

    fun contactName(ctx: Context, number: String): String? {
        if (number.isBlank() || !has(ctx, Manifest.permission.READ_CONTACTS)) return null
        return try {
            val uri = Uri.withAppendedPath(
                ContactsContract.PhoneLookup.CONTENT_FILTER_URI, Uri.encode(number),
            )
            ctx.contentResolver.query(
                uri, arrayOf(ContactsContract.PhoneLookup.DISPLAY_NAME), null, null, null,
            )?.use { if (it.moveToFirst()) it.getString(0) else null }
        } catch (_: Exception) {
            null
        }
    }
}

/**
 * Tells the Dart side when a call starts ringing / is answered / ends, so the
 * assistant can speak "X is calling — answer, reject, or reject with message?".
 * PHONE_STATE is delivered to manifest receivers even when the app is idle.
 */
class IncomingCallReceiver : BroadcastReceiver() {
    companion object {
        private val main = Handler(Looper.getMainLooper())
        private var number: String = ""
        private var pending: Runnable? = null
        private var ringing = false
    }

    override fun onReceive(ctx: Context, intent: Intent) {
        if (intent.action != TelephonyManager.ACTION_PHONE_STATE_CHANGED) return
        val app = ctx.applicationContext
        val state = intent.getStringExtra(TelephonyManager.EXTRA_STATE) ?: return
        val num = intent.getStringExtra(TelephonyManager.EXTRA_INCOMING_NUMBER).orEmpty()
        Log.i("VyuanCall", "phone state=$state number=${if (num.isBlank()) "(none)" else "present"} dart=${AgentControl.dartChannel != null}")
        if (num.isNotBlank()) number = num

        when (state) {
            TelephonyManager.EXTRA_STATE_RINGING -> {
                if (ringing && pending == null) return // already announced this call
                ringing = true
                // Android sends RINGING twice (without, then with the number):
                // wait a beat so we announce once, with the number if we get it.
                pending?.let { main.removeCallbacks(it) }
                val r = Runnable {
                    pending = null
                    val n = number
                    val name = CallControl.contactName(app, n)
                    AgentControl.dartChannel?.invokeMethod(
                        "incomingCall", mapOf("number" to n, "name" to name),
                    )
                }
                pending = r
                main.postDelayed(r, 700)
            }
            else -> { // OFFHOOK (answered) or IDLE (ended / rejected / missed)
                pending?.let { main.removeCallbacks(it) }
                pending = null
                ringing = false
                number = ""
                if (state == TelephonyManager.EXTRA_STATE_IDLE) CallControl.restoreRinger(app)
                AgentControl.dartChannel?.invokeMethod(
                    "callState", mapOf("state" to if (state == TelephonyManager.EXTRA_STATE_OFFHOOK) "offhook" else "idle"),
                )
            }
        }
    }
}
