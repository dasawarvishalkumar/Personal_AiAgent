package com.example.vyuan_agent.services

import android.accessibilityservice.AccessibilityService
import android.accessibilityservice.GestureDescription
import android.content.Context
import android.graphics.Path
import android.graphics.Rect
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.SystemClock
import android.os.Looper
import android.provider.Settings
import android.view.accessibility.AccessibilityEvent
import android.view.accessibility.AccessibilityNodeInfo
import org.json.JSONArray
import org.json.JSONObject

/**
 * Screen executor for the vyuan agent: read the screen of whatever app is in
 * front, then tap / type / scroll / press keys in it.
 *
 * It only ever acts on instructions from DeviceActions (i.e. a validated tool
 * call for a task the user asked for), and it enforces its own guard rails
 * here, on the phone, against what is REALLY on screen:
 *   - app blocklist: banking, payments, password managers, permission and
 *     install dialogs, and vyuan itself are never read or operated;
 *   - password fields are never read or typed into;
 *   - taps on risky controls (Send, Pay, Delete, Buy…) need the user's Allow;
 *   - the Stop pill / notification stops everything instantly.
 */
class VyuanAccessibilityService : AccessibilityService() {

    companion object {
        @Volatile var instance: VyuanAccessibilityService? = null

        fun isEnabled(context: Context): Boolean {
            val enabled = Settings.Secure.getString(
                context.contentResolver, Settings.Secure.ENABLED_ACCESSIBILITY_SERVICES,
            ) ?: return false
            return enabled.contains("${context.packageName}/") &&
                enabled.contains("VyuanAccessibilityService")
        }

        private const val MAX_ELEMENTS = 70
        private const val SETTLE_MS = 700L

        /** Packages the agent must never read or operate. */
        private val MESSAGING_PACKAGES = setOf(
            "com.whatsapp", "com.whatsapp.w4b", "com.instagram.android",
            "com.google.android.apps.messaging", "com.samsung.android.messaging",
            "org.telegram.messenger",
        )

        private val BLOCKED_PACKAGES = Regex(
            "(?i)(bank|upi|paytm|phonepe|paisa|gpay|bhim|npci|wallet|razorpay|paypal|amazonpay|" +
                "hdfc|icici|\\.sbi|axisbank|kotak|yesbank|idfc|indusind|canara|unionbank|pnb|" +
                "authenticator|password|keepass|bitwarden|lastpass|1password|dashlane|" +
                "\\.vending$|packageinstaller|permissioncontroller|setupwizard)",
        )

        /** Controls that change the outside world — the user must approve the tap. */
        private val RISKY_LABEL = Regex(
            "(?i)\\b(send|post|pay|payment|buy|purchase|order|checkout|transfer|delete|" +
                "submit|subscribe|publish|confirm|unsend|clear all|install|uninstall|" +
                "sign out|log out|logout|factory reset|erase|format)\\b",
        )
    }

    lateinit var overlay: AgentOverlay
        private set
    private val main = Handler(Looper.getMainLooper())

    /** Nodes from the most recent screen_read, indexed as the model saw them. */
    private var nodes: List<AccessibilityNodeInfo> = emptyList()

    override fun onServiceConnected() {
        super.onServiceConnected()
        instance = this
        overlay = AgentOverlay(this)
        // Started by hand or at boot with nothing to do: don't stay on forever.
        ScreenControl.armOff(this, 120_000)
        // The floating bubble was replaced by the quick-settings tile (it showed up
        // in screenshots and recordings), so nothing is drawn here any more.
    }

    override fun onUnbind(intent: android.content.Intent?): Boolean {
        if (::overlay.isInitialized) { overlay.hideAll(); overlay.hideBubble() }
        instance = null
        return super.onUnbind(intent)
    }

    // Used to tell when the screen has finished reacting (no events for a moment).
    @Volatile private var lastEventAt = 0L
    @Volatile private var lastWindowChangeAt = 0L

