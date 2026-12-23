package com.example.vyuan_agent.services

import android.content.Context
import android.media.AudioManager
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.util.Log
import java.util.concurrent.Executors
import java.util.concurrent.ScheduledFuture
import java.util.concurrent.TimeUnit

/**
 * Gets out of the way of calls. The always-on "hey buddy" listener holds the
 * microphone, which makes WhatsApp / Instagram / dialer calls say "microphone
 * is already in use". While another app is ringing or in a call, this lets go
 * of the mic, and gives it back about a second after the call ends.
 *
 * Signals: (1) the phone's audio mode turning call-like when vyuan didn't do it,
 * (2) a call notification (needs Notification access), which arrives earlier —
 * while it is still ringing — so the mic is free before you tap Answer.
 */
object CallGuard {
    private const val TAG = "CallGuard"
    private const val RESUME_DELAY_MS = 1500L
    private const val NOTIF_MAX_AGE_MS = 30 * 60_000L

    private val exec = Executors.newSingleThreadScheduledExecutor { r -> Thread(r, "vyuan-callguard") }
    private val notifCalls = HashMap<String, Long>()
    private var ctx: Context? = null
    private var started = false
    private var pending: ScheduledFuture<*>? = null
    private var pollTask: ScheduledFuture<*>? = null
    private var modeListener: Any? = null
    private var busyPolls = 0

    private fun am(c: Context) = c.getSystemService(Context.AUDIO_SERVICE) as AudioManager

    private fun callLike(mode: Int) =
        mode == AudioManager.MODE_RINGTONE ||
            mode == AudioManager.MODE_IN_CALL ||
            mode == AudioManager.MODE_IN_COMMUNICATION ||
            mode == AudioManager.MODE_CALL_SCREENING

    @Synchronized
    fun start(c: Context) {
        if (started) return
        started = true
        val app = c.applicationContext
        ctx = app
        if (Build.VERSION.SDK_INT >= 31) {
            val l = AudioManager.OnModeChangedListener { mode -> exec.execute { onMode(mode, false) } }
            modeListener = l
            try { am(app).addOnModeChangedListener(app.mainExecutor, l) } catch (e: Exception) {
                Log.w(TAG, "mode listener failed: ${e.message}")
            }
        }
        // Safety net (and the only signal below Android 12): look every second.
        pollTask = exec.scheduleWithFixedDelay({
            try { onMode(am(app).mode, true) } catch (_: Throwable) {}
        }, 1, 1, TimeUnit.SECONDS)
    }

    @Synchronized
    fun stop() {
        if (!started) return
        started = false
        pollTask?.cancel(false); pollTask = null
        pending?.cancel(false); pending = null
        val app = ctx
        if (Build.VERSION.SDK_INT >= 31 && app != null) {
            (modeListener as? AudioManager.OnModeChangedListener)?.let {
                try { am(app).removeOnModeChangedListener(it) } catch (_: Exception) {}
            }
        }
        modeListener = null
        synchronized(notifCalls) { notifCalls.clear() }
        exec.execute { if (WakeWordEngine.isSuspended()) WakeWordEngine.resumeAfterCall() }
    }

    /** A call notification from another app appeared / disappeared. */
    fun notificationCall(key: String, active: Boolean) {
        synchronized(notifCalls) {
            if (active) notifCalls[key] = System.currentTimeMillis() else notifCalls.remove(key)
        }
        exec.execute { evaluate() }
    }

    private var modeBusy = false

    private fun onMode(mode: Int, polled: Boolean) {
        val app = ctx ?: return
        // vyuan's own speaker/Bluetooth mic routes put the phone in a call-like mode too
        val foreign = callLike(mode) && !MicRouter.isOurs()
        if (polled) {
            // a single poll can land in the middle of our own mode change: need two in a row
            busyPolls = if (foreign) busyPolls + 1 else 0
            modeBusy = if (foreign) busyPolls >= 2 || modeBusy else false
        } else {
            busyPolls = 0
            modeBusy = foreign
        }
        evaluate()
    }

    private fun notifBusy(): Boolean = synchronized(notifCalls) {
        val now = System.currentTimeMillis()
        notifCalls.values.removeAll { now - it > NOTIF_MAX_AGE_MS } // a stuck notification can't hold us forever
        notifCalls.isNotEmpty()
    }

    private fun evaluate() {
        val busy = modeBusy || notifBusy()
        if (busy) {
            pending?.cancel(false); pending = null
            if (!WakeWordEngine.isSuspended()) {
                Log.i(TAG, "another app is in a call — releasing the microphone")
                WakeWordEngine.suspendForCall()
            }
        } else if (WakeWordEngine.isSuspended() && pending == null) {
            pending = exec.schedule({
                pending = null
                if (!modeBusy && !notifBusy()) {
                    Log.i(TAG, "call over — listening again")
                    WakeWordEngine.resumeAfterCall()
                }
            }, RESUME_DELAY_MS, TimeUnit.MILLISECONDS)
        }
    }
}
