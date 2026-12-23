package com.example.vyuan_agent.services

import android.content.Context
import android.media.AudioFormat
import android.media.AudioRecord
import android.media.MediaRecorder
import android.os.Handler
import android.os.PowerManager
import android.os.Looper
import android.util.Log
import org.json.JSONObject
import org.vosk.Model
import org.vosk.Recognizer
import java.io.File
import java.io.FileOutputStream

/**
 * Always-on "hey buddy" spotter.
 *
 * Android's SpeechRecognizer can't listen continuously: every session ends
 * after a few seconds of silence, and every restart beeps and flickers the
 * mic indicator. This keeps ONE AudioRecord stream open and runs a small
 * offline Vosk model constrained to a tiny grammar (wake phrases + "[unk]"),
 * so it is silent, cheap, and never "sleeps". Nothing leaves the phone.
 *
 * The command that follows the wake word is captured by the normal
 * recognizer (accurate, end-of-speech aware) after [stop] releases the mic.
 */
object WakeWordEngine {
    private const val TAG = "WakeWord"
    private const val SAMPLE_RATE = 16000
    private const val MODEL_ASSET = "vosk-model"

    // The wake phrase is "hey buddy". Both words are in the model's vocabulary
    // and the grammar is tiny, so it is fast and accurate. Only a *final*
    // result counts (partials flicker and cause false triggers).
    private val WAKE = Regex("\\b(?:hey|hay|hi|okay|ok)\\s+(?:buddy|body)\\b")

    private const val GRAMMAR =
        """["hey buddy","hi buddy","hay buddy","okay buddy","hey body","[unk]"]"""

    private val main = Handler(Looper.getMainLooper())
    @Volatile private var thread: Thread? = null
    @Volatile private var running = false
    // Each start() gets a number. A thread that is slow to shut down must never
    // touch the state of the engine that replaced it (that race made the mic
    // randomly "busy" or silent for the next listener).
    @Volatile private var gen = 0
    private var model: Model? = null

    fun isRunning() = running

    /** Starts listening; [onWake] runs on the main thread, once, then the engine stops. */
    // What the app last asked for, so a call can pause us and give it back after.
    @Volatile private var wanted = false
    @Volatile private var suspended = false
    private var savedCtx: Context? = null
    private var savedWake: (() -> Unit)? = null
    private var savedFail: ((String) -> Unit)? = null

    fun isSuspended() = suspended

    /** Another app is in a call: let go of the microphone (kept "wanted"). */
    fun suspendForCall() {
        suspended = true
        halt()
    }

    /** The call is over: listen again if the app still wants the wake word. */
    fun resumeAfterCall() {
        suspended = false
        val c = savedCtx; val w = savedWake; val f = savedFail
        if (wanted && c != null && w != null && f != null) start(c, w, f)
    }

    @Synchronized
    fun start(ctx: Context, onWake: () -> Unit, onFail: (String) -> Unit) {
        wanted = true
        savedCtx = ctx.applicationContext; savedWake = onWake; savedFail = onFail
        if (suspended) return // a call is in progress; resumeAfterCall() will start us
        if (running) return
        // A previous engine may still be letting go of the microphone.
        val old = thread
        if (old != null && old.isAlive && old !== Thread.currentThread()) {
            try { old.join(2500) } catch (_: InterruptedException) {}
        }
        running = true
        val my = ++gen
        val app = ctx.applicationContext
        val t = Thread({ loop(app, my, onWake, onFail) }, "vyuan-wake")
        thread = t
        t.start()
    }

    /** Stops and waits for the mic to be released. */
    fun stop() {
        wanted = false
        halt()
    }

    @Synchronized
    private fun halt() {
        running = false
        gen++ // retire the running thread: it exits and stops touching shared state
        val t = thread
        thread = null
        if (t != null && t !== Thread.currentThread()) {
            try {
                t.join(3000)
                if (t.isAlive) { t.interrupt(); t.join(1000) }
            } catch (_: InterruptedException) {}
        }
    }

