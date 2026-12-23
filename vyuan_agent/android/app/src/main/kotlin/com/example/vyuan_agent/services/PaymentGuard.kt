package com.example.vyuan_agent.services

import android.app.AlarmManager
import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.provider.Settings
import android.util.Log

/**
 * Payment-safe mode.
 *
 * UPI / banking apps (Google Pay, Paytm, PhonePe…) refuse to run — or call the
 * phone "unsecured" — while a screen-reading accessibility service is switched
 * on, because malware uses the same feature. So when one of them comes to the
 * front vyuan steps out of the way:
 *   1. its overlays are hidden and any running agent task is stopped
 *      (vyuan must never tap inside a payment app);
 *   2. if it was granted WRITE_SECURE_SETTINGS (one-time, see Settings), its
 *      accessibility service switches itself OFF, and back ON a few minutes
 *      later, when the screen turns off, or when vyuan is opened.
 */
object PaymentGuard {
    private const val TAG = "PaymentGuard"
    private const val ALARM_MS = 4 * 60 * 1000L
    private const val REQ = 4421

    private val PACKAGES = setOf(
        "com.google.android.apps.nbu.paisa.user", // Google Pay
        "net.one97.paytm",
        "com.phonepe.app",
        "in.org.npci.upiapp", // BHIM
        "com.dreamplug.androidapp", // CRED
        "com.mobikwik_new",
        "com.freecharge.android",
        "in.amazon.mShop.android.shopping.upi",
        "com.csam.icici.bank.imobile",
        "com.sbi.upi",
        "com.sbi.SBIFreedomPlus",
        "com.snapwork.hdfc",
        "com.axis.mobile",
        "com.infrasofttech.centralbankofindia",
        "com.bankofbaroda.upi",
        "com.pnb.onestop",
    )

    fun isPaymentApp(pkg: String?): Boolean {
        if (pkg.isNullOrEmpty() || pkg == "com.example.vyuan_agent") return false
        val p = pkg.lowercase()
        return p in PACKAGES || p.contains("upi") || p.contains("bhim") || p.contains("paisa")
    }

    private fun flutterPrefs(ctx: Context) =
        ctx.getSharedPreferences("FlutterSharedPreferences", Context.MODE_PRIVATE)

    private fun own(ctx: Context) = ctx.getSharedPreferences("vyuan_payment", Context.MODE_PRIVATE)

    fun enabled(ctx: Context) = flutterPrefs(ctx).getBoolean("flutter.payment_safe", true)

    fun canToggle(ctx: Context) =
        ctx.checkSelfPermission(android.Manifest.permission.WRITE_SECURE_SETTINGS) ==
            PackageManager.PERMISSION_GRANTED

    /** A payment app is in front: get out of its way. */
    fun engage(svc: VyuanAccessibilityService) {
        if (!enabled(svc)) return
        AgentControl.requestStop() // also hides the pill / orb
        if (!canToggle(svc)) return
        Log.i(TAG, "payment app in front — switching accessibility off")
        own(svc).edit().putBoolean("off", true).apply()
        schedule(svc)
        setServiceEnabled(svc, false)
    }

    /** Switch the accessibility service back on if we turned it off. */
    fun restore(ctx: Context) {
        val app = ctx.applicationContext
        if (!own(app).getBoolean("off", false)) return
        own(app).edit().putBoolean("off", false).apply()
        // on-demand mode keeps screen control off until a task needs it
        if (canToggle(app) && !ScreenControl.available(app)) {
            Log.i(TAG, "switching accessibility back on")
            setServiceEnabled(app, true)
        }
    }

    private fun schedule(ctx: Context) {
        val am = ctx.getSystemService(Context.ALARM_SERVICE) as AlarmManager
        val pi = PendingIntent.getBroadcast(
            ctx, REQ, Intent(ctx, PaymentRestoreReceiver::class.java),
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
        )
        am.setAndAllowWhileIdle(AlarmManager.RTC_WAKEUP, System.currentTimeMillis() + ALARM_MS, pi)
    }

    fun setServiceEnabled(ctx: Context, on: Boolean) {
        try {
            val cn = ComponentName(ctx, VyuanAccessibilityService::class.java).flattenToString()
            val cr = ctx.contentResolver
            val cur = Settings.Secure.getString(cr, Settings.Secure.ENABLED_ACCESSIBILITY_SERVICES) ?: ""
            val rest = cur.split(':').filter { it.isNotBlank() && it != cn }
            val now = if (on) rest + cn else rest
            Settings.Secure.putString(
                cr, Settings.Secure.ENABLED_ACCESSIBILITY_SERVICES, now.joinToString(":"),
            )
            if (on) Settings.Secure.putInt(cr, Settings.Secure.ACCESSIBILITY_ENABLED, 1)
        } catch (e: Exception) {
            Log.w(TAG, "couldn't change the accessibility setting: ${e.message}")
        }
    }
}

/** Fires a few minutes after payment-safe mode switched screen control off. */
class PaymentRestoreReceiver : BroadcastReceiver() {
    override fun onReceive(ctx: Context, intent: Intent) = PaymentGuard.restore(ctx)
}
