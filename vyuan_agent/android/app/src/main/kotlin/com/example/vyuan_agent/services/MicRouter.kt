package com.example.vyuan_agent.services

import android.content.Context
import android.media.AudioDeviceInfo
import android.media.AudioFormat
import android.media.AudioManager
import android.media.AudioRecord
import android.media.MediaRecorder
import android.os.Build
import android.util.Log
import kotlin.math.abs
import kotlin.math.sqrt

/**
 * Chooses WHICH microphone vyuan listens through.
 *
 * Phones have more than one mic path. The normal path (VOICE_RECOGNITION on the
 * built-in mic) can be dead on a damaged phone while the *speakerphone* path —
 * the one used when you hold a call on speaker — still works. Android selects
 * that one through the audio mode (IN_COMMUNICATION + speaker on), not through
 * the app's recording call, so we switch the mode when that path is wanted.
 * Wired / USB / Bluetooth headset mics are used too.
 *
 *   key       what it is
 *   phone     built-in mic, normal path
 *   speaker   built-in mic, speakerphone-call path
 *   external  wired / USB / Bluetooth headset mic (if connected)
 *
 * Preference "flutter.mic_choice": auto | phone | speaker | external.
 * In auto, the wake listener walks the candidates and moves on from one that
 * only delivers digital silence (a dead mic).
 */
object MicRouter {
    private const val TAG = "MicRouter"

    data class Cfg(
        val key: String,
        val label: String,
        val source: Int,
        val comm: Boolean,
        val speaker: Boolean,
        val device: AudioDeviceInfo?,
    )

    /** The path the wake listener is using right now. */
    @Volatile var active: String = "phone"

    private var applied = false
    private var prevMode = AudioManager.MODE_NORMAL
    private var prevSpeaker = false

    private fun am(ctx: Context) = ctx.getSystemService(Context.AUDIO_SERVICE) as AudioManager

    private fun isBluetooth(d: AudioDeviceInfo) =
        d.type == AudioDeviceInfo.TYPE_BLUETOOTH_SCO ||
            (Build.VERSION.SDK_INT >= 31 && d.type == AudioDeviceInfo.TYPE_BLE_HEADSET)

    private fun isExternal(d: AudioDeviceInfo) =
        d.type == AudioDeviceInfo.TYPE_WIRED_HEADSET ||
            d.type == AudioDeviceInfo.TYPE_USB_HEADSET ||
            d.type == AudioDeviceInfo.TYPE_USB_DEVICE ||
            d.type == AudioDeviceInfo.TYPE_USB_ACCESSORY ||
            isBluetooth(d)

    /**
     * Wired / USB mics are always eligible. A Bluetooth mic (headset, smartwatch)
     * is used only when asked for — a fixed "external" choice — never for the idle
     * "hey buddy" listener, which would otherwise hold the watch's audio link open
     * all day and push phone audio onto the low-quality call profile.
     */
    fun externalInput(ctx: Context): AudioDeviceInfo? {
        val allowBt = choice(ctx) == "external"
        return am(ctx).getDevices(AudioManager.GET_DEVICES_INPUTS)
            .firstOrNull { isExternal(it) && (allowBt || !isBluetooth(it)) }
    }

    fun choice(ctx: Context): String =
        ctx.getSharedPreferences("FlutterSharedPreferences", Context.MODE_PRIVATE)
            .getString("flutter.mic_choice", "auto") ?: "auto"

    private fun phone(ctx: Context) = Cfg(
        "phone", "Phone microphone", MediaRecorder.AudioSource.VOICE_RECOGNITION,
        comm = false, speaker = false,
        device = am(ctx).getDevices(AudioManager.GET_DEVICES_INPUTS)
            .firstOrNull { it.type == AudioDeviceInfo.TYPE_BUILTIN_MIC },
    )

    private fun plain(key: String, label: String, source: Int) =
        Cfg(key, label, source, comm = false, speaker = false, device = null)

    private fun viaSpeaker(key: String, label: String, source: Int) =
        Cfg(key, label, source, comm = true, speaker = true, device = null)

    private fun external(ctx: Context): Cfg? {
        val d = externalInput(ctx) ?: return null
        val bt = isBluetooth(d)
        return Cfg(
            "external", "External mic (${d.productName})",
            if (bt) MediaRecorder.AudioSource.VOICE_COMMUNICATION
            else MediaRecorder.AudioSource.VOICE_RECOGNITION,
            comm = bt, speaker = false, device = d,
        )
    }

