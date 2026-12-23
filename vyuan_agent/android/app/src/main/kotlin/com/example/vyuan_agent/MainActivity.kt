package com.example.vyuan_agent

import android.content.Intent
import com.example.vyuan_agent.services.PaymentGuard
import android.content.pm.PackageManager
import android.provider.Settings
import androidx.core.content.ContextCompat
import com.example.vyuan_agent.services.AgentControl
import com.example.vyuan_agent.services.DeviceActions
import com.example.vyuan_agent.services.VyuanAccessibilityService
import com.example.vyuan_agent.services.VyuanAgentService
import com.example.vyuan_agent.services.VyuanNotificationListener
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {

    private val channel = "vyuan/device"
    private val wakeExec = java.util.concurrent.Executors.newSingleThreadExecutor()

    companion object {
        /** Set when launched via the system assistant gesture (long-press home). */
        @Volatile private var assistLaunch = false
        /** "assist" (home gesture) or "voice_command" (Bluetooth headset / watch button). */
        @Volatile private var assistKind = "assist"

        /** Used by [VoiceCommandActivity] to hand a request to the running app. */
        fun requestAssist(kind: String) {
            assistLaunch = true
            assistKind = kind
        }

        private fun markAssist(i: Intent?) {
            when (i?.action) {
                Intent.ACTION_ASSIST -> { assistLaunch = true; assistKind = "assist" }
                Intent.ACTION_VOICE_COMMAND,
                "android.intent.action.VOICE_ASSIST",
                "android.speech.action.VOICE_SEARCH_HANDS_FREE" -> {
                    assistLaunch = true
                    val k = i.getStringExtra("kind") ?: "voice_command"
                    assistKind = if (i.getBooleanExtra("hide", false)) "${k}_hide" else k
                }
            }
        }

        /**
         * "hey buddy" heard while the app UI is gone (swiped away, killed by the
         * system) — bring it back already in listening mode. An enabled
         * accessibility service may start activities from the background.
         */
        fun relaunchForWake(ctx: android.content.Context) {
            assistLaunch = true
            assistKind = "assist"
            val i = Intent(ctx, MainActivity::class.java)
                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP)
            try {
                (VyuanAccessibilityService.instance ?: ctx).startActivity(i)
            } catch (_: Exception) {
            }
        }
    }

    override fun onDestroy() {
        if (!isChangingConfigurations) AgentControl.dartChannel = null
        super.onDestroy()
    }

    /**
     * Asked for as the assistant (watch / headset button, wake word): show over
     * the lock screen and light the screen, so vyuan can listen and answer
     * without unlocking. Reset in onStop so the app never stays visible on a
     * locked phone otherwise.
     */
    private fun enableOverLockScreen() {
        if (android.os.Build.VERSION.SDK_INT >= 27) {
            setShowWhenLocked(true)
            setTurnScreenOn(true)
        }
    }

    override fun onStop() {
        if (android.os.Build.VERSION.SDK_INT >= 27) {
            setShowWhenLocked(false)
            setTurnScreenOn(false)
        }
        super.onStop()
    }

    override fun onResume() {
        super.onResume()
        PaymentGuard.restore(this) // opening vyuan = payment is over; bring screen control back
    }

    private fun keyguard() =
        getSystemService(android.content.Context.KEYGUARD_SERVICE) as android.app.KeyguardManager

    override fun onCreate(savedInstanceState: android.os.Bundle?) {
        super.onCreate(savedInstanceState)
        markAssist(intent)
        if (assistLaunch) enableOverLockScreen()
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        markAssist(intent)
        if (assistLaunch) enableOverLockScreen()
        // App already running (singleTop): tell Dart now so it starts listening.
        if (assistLaunch) AgentControl.dartChannel?.invokeMethod("assistPing", null)
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        val ch = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, channel)
        AgentControl.dartChannel = ch
        ch.setMethodCallHandler { call, result ->
                when (call.method) {
                    "execute" -> {
                        val type = call.argument<String>("type").orEmpty()
                        @Suppress("UNCHECKED_CAST")
                        val args =
                            call.argument<Map<String, Any?>>("args") ?: emptyMap()
                        DeviceActions.executeAsync(applicationContext, type, args) {
                            result.success(it)
                        }
                    }
                    "agentRun" -> {
                        // Foreground service + fresh kill switch for one task.
                        if (call.argument<Boolean>("active") == true) {
                            AgentControl.reset()
                            VyuanAgentService.start(applicationContext)
                        } else {
                            VyuanAgentService.stop(applicationContext)
                            VyuanAccessibilityService.instance?.overlay?.hideStatus()
                            // task finished: screen control can go back off shortly
                            com.example.vyuan_agent.services.ScreenControl.armOff(applicationContext, 5_000)
                        }
                        result.success(null)
                    }
                    "agentStatus" -> {
                        val text = call.argument<String>("text")
                        val ov = VyuanAccessibilityService.instance?.overlay
                        if (text.isNullOrEmpty()) ov?.hideStatus() else ov?.showStatus(text)
                        result.success(null)
                    }
                    "openAccessibilitySettings" -> {
                        startActivity(
                            Intent(Settings.ACTION_ACCESSIBILITY_SETTINGS)
                                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK),
                        )
                        result.success(null)
                    }
                    "moveToBack" -> {
                        moveTaskToBack(true)
                        result.success(null)
                    }
                    "isLocked" -> result.success(keyguard().isKeyguardLocked)
                    "requestUnlock" -> {
                        val km = keyguard()
                        if (!km.isKeyguardLocked) {
                            result.success(true)
                        } else if (android.os.Build.VERSION.SDK_INT < 26) {
                            result.success(false)
                        } else {
                            enableOverLockScreen()
                            // make sure vyuan is the visible window the prompt attaches to
                            try {
                                (VyuanAccessibilityService.instance ?: this).startActivity(
                                    Intent(this, MainActivity::class.java).addFlags(
                                        Intent.FLAG_ACTIVITY_NEW_TASK or
                                            Intent.FLAG_ACTIVITY_REORDER_TO_FRONT or
                                            Intent.FLAG_ACTIVITY_SINGLE_TOP,
                                    ),
                                )
                            } catch (_: Exception) {}
                            var replied = false
                            fun reply(v: Boolean) { if (!replied) { replied = true; result.success(v) } }
                            window.decorView.postDelayed({
                                try {
                                    km.requestDismissKeyguard(
                                        this,
                                        object : android.app.KeyguardManager.KeyguardDismissCallback() {
                                            override fun onDismissSucceeded() = reply(true)
                                            override fun onDismissCancelled() = reply(false)
                                            override fun onDismissError() = reply(false)
                                        },
                                    )
                                } catch (_: Exception) { reply(false) }
                            }, 450)
                        }
                    }
                    "screenOn" -> result.success(
                        (getSystemService(android.content.Context.POWER_SERVICE)
                            as android.os.PowerManager).isInteractive,
                    )
                    "accessStatus" -> result.success(accessStatus())
                    "openDndSettings" -> {
                        startActivity(
                            Intent(Settings.ACTION_NOTIFICATION_POLICY_ACCESS_SETTINGS)
                                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK),
                        )
                        result.success(null)
                    }
                    "openNotificationAccessSettings" -> {
                        startActivity(
                            Intent(Settings.ACTION_NOTIFICATION_LISTENER_SETTINGS)
                                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK),
                        )
                        result.success(null)
                    }
                    "voiceSession" -> {
                        val active = call.argument<Boolean>("active") == true
                        if (active) {
                            com.example.vyuan_agent.services.VyuanVoiceService
                                .start(applicationContext)
                        } else {
                            com.example.vyuan_agent.services.VyuanVoiceService
                                .stop(applicationContext)
                        }
                        result.success(null)
                    }
                    "audioRoute" -> {
                        val kind = call.argument<String>("kind")
                        wakeExec.execute {
                            val ok = if (kind == "bluetooth")
                                com.example.vyuan_agent.services.MicRouter.routeBluetooth(applicationContext)
                            else {
                                com.example.vyuan_agent.services.MicRouter.releaseBluetooth(applicationContext)
                                true
                            }
                            runOnUiThread { result.success(ok) }
                        }
                    }
                    "micActive" -> result.success(
                        com.example.vyuan_agent.services.MicRouter.active,
                    )
                    "micProbe" -> {
                        // Runs each microphone path for a moment while the user talks.
                        val ms = call.argument<Int>("ms") ?: 1800
                        wakeExec.execute {
                            com.example.vyuan_agent.services.WakeWordEngine.stop()
                            val r = try {
                                com.example.vyuan_agent.services.MicRouter.probe(applicationContext, ms)
                            } catch (e: Exception) { emptyList() }
                            runOnUiThread { result.success(r) }
                        }
                    }
                    "bubbleVisible" -> {
                        val ov = VyuanAccessibilityService.instance?.overlay
                        if (call.argument<Boolean>("visible") == true) ov?.showBubble() else ov?.hideBubble()
                        result.success(VyuanAccessibilityService.instance != null)
                    }
                    "orbLevel" -> {
                        VyuanAccessibilityService.instance?.overlay
                            ?.setOrbLevel((call.argument<Double>("level") ?: 0.0).toFloat())
                        result.success(null)
                    }
                    "bubbleState" -> {
                        val st = call.argument<String>("state") ?: "idle"
                        VyuanAccessibilityService.instance?.overlay?.setBubbleState(st)
                        com.example.vyuan_agent.services.VyuanTileService.refresh(applicationContext, st)
                        result.success(null)
                    }
                    "lastLocation" -> locate { result.success(it) }
                    "callControl" -> {
                        val ctx = applicationContext
                        val r = when (call.argument<String>("action")) {
                            "answer" -> com.example.vyuan_agent.services.CallControl.answer(
                                ctx, call.argument<Boolean>("speaker") ?: false,
                            )
                            "silence" -> com.example.vyuan_agent.services.CallControl.silence(ctx)
                            "reject" -> com.example.vyuan_agent.services.CallControl.reject(ctx)
                            "sms" -> com.example.vyuan_agent.services.CallControl.sendSms(
                                ctx, call.argument<String>("number").orEmpty(),
                                call.argument<String>("text").orEmpty(),
                            )
                            else -> "ERR:unknown call action"
                        }
                        result.success(r)
                    }
                    "wakeStart" -> {
                        // one queue, so start/stop can never overtake each other
                        wakeExec.execute {
                            com.example.vyuan_agent.services.WakeWordEngine.start(
                                applicationContext,
                                onWake = {
                                    val dart = AgentControl.dartChannel
                                    if (dart != null) dart.invokeMethod("wakeDetected", null)
                                    else relaunchForWake(applicationContext)
                                },
                                onFail = { ch.invokeMethod("wakeFailed", it) },
                            )
                            runOnUiThread { result.success(null) }
                        }
                    }
                    "wakeStop" -> {
                        wakeExec.execute {
                            com.example.vyuan_agent.services.WakeWordEngine.stop()
                            runOnUiThread { result.success(null) }
                        }
                    }
                    "recentNotifications" ->
                        result.success(VyuanNotificationListener.recentNotifications())
                    "assistRequested" -> {
                        val was = assistLaunch
                        assistLaunch = false
                        result.success(if (was) assistKind else null)
                    }
                    else -> result.notImplemented()
                }
            }
    }

    /** Coarse location for the weather card. Calls back with {lat, lon} or null. */
    @android.annotation.SuppressLint("MissingPermission")
    private fun locate(done: (Map<String, Double>?) -> Unit) {
        if (!hasPermission(android.Manifest.permission.ACCESS_COARSE_LOCATION) &&
            !hasPermission(android.Manifest.permission.ACCESS_FINE_LOCATION)
        ) return done(null)
        val lm = getSystemService(android.location.LocationManager::class.java)
        val last = lm.getProviders(true)
            .mapNotNull { runCatching { lm.getLastKnownLocation(it) }.getOrNull() }
            .maxByOrNull { it.time }
        if (last != null && System.currentTimeMillis() - last.time < 6 * 3600_000L) {
            return done(mapOf("lat" to last.latitude, "lon" to last.longitude))
        }
        val provider = listOf(
            android.location.LocationManager.NETWORK_PROVIDER,
            android.location.LocationManager.GPS_PROVIDER,
        ).firstOrNull { runCatching { lm.isProviderEnabled(it) }.getOrDefault(false) }
        if (provider == null || android.os.Build.VERSION.SDK_INT < 30) {
            return done(last?.let { mapOf("lat" to it.latitude, "lon" to it.longitude) })
        }
        var finished = false
        val timeout = android.os.Handler(android.os.Looper.getMainLooper())
        val finish = { v: Map<String, Double>? ->
            if (!finished) { finished = true; done(v) }
        }
        timeout.postDelayed({ finish(last?.let { mapOf("lat" to it.latitude, "lon" to it.longitude) }) }, 8000)
        lm.getCurrentLocation(provider, null, mainExecutor) { loc ->
            finish(loc?.let { mapOf("lat" to it.latitude, "lon" to it.longitude) }
                ?: last?.let { mapOf("lat" to it.latitude, "lon" to it.longitude) })
        }
    }

    private fun hasPermission(p: String): Boolean =
        ContextCompat.checkSelfPermission(this, p) ==
            PackageManager.PERMISSION_GRANTED

    private fun accessStatus(): Map<String, Boolean> = mapOf(
        "notification_listener" to
            VyuanNotificationListener.isAccessEnabled(this),
        "microphone" to hasPermission(android.Manifest.permission.RECORD_AUDIO),
        "sms" to hasPermission(android.Manifest.permission.SEND_SMS),
        "phone_state" to hasPermission(android.Manifest.permission.READ_PHONE_STATE),
        // with on-demand mode the service is off by design — that is not "missing"
        "accessibility_screen_control" to (VyuanAccessibilityService.isEnabled(this) ||
            com.example.vyuan_agent.services.ScreenControl.available(this)),
        "call_phone" to hasPermission(android.Manifest.permission.CALL_PHONE),
        "answer_calls" to hasPermission(android.Manifest.permission.ANSWER_PHONE_CALLS),
        "call_log" to hasPermission(android.Manifest.permission.READ_CALL_LOG),
        "payment_auto_off_ready" to PaymentGuard.canToggle(this),
        "do_not_disturb_access" to com.example.vyuan_agent.services.CallControl.hasDndAccess(this),
    )
}
