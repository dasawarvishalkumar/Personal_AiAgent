package com.example.vyuan_agent.services

import android.accessibilityservice.AccessibilityService
import android.graphics.Color
import android.graphics.PixelFormat
import android.animation.ObjectAnimator
import android.animation.ValueAnimator
import android.graphics.drawable.GradientDrawable
import android.view.MotionEvent
import android.view.animation.LinearInterpolator
import android.widget.FrameLayout
import android.widget.ImageView
import android.os.Handler
import android.os.Looper
import android.view.Gravity
import android.view.View
import android.view.WindowManager
import android.widget.Button
import android.widget.LinearLayout
import android.widget.TextView

/**
 * On-screen UI drawn above every app by the accessibility service
 * (TYPE_ACCESSIBILITY_OVERLAY — needs no extra permission):
 *  - a "vyuan is working · Stop" pill, so the user always sees and can stop it;
 *  - an Allow/Cancel card for risky taps (Send, Pay, Delete…).
 * The model cannot see or tap these: they live outside the app window that
 * screen_read inspects.
 */
/**
 * vyuan's own "Siri orb": the peacock-feather sphere, alive.
 *  - breathes gently all the time and swells with your voice (level 0..1);
 *  - listening: sound-ripples radiate out from it;
 *  - thinking (transcribing / planning): a light arc circles it;
 *  - working: a steady glow.
 */
private class OrbView(ctx: android.content.Context) : View(ctx) {
    @Volatile var level = 0f
    var mode = "working"

    private var t = 0f
    private var smooth = 0f
    private val art: android.graphics.drawable.Drawable? = loadArt(ctx)
    private val glow = android.graphics.Paint(android.graphics.Paint.ANTI_ALIAS_FLAG)
    private val ring = android.graphics.Paint(android.graphics.Paint.ANTI_ALIAS_FLAG).also {
        it.style = android.graphics.Paint.Style.STROKE
    }
    private val rim = android.graphics.Paint(android.graphics.Paint.ANTI_ALIAS_FLAG).also {
        it.style = android.graphics.Paint.Style.STROKE
        it.color = Color.argb(70, 255, 255, 255)
    }
    private val clip = android.graphics.Path()
    private val anim = ValueAnimator.ofFloat(0f, 1f).apply {
        duration = 2400
        repeatCount = ValueAnimator.INFINITE
        interpolator = LinearInterpolator()
        addUpdateListener { t = it.animatedValue as Float; invalidate() }
    }

    private fun loadArt(c: android.content.Context): android.graphics.drawable.Drawable? = try {
        if (android.os.Build.VERSION.SDK_INT >= 28) {
            val src = android.graphics.ImageDecoder.createSource(c.resources, com.example.vyuan_agent.R.raw.vyuan_orb)
            android.graphics.ImageDecoder.decodeDrawable(src).also {
                if (it is android.graphics.drawable.AnimatedImageDrawable) {
                    it.repeatCount = android.graphics.drawable.AnimatedImageDrawable.REPEAT_INFINITE
                }
            }
        } else {
            android.graphics.drawable.BitmapDrawable(
                c.resources,
                android.graphics.BitmapFactory.decodeResource(c.resources, com.example.vyuan_agent.R.raw.vyuan_orb),
            )
        }
    } catch (_: Throwable) { null }

    override fun onAttachedToWindow() {
        super.onAttachedToWindow()
        (art as? android.graphics.drawable.AnimatedImageDrawable)?.start()
        anim.start()
    }

    override fun onDetachedFromWindow() {
        anim.cancel()
        (art as? android.graphics.drawable.AnimatedImageDrawable)?.stop()
        super.onDetachedFromWindow()
    }