    /** Every path that could work on this phone right now, best guess first. */
    fun candidates(ctx: Context): List<Cfg> = listOfNotNull(
        external(ctx),
        phone(ctx),
        plain("mic", "Phone mic (standard)", MediaRecorder.AudioSource.MIC),
        plain("camcorder", "Second phone mic (camera)", MediaRecorder.AudioSource.CAMCORDER),
        // The speakerphone-call route. Different phones expose the working mic
        // through different sources there, so each is offered.
        viaSpeaker("speaker", "Speaker-mode mic", MediaRecorder.AudioSource.VOICE_COMMUNICATION),
        viaSpeaker("speakermic", "Speaker-mode mic (standard)", MediaRecorder.AudioSource.MIC),
        viaSpeaker("speakercam", "Speaker-mode mic (camera)", MediaRecorder.AudioSource.CAMCORDER),
    )

    /** The path "Test microphones" found best (saved by the app). */
    fun best(ctx: Context): String? =
        ctx.getSharedPreferences("FlutterSharedPreferences", Context.MODE_PRIVATE)
            .getString("flutter.mic_best", null)

    /** What to try, in order, for the user's setting. */
    fun ordered(ctx: Context): List<Cfg> {
        val all = candidates(ctx)
        return when (val c = choice(ctx)) {
            "auto" -> {
                val b = best(ctx)
                // headset first, then the tested-best path, then the rest in order
                all.filter { it.key == "external" } +
                    all.filter { it.key != "external" }.sortedBy { if (it.key == b) 0 else 1 }
            }
            else -> all.filter { it.key == c }.ifEmpty { all.take(1) } // e.g. headset unplugged
        }
    }

    // ------------------------------------------------------------ audio routing

    @Synchronized
    fun apply(ctx: Context, cfg: Cfg) {
        release(ctx)
        if (!cfg.comm) return
        val a = am(ctx)
        prevMode = a.mode
        @Suppress("DEPRECATION")
        prevSpeaker = a.isSpeakerphoneOn
        applied = true // before the mode flips, so CallGuard knows the change is ours
        a.mode = AudioManager.MODE_IN_COMMUNICATION
        try {
            if (cfg.speaker) {
                if (Build.VERSION.SDK_INT >= 31) {
                    val sp = a.availableCommunicationDevices
                        .firstOrNull { it.type == AudioDeviceInfo.TYPE_BUILTIN_SPEAKER }
                    if (sp != null) a.setCommunicationDevice(sp)
                    else @Suppress("DEPRECATION") { a.isSpeakerphoneOn = true }
                } else {
                    @Suppress("DEPRECATION")
                    a.isSpeakerphoneOn = true
                }
            } else if (cfg.device != null && Build.VERSION.SDK_INT >= 31) {
                a.availableCommunicationDevices
                    .firstOrNull { it.id == cfg.device.id }
                    ?.let { a.setCommunicationDevice(it) }
            }
        } catch (e: Exception) {
            Log.w(TAG, "route failed: ${e.message}")
        }
    }

    @Synchronized
    fun release(ctx: Context) {
        if (!applied) return
        applied = false
        val a = am(ctx)
        try {
            if (Build.VERSION.SDK_INT >= 31) a.clearCommunicationDevice()
            @Suppress("DEPRECATION")
            a.isSpeakerphoneOn = prevSpeaker
            a.mode = prevMode
        } catch (e: Exception) {
            Log.w(TAG, "restore failed: ${e.message}")
        }
    }

    /** Opens a recorder on [cfg] (routing applied). Caller starts/stops/releases it. */
    fun open(ctx: Context, cfg: Cfg, rate: Int): AudioRecord {
        apply(ctx, cfg)
        val min = AudioRecord.getMinBufferSize(
            rate, AudioFormat.CHANNEL_IN_MONO, AudioFormat.ENCODING_PCM_16BIT,
        )
        val rec = AudioRecord(
            cfg.source, rate, AudioFormat.CHANNEL_IN_MONO, AudioFormat.ENCODING_PCM_16BIT,
            maxOf(min, 8000) * 2,
        )
        if (cfg.device != null && !cfg.comm) {
            try { rec.preferredDevice = cfg.device } catch (_: Exception) {}
        }
        if (rec.state != AudioRecord.STATE_INITIALIZED) {
            rec.release()
            release(ctx)
            throw IllegalStateException("${cfg.label} unavailable")
        }
        return rec
    }