    private fun loop(app: Context, my: Int, onWake: () -> Unit, onFail: (String) -> Unit) {
        var woke = false
        var rec: AudioRecord? = null
        var recognizer: Recognizer? = null
        var wakeLock: PowerManager.WakeLock? = null
        try {
            // "Always on": keep the CPU awake enough to hear you with the screen off.
            val always = app.getSharedPreferences("FlutterSharedPreferences", Context.MODE_PRIVATE)
                .getBoolean("flutter.always_on_listening", true)
            if (always) {
                wakeLock = (app.getSystemService(Context.POWER_SERVICE) as PowerManager)
                    .newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "vyuan:wake").also {
                        it.setReferenceCounted(false)
                        it.acquire()
                    }
            }
            val m = model ?: Model(ensureModel(app)).also { model = it }
            recognizer = Recognizer(m, SAMPLE_RATE.toFloat(), GRAMMAR)

            // Which microphone? (phone mic, speakerphone-mode mic, or a headset mic)
            val cfgs = MicRouter.ordered(app)
            if (cfgs.isEmpty()) throw IllegalStateException("no microphone available")
            // Only guess when nothing was tested/chosen: with a saved result (or a
            // fixed choice) trust it — a noise-gated mic in a quiet room is not "dead".
            var watch = MicRouter.choice(app) == "auto" && MicRouter.best(app) == null &&
                cfgs.size > 1
            var switches = 0
            var idx = 0

            fun openAt(i: Int): AudioRecord {
                val cfg = cfgs[i]
                val r = MicRouter.open(app, cfg, SAMPLE_RATE)
                r.startRecording()
                MicRouter.active = cfg.key
                Log.i(TAG, "listening via ${cfg.key}")
                return r
            }
            // Skip any candidate that can't even be opened. If every one is busy
            // (another recorder is still letting go) wait a moment and go round again.
            var opened: AudioRecord? = null
            var lastErr: Throwable? = null
            for (round in 0 until 4) {
                idx = 0
                while (idx < cfgs.size && opened == null) {
                    try { opened = openAt(idx) } catch (e: Throwable) { lastErr = e; idx++ }
                }
                if (opened != null || running.not() || gen != my) break
                try { Thread.sleep(400L * (round + 1)) } catch (_: InterruptedException) { break }
            }
            rec = opened ?: throw (lastErr ?: IllegalStateException("microphone unavailable"))

            val buf = ShortArray(2000) // 125 ms
            var windowStart = System.currentTimeMillis()
            var windowPeak = 0

            // Low-power gate (the app-level stand-in for a hardware hotword chip):
            // the recognizer only runs while there is sound that could be speech.
            // In a quiet room it sleeps, using almost no CPU; a short pre-roll is
            // replayed when sound starts so the first word isn't lost.
            var floor = 2000.0
            var voiceUntil = 0L
            var idle = true
            val pre = java.util.ArrayDeque<ShortArray>()
            while (running && gen == my) {
                val r = rec ?: break
                val n = r.read(buf, 0, buf.size)
                if (n < 0) throw IllegalStateException("audio read failed ($n)")
                if (n == 0) continue

                // Dead-mic watchdog: ~4 s of pure digital silence means this path
                // delivers nothing — try the next one, one pass only (never loop).
                for (i in 0 until n) { val v = kotlin.math.abs(buf[i].toInt()); if (v > windowPeak) windowPeak = v }
                val now = System.currentTimeMillis()
                if (now - windowStart >= 4000) {
                    if (watch && windowPeak > 2) {
                        watch = false // this path carries sound — stay on it
                    } else if (watch) {
                        try { r.stop() } catch (_: Throwable) {}
                        r.release()
                        rec = null
                        MicRouter.release(app)
                        val giveUp = switches >= cfgs.size - 1
                        if (giveUp) { watch = false; idx = 0 } else { switches++; idx++ }
                        Log.w(TAG, "silent — ${if (giveUp) "no mic carried sound, staying on" else "trying"} ${cfgs[idx].key}")
                        var tries = 0
                        while (rec == null && tries < cfgs.size) {
                            try { rec = openAt(idx) } catch (_: Throwable) { idx = (idx + 1) % cfgs.size }
                            tries++
                        }
                        if (rec == null) throw IllegalStateException("microphone unavailable")
                    }
                    windowStart = now
                    windowPeak = 0
                }

                var sumSq = 0.0
                for (i in 0 until n) { val v = buf[i].toDouble(); sumSq += v * v }
                val rms = kotlin.math.sqrt(sumSq / n)
                floor = if (rms < floor) rms else floor + (rms - floor) * 0.01
                if (floor < 5.0) floor = 5.0
                val tNow = System.currentTimeMillis()
                if (rms > maxOf(floor * 2.2, 90.0)) voiceUntil = tNow + 1500
                if (tNow >= voiceUntil) {
                    pre.addLast(buf.copyOf(n))
                    if (pre.size > 4) pre.removeFirst()
                    idle = true
                    continue // nothing worth analysing
                }
                if (idle) {
                    recognizer.reset()
                    for (f in pre) recognizer.acceptWaveForm(f, f.size)
                    pre.clear()
                    idle = false
                }

                if (!recognizer.acceptWaveForm(buf, n)) continue
                val text = JSONObject(recognizer.result).optString("text")
                if (text.isNotEmpty() && WAKE.containsMatchIn(text)) {
                    Log.i(TAG, "wake: \"$text\"")
                    woke = true // announced only after the mic is released (see finally)
                    break
                }
            }
        } catch (e: Throwable) {
            Log.e(TAG, "engine failed", e)
            if (running && gen == my) {
                running = false
                main.post { onFail(e.message ?: e.javaClass.simpleName) }
            }
        } finally {
            try { rec?.stop() } catch (_: Throwable) {}
            try { rec?.release() } catch (_: Throwable) {}
            try { recognizer?.close() } catch (_: Throwable) {}
            if (gen == my || woke) MicRouter.release(app) // back to the normal audio mode
            try { wakeLock?.release() } catch (_: Throwable) {}
            if (gen == my) running = false
            // Only now is the microphone really free for the command recorder.
            if (woke) main.post(onWake)
        }
    }

    // --- model assets -> app storage (once) ---------------------------------

    private fun ensureModel(ctx: Context): String {
        val dir = File(ctx.filesDir, MODEL_ASSET)
        val marker = File(dir, ".complete")
        if (!marker.exists()) {
            dir.deleteRecursively()
            copyAssets(ctx, MODEL_ASSET, dir)
            marker.writeText("ok")
        }
        return dir.absolutePath
    }

    private fun copyAssets(ctx: Context, path: String, dest: File) {
        val children = ctx.assets.list(path) ?: emptyArray()
        if (children.isEmpty()) {
            dest.parentFile?.mkdirs()
            ctx.assets.open(path).use { i -> FileOutputStream(dest).use { o -> i.copyTo(o) } }
        } else {
            dest.mkdirs()
            for (c in children) copyAssets(ctx, "$path/$c", File(dest, c))
        }
    }
}