    override fun onDraw(c: android.graphics.Canvas) {
        val cx = width / 2f
        val cy = height / 2f
        val base = minOf(width, height) / 2f * 0.50f // everything (glow, ripples) stays inside the view, so nothing is cut into a square
        val tau = (2 * Math.PI).toFloat()

        // ease towards the live voice level; add a gentle idle pulse so it never looks frozen
        val target = if (mode == "listening") maxOf(level, 0.18f + 0.12f * kotlin.math.sin(t * tau * 2)) else 0.12f
        smooth += (target - smooth) * 0.25f
        val breathe = 0.03f * kotlin.math.sin(t * tau)
        val r = base * (1f + breathe + 0.16f * smooth)

        // halo
        val haloR = r * (1.55f + 0.35f * smooth)
        glow.shader = android.graphics.RadialGradient(
            cx, cy, haloR,
            intArrayOf(Color.argb((110 + 100 * smooth).toInt().coerceAtMost(220), 108, 92, 255), Color.TRANSPARENT),
            floatArrayOf(0.35f, 1f), android.graphics.Shader.TileMode.CLAMP,
        )
        c.drawCircle(cx, cy, haloR, glow)

        // listening: two sound ripples moving outward
        if (mode == "listening") {
            ring.strokeWidth = r * 0.07f
            for (k in 0..1) {
                val p = (t * 1.0f + k * 0.5f) % 1f
                ring.color = Color.argb(((1f - p) * 150).toInt(), 124, 224, 255)
                c.drawCircle(cx, cy, r * (1.05f + 0.55f * p), ring)
            }
        }
        // thinking: a bright arc orbiting the sphere
        if (mode == "thinking") {
            ring.strokeWidth = r * 0.10f
            ring.shader = android.graphics.SweepGradient(
                cx, cy,
                intArrayOf(Color.TRANSPARENT, Color.argb(230, 124, 224, 255), Color.TRANSPARENT),
                floatArrayOf(0f, 0.25f, 0.5f),
            )
            c.save()
            c.rotate(t * 720f, cx, cy)
            c.drawCircle(cx, cy, r * 1.14f, ring)
            c.restore()
            ring.shader = null
        }

        // the sphere itself
        clip.reset()
        clip.addCircle(cx, cy, r, android.graphics.Path.Direction.CW)
        c.save()
        c.clipPath(clip)
        art?.setBounds((cx - r).toInt(), (cy - r).toInt(), (cx + r).toInt(), (cy + r).toInt())
        art?.draw(c)
        c.restore()
        rim.strokeWidth = r * 0.05f
        c.drawCircle(cx, cy, r, rim)
    }
}

class AgentOverlay(private val service: AccessibilityService) {

    private val wm = service.getSystemService(AccessibilityService.WINDOW_SERVICE) as WindowManager
    private val main = Handler(Looper.getMainLooper())
    private var pill: View? = null
    private var pillText: TextView? = null
    private var orb: OrbView? = null

    /** Live microphone level (0..1) so the orb swells with the user's voice. */
    fun setOrbLevel(v: Float) { orb?.level = v }
    private var card: View? = null
    private var cardTimeout: Runnable? = null

    private fun dp(v: Int) = (v * service.resources.displayMetrics.density).toInt()

    private fun params(gravity: Int, yDp: Int) = WindowManager.LayoutParams(
        WindowManager.LayoutParams.WRAP_CONTENT,
        WindowManager.LayoutParams.WRAP_CONTENT,
        WindowManager.LayoutParams.TYPE_ACCESSIBILITY_OVERLAY,
        WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE or
            WindowManager.LayoutParams.FLAG_NOT_TOUCH_MODAL or
            WindowManager.LayoutParams.FLAG_LAYOUT_IN_SCREEN,
        PixelFormat.TRANSLUCENT,
    ).apply {
        this.gravity = gravity
        y = dp(yDp)
    }

    private fun bg(color: Int, radiusDp: Int) = GradientDrawable().apply {
        setColor(color)
        cornerRadius = dp(radiusDp).toFloat()
    }

    fun showStatus(text: String) = main.post {
        if (pill == null) {
            val label = TextView(service).apply {
                setTextColor(Color.WHITE); textSize = 13f
                setShadowLayer(dp(3).toFloat(), 0f, dp(1).toFloat(), Color.BLACK) // readable with no backing
            }
            val stop = TextView(service).apply {
                this.text = "Stop"
                setTextColor(Color.parseColor("#FF8A80"))
                textSize = 14f
                typeface = android.graphics.Typeface.DEFAULT_BOLD
                gravity = Gravity.CENTER
                setPadding(dp(18), dp(8), dp(18), dp(8))
                // a clearly button-shaped outline: thick red border, dark glass fill
                background = GradientDrawable().apply {
                    setColor(Color.argb(150, 20, 14, 40))
                    setStroke(dp(3), Color.parseColor("#FF5252"))
                    cornerRadius = dp(20).toFloat()
                }
                setShadowLayer(dp(3).toFloat(), 0f, dp(1).toFloat(), Color.BLACK)
                setOnClickListener { AgentControl.requestStop() }
            }
            val row = LinearLayout(service).apply {
                orientation = LinearLayout.HORIZONTAL
                gravity = Gravity.CENTER_VERTICAL
                setPadding(dp(8), dp(2), dp(16), dp(2))
                // see-through black "glass" pill around the orb, fully rounded ends
                background = GradientDrawable().apply {
                    setColor(Color.argb(140, 0, 0, 0))
                    setStroke(dp(1), Color.argb(70, 255, 255, 255))
                    cornerRadius = dp(40).toFloat()
                }
                addView(
                    OrbView(service).also { orb = it },
                    LinearLayout.LayoutParams(dp(72), dp(72)).apply { rightMargin = dp(2) },
                )
                addView(label)
                addView(stop, LinearLayout.LayoutParams(
                    LinearLayout.LayoutParams.WRAP_CONTENT, LinearLayout.LayoutParams.WRAP_CONTENT,
                ).apply { leftMargin = dp(12) })
            }
            pillText = label
            pill = row
            try { wm.addView(row, params(Gravity.TOP or Gravity.CENTER_HORIZONTAL, 48)) }
            catch (_: Exception) { pill = null }
        }
        pillText?.text = "vyuan: $text"
        orb?.mode = when {
            text.startsWith("Listening") -> "listening"
            text.startsWith("Transcribing") || text.startsWith("Thinking") -> "thinking"
            else -> "working"
        }
    }