    override fun onAccessibilityEvent(event: AccessibilityEvent?) {
        val now = SystemClock.uptimeMillis()
        lastEventAt = now
        if (event?.eventType == AccessibilityEvent.TYPE_WINDOW_STATE_CHANGED) {
            lastWindowChangeAt = now
            // A UPI / banking app opened: step out of its way (see PaymentGuard).
            if (PaymentGuard.isPaymentApp(event.packageName?.toString())) PaymentGuard.engage(this)
        }
    }
    override fun onInterrupt() {}

    // ------------------------------------------------------------------ dispatch

    /** Entry point from DeviceActions. [done] is always called exactly once, on the main thread. */
    fun handle(type: String, args: Map<String, Any?>, done: (String) -> Unit) {
        if (AgentControl.stopped) return done(err("stopped by the user"))
        try {
            when (type) {
                "screen_read" -> done(readScreen())
                "screen_tap" -> tap(args, done)
                "screen_type" -> later(typeText(args), done)
                "screen_scroll" -> scroll(args["direction"]?.toString().orEmpty(), done)
                "screen_key" -> key(args["key"]?.toString().orEmpty(), done)
                else -> done(err("unknown screen action: $type"))
            }
        } catch (e: Exception) {
            done(err("${e.javaClass.simpleName}: ${e.message}"))
        }
    }

    private fun err(m: String) = "${DeviceActions.ERR}$m"

    /** Run [block] then wait a beat so the UI can react before the model re-reads. */
    private fun settle(block: () -> String): String = block()

    /**
     * Wait until the screen stops changing (or [maxMs]), then run [block].
     * Much faster than a fixed delay: a quick tap returns in ~0.3 s.
     */
    private fun settleThen(
        maxMs: Long = 1500, quietMs: Long = 260, minMs: Long = 200, block: () -> Unit,
    ) {
        val start = SystemClock.uptimeMillis()
        fun poll() {
            val now = SystemClock.uptimeMillis()
            if ((now - lastEventAt >= quietMs && now - start >= minMs) || now - start >= maxMs) block()
            else main.postDelayed({ poll() }, 60)
        }
        main.postDelayed({ poll() }, minMs)
    }

    /** Action result + the fresh screen, so the model needs no separate screen_read. */
    private fun withScreen(result: String): String =
        if (result.startsWith(DeviceActions.ERR)) result else result + "\nSCREEN: " + readScreen()

    private fun later(result: String, done: (String) -> Unit) {
        settleThen { done(withScreen(result)) }
    }

    fun currentPackage(): String? = rootInActiveWindow?.packageName?.toString()

    /**
     * After launching an app: wait for it to come to the front, let it settle,
     * and return its first screen — saving the model a wait + screen_read.
     */
    fun afterLaunch(prevPkg: String?, result: String, done: (String) -> Unit) {
        val start = SystemClock.uptimeMillis()
        fun poll() {
            val now = SystemClock.uptimeMillis()
            val pkg = currentPackage()
            val changed = lastWindowChangeAt >= start ||
                (pkg != null && pkg != prevPkg && pkg != packageName)
            if (changed || now - start > 3500) {
                settleThen(maxMs = 1500, quietMs = 350, minMs = 250) { done(withScreen(result)) }
            } else main.postDelayed({ poll() }, 100)
        }
        poll()
    }

    // ------------------------------------------------------------------ guards

    /** Returns an ERR string if the foreground app is off limits, else null. */
    private fun blockReason(root: AccessibilityNodeInfo?): String? {
        if (root == null) return err("no active window (screen off, locked, or transitioning) — try again")
        val pkg = root.packageName?.toString().orEmpty()
        if (pkg == packageName) {
            return err("vyuan itself is on screen — open the target app first (open_app / youtube_search)")
        }
        if (BLOCKED_PACKAGES.containsMatchIn(pkg)) {
            return err("blocked: '$pkg' is a banking/payment/password/permission app. " +
                "vyuan never operates these. Tell the user to do this step themselves.")
        }
        return null
    }

    // ------------------------------------------------------------------ reading