    // ------------------------------------------------------------ Bluetooth (watch / headset) route

    private var btRouted = false

    /** True while vyuan itself put the phone into a call-like audio mode. */
    fun isOurs() = applied || btRouted
    private var btPrevMode = AudioManager.MODE_NORMAL

    /**
     * Brings up the Bluetooth headset/watch audio link for recording, and waits
     * for it. Blocking (up to [waitMs]) — call from a worker thread.
     * MUST be paired with [releaseBluetooth]: a lingering "virtual call" makes
     * Android refuse the watch's voice button ("audio mode not idle").
     */
    @Synchronized
    fun routeBluetooth(ctx: Context, waitMs: Long = 2500): Boolean {
        val a = am(ctx)
        if (!btRouted) btPrevMode = a.mode
        btRouted = true
        a.mode = AudioManager.MODE_IN_COMMUNICATION
        var asked = false
        try {
            if (Build.VERSION.SDK_INT >= 31) {
                val bt = a.availableCommunicationDevices.firstOrNull { isBluetooth(it) }
                if (bt != null) asked = a.setCommunicationDevice(bt)
            }
            if (!asked) {
                @Suppress("DEPRECATION") a.startBluetoothSco()
                @Suppress("DEPRECATION") run { a.isBluetoothScoOn = true }
            }
        } catch (e: Exception) {
            Log.w(TAG, "bluetooth route failed: ${e.message}")
        }
        val end = System.currentTimeMillis() + waitMs
        while (System.currentTimeMillis() < end) {
            val up = if (Build.VERSION.SDK_INT >= 31 && asked)
                a.communicationDevice?.let { isBluetooth(it) } == true
            else @Suppress("DEPRECATION") a.isBluetoothScoOn
            if (up) { Thread.sleep(350); return true } // let the link settle
            Thread.sleep(80)
        }
        return asked
    }

    /** Tears the Bluetooth link down so the watch's button works again. */
    @Synchronized
    fun releaseBluetooth(ctx: Context) {
        val a = am(ctx)
        // never touch a real call's audio
        if (a.mode == AudioManager.MODE_IN_CALL || a.mode == AudioManager.MODE_RINGTONE) return
        try {
            if (Build.VERSION.SDK_INT >= 31) a.clearCommunicationDevice()
            @Suppress("DEPRECATION") a.stopBluetoothSco()
            @Suppress("DEPRECATION") run { a.isBluetoothScoOn = false }
            if (btRouted) a.mode = btPrevMode
        } catch (e: Exception) {
            Log.w(TAG, "bluetooth release failed: ${e.message}")
        }
        btRouted = false
    }

    // ------------------------------------------------------------ test

    /**
     * Listens to each candidate for [ms] and reports how loud it heard you.
     * Run while the user speaks; the working mic shows a clear level while a
     * dead one stays at (near) zero. Blocking — call from a worker thread.
     */
    fun probe(ctx: Context, ms: Int): List<Map<String, Any>> {
        val out = ArrayList<Map<String, Any>>()
        for (cfg in candidates(ctx)) {
            var peak = 0
            var sumSq = 0.0
            var count = 0L
            var ok = true
            try {
                val rec = open(ctx, cfg, 16000)
                try {
                    rec.startRecording()
                    val buf = ShortArray(1600)
                    val end = System.currentTimeMillis() + ms
                    while (System.currentTimeMillis() < end) {
                        val n = rec.read(buf, 0, buf.size)
                        if (n <= 0) continue
                        for (i in 0 until n) {
                            val v = abs(buf[i].toInt())
                            if (v > peak) peak = v
                            sumSq += v.toDouble() * v
                        }
                        count += n
                    }
                } finally {
                    try { rec.stop() } catch (_: Exception) {}
                    rec.release()
                }
            } catch (e: Exception) {
                ok = false
                Log.w(TAG, "probe ${cfg.key}: ${e.message}")
            } finally {
                release(ctx)
            }
            val rms = if (count > 0) sqrt(sumSq / count) else 0.0
            out.add(
                mapOf(
                    "key" to cfg.key,
                    "label" to cfg.label,
                    "peak" to peak / 32768.0,
                    "rms" to rms / 32768.0,
                    "ok" to ok,
                ),
            )
        }
        return out
    }
}