    fun hideStatus() = main.post {
        pill?.let { try { wm.removeView(it) } catch (_: Exception) {} }
        pill = null; pillText = null; orb = null
    }

    /** Ask the user; [done] gets true only on an explicit Allow. Auto-denies after 60 s. */
    fun confirm(title: String, detail: String, done: (Boolean) -> Unit) = main.post {
        dismissCard()
        var answered = false
        fun answer(ok: Boolean) {
            if (answered) return
            answered = true
            dismissCard()
            done(ok)
        }
        val t = TextView(service).apply {
            text = title; setTextColor(Color.WHITE); textSize = 16f
        }
        val d = TextView(service).apply {
            text = detail; setTextColor(Color.parseColor("#C9C6E6")); textSize = 13f
            setPadding(0, dp(4), 0, dp(10))
        }
        val cancel = Button(service).apply {
            text = "Cancel"; setOnClickListener { answer(false) }
        }
        val allow = Button(service).apply {
            text = "Allow"; setOnClickListener { answer(true) }
        }
        val buttons = LinearLayout(service).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.END
            addView(cancel); addView(allow)
        }
        val box = LinearLayout(service).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(dp(18), dp(14), dp(18), dp(10))
            background = bg(Color.parseColor("#F2241F3D"), 18)
            minimumWidth = (service.resources.displayMetrics.widthPixels * 0.88).toInt()
            addView(t); addView(d); addView(buttons)
        }
        card = box
        try {
            wm.addView(box, params(Gravity.BOTTOM or Gravity.CENTER_HORIZONTAL, 96))
        } catch (_: Exception) { card = null; done(false); return@post }
        cardTimeout = Runnable { answer(false) }.also { main.postDelayed(it, 60_000) }
    }

    private fun dismissCard() {
        cardTimeout?.let { main.removeCallbacks(it) }
        cardTimeout = null
        card?.let { try { wm.removeView(it) } catch (_: Exception) {} }
        card = null
    }

    // ------------------------------------------------------------------ floating bubble

    private var bubble: FrameLayout? = null
    private var bubbleParams: WindowManager.LayoutParams? = null
    private var bubbleAnim: ObjectAnimator? = null
    private var bubbleState = "idle"

    private val prefs get() = service.getSharedPreferences("vyuan_bubble", android.content.Context.MODE_PRIVATE)

    private fun bubbleColors(state: String) = when (state) {
        "listening" -> intArrayOf(Color.parseColor("#F472B6"), Color.parseColor("#7C6CFF"))
        "working" -> intArrayOf(Color.parseColor("#22D3EE"), Color.parseColor("#5B6CFF"))
        else -> intArrayOf(Color.parseColor("#7C6CFF"), Color.parseColor("#22D3EE"))
    }

    /** vyuan's always-on-top button. Tap = start/stop listening; drag to move. */
    fun showBubble() = main.post {
        if (bubble != null) return@post
        val size = dp(56)
        val view = FrameLayout(service).apply {
            background = GradientDrawable(
                GradientDrawable.Orientation.TL_BR, bubbleColors("idle"),
            ).apply { shape = GradientDrawable.OVAL }
            elevation = dp(8).toFloat()
            alpha = 0.92f
            val icon = ImageView(service).apply {
                setImageResource(android.R.drawable.ic_btn_speak_now)
                setColorFilter(Color.WHITE)
                setPadding(dp(15), dp(15), dp(15), dp(15))
            }
            addView(icon, FrameLayout.LayoutParams(size, size))
            contentDescription = "vyuan assistant"
        }
        val lp = WindowManager.LayoutParams(
            size, size,
            WindowManager.LayoutParams.TYPE_ACCESSIBILITY_OVERLAY,
            WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE or
                WindowManager.LayoutParams.FLAG_NOT_TOUCH_MODAL or
                WindowManager.LayoutParams.FLAG_LAYOUT_NO_LIMITS,
            PixelFormat.TRANSLUCENT,
        ).apply {
            gravity = Gravity.TOP or Gravity.START
            val dm = service.resources.displayMetrics
            x = prefs.getInt("x", dm.widthPixels - size - dp(8))
            y = prefs.getInt("y", (dm.heightPixels * 0.55).toInt())
        }
        bubbleParams = lp

        val slop = dp(8)
        var downX = 0f; var downY = 0f; var startX = 0; var startY = 0; var moved = false
        view.setOnTouchListener { v, e ->
            when (e.actionMasked) {
                MotionEvent.ACTION_DOWN -> {
                    downX = e.rawX; downY = e.rawY; startX = lp.x; startY = lp.y; moved = false
                    v.animate().scaleX(0.92f).scaleY(0.92f).setDuration(80).start()
                }
                MotionEvent.ACTION_MOVE -> {
                    val dx = e.rawX - downX; val dy = e.rawY - downY
                    if (!moved && (kotlin.math.abs(dx) > slop || kotlin.math.abs(dy) > slop)) moved = true
                    if (moved) {
                        lp.x = (startX + dx).toInt(); lp.y = (startY + dy).toInt()
                        try { wm.updateViewLayout(v, lp) } catch (_: Exception) {}
                    }
                }
                MotionEvent.ACTION_UP, MotionEvent.ACTION_CANCEL -> {
                    v.animate().scaleX(1f).scaleY(1f).setDuration(120).start()
                    if (moved) snapBubble(v, lp, size)
                    else if (e.actionMasked == MotionEvent.ACTION_UP) AgentControl.bubbleTapped(service)
                }
            }
            true
        }
        try { wm.addView(view, lp); bubble = view } catch (_: Exception) { bubble = null; return@post }
        setBubbleState(bubbleState)
    }

    /** Glide to the nearest screen edge and remember the spot. */
    private fun snapBubble(v: View, lp: WindowManager.LayoutParams, size: Int) {
        val dm = service.resources.displayMetrics
        val targetX = if (lp.x + size / 2 < dm.widthPixels / 2) dp(4) else dm.widthPixels - size - dp(4)
        val targetY = lp.y.coerceIn(dp(40), dm.heightPixels - size - dp(60))
        ValueAnimator.ofInt(lp.x, targetX).apply {
            duration = 180
            addUpdateListener {
                lp.x = it.animatedValue as Int
                lp.y = targetY
                try { wm.updateViewLayout(v, lp) } catch (_: Exception) {}
            }
            addListener(object : android.animation.AnimatorListenerAdapter() {
                override fun onAnimationEnd(a: android.animation.Animator) {
                    prefs.edit().putInt("x", lp.x).putInt("y", lp.y).apply()
                }
            })
            start()
        }
    }

    fun setBubbleState(state: String) = main.post {
        bubbleState = state
        val v = bubble ?: return@post
        (v.background as? GradientDrawable)?.colors = bubbleColors(state)
        bubbleAnim?.cancel()
        v.scaleX = 1f; v.scaleY = 1f; v.alpha = 0.92f
        bubbleAnim = when (state) {
            "listening" -> ObjectAnimator.ofFloat(v, View.SCALE_X, 1f, 1.14f).apply {
                // pulse both axes together
                addUpdateListener { v.scaleY = v.scaleX }
                duration = 520; repeatMode = ValueAnimator.REVERSE
                repeatCount = ValueAnimator.INFINITE; start()
            }
            "working" -> ObjectAnimator.ofFloat(v, View.ALPHA, 0.95f, 0.5f).apply {
                duration = 700; repeatMode = ValueAnimator.REVERSE
                repeatCount = ValueAnimator.INFINITE; interpolator = LinearInterpolator(); start()
            }
            else -> null
        }
    }

    fun hideBubble() = main.post {
        bubbleAnim?.cancel(); bubbleAnim = null
        bubble?.let { try { wm.removeView(it) } catch (_: Exception) {} }
        bubble = null
    }

    fun hideAll() {
        main.post { dismissCard() }
        hideStatus() // the bubble is separate: Stop must not remove it
    }
}