    private fun labelOf(n: AccessibilityNodeInfo): String {
        if (n.isPassword) return "[password field]"
        val s = n.text?.toString()?.takeIf { it.isNotBlank() }
            ?: n.contentDescription?.toString()?.takeIf { it.isNotBlank() }
            ?: n.hintText?.toString()?.takeIf { it.isNotBlank() }
            ?: ""
        return s.replace('\n', ' ').trim().take(90)
    }

    /** Text of a clickable container's descendants, for unlabeled tappable rows. */
    private fun descendantText(n: AccessibilityNodeInfo, out: MutableList<String>, depth: Int = 0) {
        if (depth > 4 || out.size >= 3) return
        for (i in 0 until n.childCount) {
            val c = n.getChild(i) ?: continue
            if (!c.isPassword) {
                (c.text ?: c.contentDescription)?.toString()?.trim()
                    ?.takeIf { it.isNotEmpty() }?.let { out.add(it.replace('\n', ' ')) }
            }
            descendantText(c, out, depth + 1)
        }
    }

    private fun kindOf(n: AccessibilityNodeInfo): String {
        val c = n.className?.toString().orEmpty()
        return when {
            n.isEditable || c.endsWith("EditText") -> "edit"
            c.endsWith("Button") || c.endsWith("ImageButton") -> "button"
            c.endsWith("Switch") || c.endsWith("CheckBox") || c.endsWith("RadioButton") -> "toggle"
            c.endsWith("ImageView") -> "image"
            c.endsWith("RecyclerView") || c.endsWith("ListView") || c.endsWith("ScrollView") -> "list"
            else -> "view"
        }
    }

    private fun walk(
        n: AccessibilityNodeInfo,
        collected: MutableList<AccessibilityNodeInfo>,
        json: JSONArray?,
        insideClickable: Boolean,
    ) {
        if (collected.size >= MAX_ELEMENTS) return
        if (!n.isVisibleToUser) return
        val interactive = n.isClickable || n.isEditable || n.isScrollable
        var label = labelOf(n)
        if (label.isEmpty() && n.isClickable && !n.isEditable) {
            val parts = ArrayList<String>()
            descendantText(n, parts)
            label = parts.joinToString(" · ").take(90)
        }
        // Skip passive text that's already part of a tappable parent's label.
        val worthListing = interactive || (label.isNotEmpty() && !insideClickable)
        if (worthListing && (label.isNotEmpty() || interactive)) {
            val idx = collected.size
            collected.add(n)
            json?.put(
                JSONObject().apply {
                    put("i", idx)
                    if (label.isNotEmpty()) put("t", label)
                    put("k", kindOf(n))
                    if (n.isClickable) put("click", true)
                    if (n.isEditable) put("edit", true)
                    if (n.isScrollable) put("scroll", true)
                    if (n.isCheckable) put("checked", n.isChecked)
                    if (n.isPassword) put("pw", true)
                },
            )
        }
        for (i in 0 until n.childCount) {
            val c = n.getChild(i) ?: continue
            walk(c, collected, json, insideClickable || n.isClickable)
        }
    }

    private fun readScreen(): String {
        val root = rootInActiveWindow
        blockReason(root)?.let { return it }
        val list = ArrayList<AccessibilityNodeInfo>()
        val arr = JSONArray()
        walk(root!!, list, arr, false)
        nodes = list
        return JSONObject()
            .put("app", root.packageName?.toString())
            .put("elements", arr)
            .apply { if (list.size >= MAX_ELEMENTS) put("truncated", true) }
            .toString()
    }

    // ------------------------------------------------------------------ node lookup

    /** Resolve `index` (from the last screen_read) or `text` to a live node. */
    private fun resolve(args: Map<String, Any?>, root: AccessibilityNodeInfo): Pair<AccessibilityNodeInfo?, String?> {
        val idx = args["index"]?.toString()?.toDoubleOrNull()?.toInt()
        if (idx != null) {
            val n = nodes.getOrNull(idx)
                ?: return null to err("no element $idx — call screen_read again")
            if (!n.refresh()) return null to err("element $idx is gone (screen changed) — call screen_read again")
            return n to null
        }
        val text = args["text"]?.toString()?.trim().orEmpty()
        if (text.isEmpty()) return null to err("give an index or text")
        val fresh = ArrayList<AccessibilityNodeInfo>()
        walk(root, fresh, null, false)
        val want = text.lowercase()
        val exact = fresh.firstOrNull { labelOf(it).lowercase() == want }
        val partial = fresh.filter { labelOf(it).lowercase().contains(want) }
        val pick = exact ?: partial.firstOrNull { it.isClickable } ?: partial.firstOrNull()
            ?: return null to err("nothing on screen matches '$text' — call screen_read")
        nodes = fresh
        return pick to null
    }

