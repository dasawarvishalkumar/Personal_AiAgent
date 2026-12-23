package com.example.vyuan_agent.services

import android.content.Context
import android.os.Handler
import android.os.Looper
import android.os.SystemClock

/**
 * "Screen control on demand".
 *
 * UPI / banking apps (Paytm, Google Pay…) raise a fraud alert whenever an
 * accessibility service is switched on, because scam apps abuse the same
 * feature. So instead of leaving screen control on all day, vyuan keeps it OFF
 * and switches it on only while a task actually needs to read or tap the
 * screen, then off again a little after the task ends. Everything else vyuan
 * does (voice, calls, messages, intents) needs no accessibility service.
 *
 * Needs the one-time WRITE_SECURE_SETTINGS grant (see Settings); without it
 * screen control stays a manual switch in Android's Accessibility settings.
 */
object ScreenControl {
    private val main = Handler(Looper.getMainLooper())
    private var offTask: Runnable? = null
    private const val IDLE_MS = 90_000L // covers an Allow/Cancel prompt the user is reading

    fun available(ctx: Context): Boolean =
        PaymentGuard.canToggle(ctx) &&
            ctx.getSharedPreferences("FlutterSharedPreferences", Context.MODE_PRIVATE)
                .getBoolean("flutter.screen_on_demand", true)

    /** Calls [done] with the running service (turning it on first if needed), or null. */
    fun enableThen(ctx: Context, done: (VyuanAccessibilityService?) -> Unit) {
        val app = ctx.applicationContext
        VyuanAccessibilityService.instance?.let { touch(app); return done(it) }
        if (!available(app)) return done(null)
        PaymentGuard.setServiceEnabled(app, true)
        val end = SystemClock.uptimeMillis() + 3500
        val poll = object : Runnable {
            override fun run() {
                val s = VyuanAccessibilityService.instance
                when {
                    s != null -> { touch(app); done(s) }
                    SystemClock.uptimeMillis() < end -> main.postDelayed(this, 100)
                    else -> done(null)
                }
            }
        }
        poll.run()
    }

    /** A screen action just ran: keep it on a while longer. */
    fun touch(ctx: Context) = armOff(ctx, IDLE_MS)

    /** Switch it off after [ms] unless something touches it first. */
    fun armOff(ctx: Context, ms: Long) {
        val app = ctx.applicationContext
        if (!available(app)) return
        offTask?.let { main.removeCallbacks(it) }
        val r = Runnable {
            offTask = null
            PaymentGuard.setServiceEnabled(app, false)
        }
        offTask = r
        main.postDelayed(r, ms)
    }
}