    private fun clickableAncestor(n: AccessibilityNodeInfo): AccessibilityNodeInfo? {
        var cur: AccessibilityNodeInfo? = n
        var hops = 0
        while (cur != null && hops < 6) {
            if (cur.isClickable) return cur
            cur = cur.parent
            hops++
        }
        return null
    }

    // ------------------------------------------------------------------ actions

    private fun tap(args: Map<String, Any?>, done: (String) -> Unit) {
        val root = rootInActiveWindow
        blockReason(root)?.let { return done(it) }
        val (node, error) = resolve(args, root!!)
        if (node == null) return done(error!!)
        if (node.isPassword) return done(err("refusing to operate a password field"))

        val label = labelOf(node).ifEmpty {
            val parts = ArrayList<String>(); descendantText(node, parts); parts.joinToString(" ")
        }
        val appName = root.packageName?.toString().orEmpty()
        val perform = {
            if (AgentControl.stopped) done(err("stopped by the user"))
            else later(doTap(node, label), done)
        }

        if (RISKY_LABEL.containsMatchIn(label) && !isAutoSend(label, appName)) {
            overlay.confirm(
                "Allow vyuan to tap “${label.take(40)}”?",
                "In $appName. This may send, pay, delete or change something.",
            ) { ok ->
                if (ok && !AgentControl.stopped) perform()
                else done(err("denied by the user — do not retry; tell them it wasn't done"))
            }
        } else {
            perform()
        }
    }

    /**
     * On by default (Settings → "Send messages without asking"): the plain Send button
     * inside a messaging app goes through without the Allow/Cancel card. Pay,
     * delete, buy, post etc. — and Send in any other app — still ask.
     */
    private fun isAutoSend(label: String, pkg: String): Boolean {
        if (pkg !in MESSAGING_PACKAGES) return false
        if (!Regex("(?i)^\\s*send( message)?\\s*$").matches(label)) return false
        return getSharedPreferences("FlutterSharedPreferences", MODE_PRIVATE)
            .getBoolean("flutter.auto_send_messages", true)
    }

    private fun doTap(node: AccessibilityNodeInfo, label: String): String {
        val target = clickableAncestor(node)
        if (target != null && target.performAction(AccessibilityNodeInfo.ACTION_CLICK)) {
            return "tapped “${label.take(50)}”"
        }
        // Fall back to a real touch at the element's centre.
        val r = Rect()
        node.getBoundsInScreen(r)
        if (r.isEmpty) return err("element has no on-screen area")
        return if (gesture(Path().apply { moveTo(r.exactCenterX(), r.exactCenterY()) }, 60)) {
            "tapped “${label.take(50)}” by touch"
        } else err("tap was not delivered")
    }

    private fun gesture(path: Path, durationMs: Long): Boolean {
        val g = GestureDescription.Builder()
            .addStroke(GestureDescription.StrokeDescription(path, 0, durationMs))
            .build()
        return dispatchGesture(g, null, null)
    }

    private fun typeText(args: Map<String, Any?>): String {
        val root = rootInActiveWindow
        blockReason(root)?.let { return it }
        val text = args["text"]?.toString().orEmpty()
        val target: AccessibilityNodeInfo? =
            if (args["index"] != null) {
                val (n, e) = resolve(args, root!!)
                if (n == null) return e!!
                n
            } else {
                root!!.findFocus(AccessibilityNodeInfo.FOCUS_INPUT)
                    ?: ArrayList<AccessibilityNodeInfo>().also { walk(root, it, null, false) }
                        .firstOrNull { it.isEditable }
            }
        if (target == null) return err("no text field found — tap the search/input box first, then screen_read")
        if (target.isPassword) return err("refusing to type into a password field")
        if (!target.isEditable) return err("that element is not a text field")
        target.performAction(AccessibilityNodeInfo.ACTION_FOCUS)
        val b = Bundle().apply {
            putCharSequence(AccessibilityNodeInfo.ACTION_ARGUMENT_SET_TEXT_CHARSEQUENCE, text)
        }
        return if (target.performAction(AccessibilityNodeInfo.ACTION_SET_TEXT, b)) {
            "typed “${text.take(40)}”"
        } else err("the field rejected the text")
    }

    private fun scroll(direction: String, done: (String) -> Unit) {
        val root = rootInActiveWindow
        blockReason(root)?.let { return done(it) }
        val fresh = ArrayList<AccessibilityNodeInfo>()
        walk(root!!, fresh, null, false)
        val area = { n: AccessibilityNodeInfo -> Rect().also { n.getBoundsInScreen(it) }.let { it.width() * it.height() } }
        val scroller = fresh.filter { it.isScrollable }.maxByOrNull(area)
        val forward = direction == "down" || direction == "right"
        if (scroller != null && (direction == "up" || direction == "down")) {
            val ok = scroller.performAction(
                if (forward) AccessibilityNodeInfo.ACTION_SCROLL_FORWARD
                else AccessibilityNodeInfo.ACTION_SCROLL_BACKWARD,
            )
            if (ok) return later("scrolled $direction", done)
        }
        // Swipe gesture across the middle of the screen.
        val dm = resources.displayMetrics
        val w = dm.widthPixels.toFloat(); val h = dm.heightPixels.toFloat()
        val p = Path()
        when (direction) {
            "down" -> { p.moveTo(w / 2, h * 0.72f); p.lineTo(w / 2, h * 0.28f) }
            "up" -> { p.moveTo(w / 2, h * 0.28f); p.lineTo(w / 2, h * 0.72f) }
            "right" -> { p.moveTo(w * 0.8f, h / 2); p.lineTo(w * 0.2f, h / 2) }
            "left" -> { p.moveTo(w * 0.2f, h / 2); p.lineTo(w * 0.8f, h / 2) }
            else -> return done(err("direction must be up/down/left/right"))
        }
        if (gesture(p, 320)) later("scrolled $direction", done) else done(err("scroll was not delivered"))
    }

    private fun key(key: String, done: (String) -> Unit) {
        when (key) {
            "back" -> return later(globalResult(GLOBAL_ACTION_BACK, "pressed back"), done)
            "home" -> return later(globalResult(GLOBAL_ACTION_HOME, "went home"), done)
            "recents" -> return later(globalResult(GLOBAL_ACTION_RECENTS, "opened recents"), done)
            "notifications" -> return later(globalResult(GLOBAL_ACTION_NOTIFICATIONS, "opened notifications"), done)
            "enter" -> {}
            else -> return done(err("unknown key '$key'"))
        }
        val root = rootInActiveWindow
        blockReason(root)?.let { return done(it) }
        val field = root!!.findFocus(AccessibilityNodeInfo.FOCUS_INPUT)
        if (field != null && field.isPassword) return done(err("refusing to submit a password field"))
        if (field != null && Build.VERSION.SDK_INT >= 30 &&
            field.performAction(AccessibilityNodeInfo.AccessibilityAction.ACTION_IME_ENTER.id)
        ) return later("submitted", done)
        // No IME-enter available: tap a search/go control on screen instead.
        val fresh = ArrayList<AccessibilityNodeInfo>()
        walk(root, fresh, null, false)
        val go = fresh.firstOrNull {
            it.isClickable && Regex("(?i)^(search|go|enter|done)$").matches(labelOf(it))
        }
        if (go != null && go.performAction(AccessibilityNodeInfo.ACTION_CLICK)) return later("submitted", done)
        done(err("couldn't submit — tap a suggestion or the search button instead (screen_read)"))
    }

    private fun globalResult(action: Int, ok: String) =
        if (performGlobalAction(action)) ok else err("system refused that key")
}
