package com.example.vyuan_agent.services

import android.Manifest
import android.app.SearchManager
import android.content.ActivityNotFoundException
import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.PackageManager
import android.hardware.camera2.CameraManager
import android.media.AudioManager
import android.net.Uri
import android.os.BatteryManager
import android.provider.AlarmClock
import android.provider.CalendarContract
import android.provider.ContactsContract
import androidx.core.content.ContextCompat
import org.json.JSONArray
import org.json.JSONObject
import java.time.OffsetDateTime

/**
 * Executes the typed AgentActions emitted by the vyuan backend.
 * Everything here uses public intents / permissioned content providers —
 * the model never runs anything directly.
 *
 * Return contract: a human/model-readable string. Failures are prefixed with
 * [ERR] so the Dart side can report ok=false back to the agent.
 */
object DeviceActions {

    const val ERR = "ERR:"

    /**
     * Entry point from the Flutter channel. [done] is called exactly once, on
     * the main thread — screen actions finish asynchronously (UI settle time,
     * or while the user answers an Allow/Cancel prompt).
     */
    fun executeAsync(
        context: Context, type: String, args: Map<String, Any?>, done: (String) -> Unit,
    ) {
        if (AgentControl.stopped) return done(err("stopped by the user"))
        if (type.startsWith("screen_")) {
            // Screen control is normally OFF (it trips UPI apps' fraud alert);
            // switch it on just for this task if we're allowed to.
            ScreenControl.enableThen(context) { svc ->
                if (svc == null) {
                    done(err(
                        "accessibility is not enabled — ask the user to turn on vyuan in " +
                            "Settings > Accessibility (then retry)",
                    ))
                } else {
                    svc.handle(type, args, done)
                }
            }
        } else {
            val svc = VyuanAccessibilityService.instance
            val prev = if (svc != null && type in LAUNCH_TYPES) svc.currentPackage() else null
            val r = execute(context, type, args)
            if (svc != null && type in LAUNCH_TYPES && !r.startsWith(ERR)) {
                // Return the app's first screen too — one round trip instead of three.
                svc.afterLaunch(prev, r, done)
            } else {
                done(r)
            }
        }
    }

    private val LAUNCH_TYPES = setOf(
        "open_app", "open_app_by_name", "youtube_search", "open_camera",
        "open_whatsapp_chat", "open_instagram_dm", "send_sms", "compose_email",
    )

    fun execute(context: Context, type: String, args: Map<String, Any?>): String =
        try {
            run(context, type, args)
        } catch (e: SecurityException) {
            err("missing permission: ${e.message}")
        } catch (e: Exception) {
            err("${e.javaClass.simpleName}: ${e.message}")
        }

    private fun run(context: Context, type: String, args: Map<String, Any?>): String =
        when (type) {
            "web_search" -> webSearch(context, arg(args, "query"))
            "youtube_search" -> youtubeSearch(context, arg(args, "query"))
            "open_url" -> view(context, Uri.parse(arg(args, "url")), null)
            "open_app" -> openApp(context, arg(args, "package"))
            "open_camera" -> openCamera(
                context, arg(args, "front").lowercase() in ON_WORDS,
                arg(args, "mode").lowercase() == "video",
            )
            "open_instagram_dm" -> instagramDm(context, arg(args, "username"))
            "find_app" -> findApp(context, arg(args, "query"))
            "open_app_by_name" -> openAppByName(
                context, arg(args, "name"), arg(args, "fresh").lowercase() in ON_WORDS,
            )
            "find_apps_for" -> findAppsFor(context, arg(args, "category"))
            "compose_email" -> composeEmail(
                context, arg(args, "to"), arg(args, "subject"), arg(args, "body")
            )
            "open_whatsapp_chat" -> whatsapp(context, arg(args, "phone"), arg(args, "text"))
            "dial_call" -> dial(context, arg(args, "phone"))
            "call_phone" -> callNow(context, arg(args, "phone"))
            "send_sms" -> sms(context, arg(args, "phone"), arg(args, "text"))
            "notification_reply" -> notificationReply(arg(args, "notification_key"), arg(args, "text"))
            "reject_call_sms" -> rejectCall(arg(args, "message"))
            "create_reminder" -> reminder(context, arg(args, "title"))
            // ---- data / device tools (results flow back to the agent) ----
            "find_contact" -> findContact(context, arg(args, "query"))
            "read_calendar" -> readCalendar(context, arg(args, "days").toIntOrNull() ?: 1)
            "read_notifications" -> readNotifications(context)
            "battery_status" -> battery(context)
            "navigate" -> navigate(context, arg(args, "destination"))
            "set_alarm" -> setAlarm(
                context, arg(args, "hour").toDouble().toInt(),
                arg(args, "minute").toDouble().toInt(), arg(args, "label"),
            )
            "set_timer" -> setTimer(context, arg(args, "seconds").toDouble().toInt(), arg(args, "label"))
            "flashlight" -> flashlight(context, arg(args, "on").lowercase() in ON_WORDS)
            "set_volume" -> setVolume(context, arg(args, "level").toDouble().toInt())
            "copy_to_clipboard" -> copyToClipboard(context, arg(args, "text"))
            "create_calendar_event" -> createEvent(context, args)
            else -> err("unknown action: $type")
        }

    private val ON_WORDS = setOf("true", "on", "1", "yes")

    private fun err(msg: String) = "$ERR$msg"
    private fun arg(args: Map<String, Any?>, k: String) = args[k]?.toString().orEmpty()

    private fun has(context: Context, perm: String) =
        ContextCompat.checkSelfPermission(context, perm) == PackageManager.PERMISSION_GRANTED

    /**
     * "Record a video" must open the phone's own camera, not pop up an
     * "Open with: Camera / Snapchat — Once / Always" chooser. Android only skips
     * that chooser when the user once picked "Always"; so when no default is set
     * we pick one ourselves: the phone's built-in (system) app. A named app
     * ("open snapchat") never comes through here — it is launched directly.
     * Returns an error text if the choice is genuinely ambiguous (so the agent
     * can ask), or null when the intent is fine to launch.
     */
    private fun pickDefault(context: Context, intent: Intent): String? {
        if (intent.component != null || intent.`package` != null) return null // already explicit
        val pm = context.packageManager
        val flags = PackageManager.MATCH_DEFAULT_ONLY
        val best = pm.resolveActivity(intent, flags)
        val bestPkg = best?.activityInfo?.packageName
        // A real default exists (resolver returns the app itself, not the "android" chooser).
        if (bestPkg != null && bestPkg != "android" && bestPkg != "com.android.internal") return null
        val all = pm.queryIntentActivities(intent, flags).filter { it.activityInfo != null }
        if (all.size <= 1) return null
        fun isSystem(r: android.content.pm.ResolveInfo) =
            (r.activityInfo.applicationInfo.flags and
                (android.content.pm.ApplicationInfo.FLAG_SYSTEM or
                    android.content.pm.ApplicationInfo.FLAG_UPDATED_SYSTEM_APP)) != 0
        val system = all.filter(::isSystem)
        val chosen = when {
            system.size == 1 -> system.first()
            system.size > 1 -> system.maxByOrNull { it.priority } // several built-ins: highest priority
            else -> null
        }
        if (chosen != null) {
            intent.setClassName(chosen.activityInfo.packageName, chosen.activityInfo.name)
            return null
        }
        // Only third-party apps and none is the default (e.g. two browsers, no choice made):
        // let the agent ask the user rather than showing the Android chooser.
        val names = all.map { it.loadLabel(pm).toString() }.distinct().take(6)
        return err("several apps can do this and none is set as default: " + names.joinToString() +
            " — ask the user which one, then open_app_by_name it")
    }

    private fun launch(context: Context, intent: Intent): String {
        return try {
            pickDefault(context, intent)?.let { return it }
            intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            // Android 10+ blocks starting activities from the background —
            // except for an enabled accessibility service. Use it when present so
            // "hey buddy, open YouTube" works with another app in front.
            (VyuanAccessibilityService.instance ?: context).startActivity(intent)
            "opened"
        } catch (e: ActivityNotFoundException) {
            err("no app can handle this")
        } catch (e: SecurityException) {
            err("missing permission: ${e.message}")
        }
    }

    // ------------------------------------------------------------------ launch intents

    private fun webSearch(context: Context, q: String): String {
        val search = Intent(Intent.ACTION_WEB_SEARCH).putExtra(SearchManager.QUERY, q)
        val r = launch(context, search)
        return if (r.startsWith(ERR)) {
            view(context, Uri.parse("https://www.google.com/search?q=${Uri.encode(q)}"), null)
        } else r
    }

    private fun youtubeSearch(context: Context, q: String): String {
        val uri = Uri.parse("https://www.youtube.com/results?search_query=${Uri.encode(q)}")
        val r = view(context, uri, "com.google.android.youtube")
        return if (r.startsWith(ERR)) view(context, uri, null) else r
    }

    private fun view(context: Context, uri: Uri, pkg: String?): String =
        launch(context, Intent(Intent.ACTION_VIEW, uri).apply { pkg?.let { setPackage(it) } })

    private fun openApp(context: Context, pkg: String): String {
        val i = context.packageManager.getLaunchIntentForPackage(pkg)
            ?: return err("app not installed: $pkg")
        return launch(context, i)
    }

    private fun openCamera(context: Context, front: Boolean, video: Boolean): String {
        val i = Intent(
            if (video) android.provider.MediaStore.INTENT_ACTION_VIDEO_CAMERA
            else android.provider.MediaStore.INTENT_ACTION_STILL_IMAGE_CAMERA
        ).apply {
            if (front) {
                // honoured by Samsung / Google / most OEM camera apps
                putExtra("android.intent.extras.CAMERA_FACING", 1)
                putExtra("android.intent.extras.LENS_FACING_FRONT", 1)
                putExtra("android.intent.extra.USE_FRONT_CAMERA", true)
            }
        }
        val r = launch(context, i)
        return if (r.startsWith(ERR)) r
        else (if (video) "camera opened in video mode (verify on screen; tap the record button)" else "camera opened") + if (front) " (asked for the front camera — verify on screen)" else ""
    }

    private fun instagramDm(context: Context, user: String): String {
        val handle = user.trim().removePrefix("@")
        if (!Regex("^[A-Za-z0-9._]{1,30}$").matches(handle)) return err("invalid Instagram username")
        val uri = Uri.parse("https://ig.me/m/$handle")
        val r = view(context, uri, "com.instagram.android")
        return if (r.startsWith(ERR)) view(context, uri, null) else r
    }

    // ------------------------------------------------------------------ apps by name

    private data class AppEntry(val label: String, val pkg: String)

    private fun installedApps(context: Context): List<AppEntry> {
        val pm = context.packageManager
        val intent = Intent(Intent.ACTION_MAIN).addCategory(Intent.CATEGORY_LAUNCHER)
        return pm.queryIntentActivities(intent, 0)
            .map { AppEntry(it.loadLabel(pm).toString(), it.activityInfo.packageName) }
            .filter { it.pkg != context.packageName }
            .distinctBy { it.pkg }
    }

    private val FILLER = setOf("the", "app", "application", "my", "open", "launch", "start")

    private fun norm(s: String): String =
        s.lowercase().replace(Regex("[^\\p{L}\\p{N} ]"), " ").replace(Regex("\\s+"), " ").trim()

    private fun score(label: String, rawQuery: String): Int {
        val q = norm(rawQuery).split(" ").filter { it !in FILLER && it.isNotEmpty() }.joinToString(" ")
        val l = norm(label)
        if (q.isEmpty() || l.isEmpty()) return 0
        val lSquash = l.replace(" ", "")
        val qSquash = q.replace(" ", "")
        return when {
            l == q || lSquash == qSquash -> 100
            l.startsWith("$q ") || l.startsWith(q) -> 85
            " $q " in " $l " -> 75
            lSquash.contains(qSquash) -> 65
            q.split(" ").all { it in l } -> 55
            similar(lSquash, qSquash) -> 58 // speech-to-text spellings: "jiosavaan" ~ "JioSaavn"
            l.length >= 3 && " $l " in " $q " -> 50 // "swiggy food delivery" contains label "swiggy"
            else -> 0
        }
    }

    private fun similar(a: String, b: String): Boolean {
        if (a.length < 4 || b.length < 4) return false
        val d = Array(a.length + 1) { IntArray(b.length + 1) }
        for (i in 0..a.length) d[i][0] = i
        for (j in 0..b.length) d[0][j] = j
        for (i in 1..a.length) for (j in 1..b.length) {
            d[i][j] = minOf(
                d[i - 1][j] + 1, d[i][j - 1] + 1,
                d[i - 1][j - 1] + if (a[i - 1] == b[j - 1]) 0 else 1,
            )
        }
        val dist = d[a.length][b.length]
        return 1.0 - dist.toDouble() / maxOf(a.length, b.length) >= 0.72
    }

    private fun matches(context: Context, query: String): List<Pair<AppEntry, Int>> =
        installedApps(context)
            .map { it to score(it.label, query) }
            .filter { it.second > 0 }
            .sortedWith(compareByDescending<Pair<AppEntry, Int>> { it.second }.thenBy { it.first.label.length })

    private fun findApp(context: Context, query: String): String {
        val m = matches(context, query).take(10)
        return if (m.isEmpty()) "no installed app matches \"$query\""
        else m.joinToString("; ") { "${it.first.label} (${it.first.pkg})" }
    }

    // ------------------------------------------------------------------ "which app does this?"

    /** category -> (package, label) of well-known apps, plus keywords for the rest. */
    private val CATALOG: Map<String, Pair<List<String>, List<String>>> = mapOf(
        "food" to (listOf(
            "in.swiggy.android", "com.application.zomato", "com.zomato.android", "com.eatsure.app",
            "com.dominos.india", "com.dominos", "com.mcdonalds.mobileapp", "com.kfc.in",
            "com.pizzahut.in", "com.burgerking.in", "com.magicpin.app", "com.ubereats",
            "com.zomato.hyperpure", "in.ondc.food",
        ) to listOf("swiggy", "zomato", "eatsure", "domino", "mcdonald", "kfc", "pizza hut", "burger king", "faasos", "box8", "behrouz", "food")),
        "grocery" to (listOf(
            "com.grofers.customerapp", "com.zeptoconsumerapp", "com.bigbasket.mobileapp", "in.swiggy.android",
            "com.jiomart.app", "in.dmart", "com.dmart.ready", "com.flipkart.android", "in.amazon.mShop.android.shopping",
            "com.milkbasket.app", "com.fraazo.app", "com.licious", "com.freshtohome",
        ) to listOf("blinkit", "zepto", "bigbasket", "instamart", "jiomart", "dmart", "grocer", "licious", "freshtohome", "milkbasket", "country delight")),
        "shopping" to (listOf(
            "com.flipkart.android", "in.amazon.mShop.android.shopping", "com.myntra.android", "com.meesho.supply",
            "com.ril.ajio", "com.nykaa", "com.fsn.nykaa", "com.tatacliq", "com.snapdeal.main", "com.shopsy",
            "com.lenskart.app", "com.firstcry.app", "com.jio.jiomart",
        ) to listOf("amazon", "flipkart", "myntra", "meesho", "ajio", "nykaa", "snapdeal", "tata cliq", "shop")),
        "cab" to (listOf(
            "com.ubercab", "com.olacabs.customer", "com.rapido.passenger", "in.juspay.nammayatri", "com.redbus.android",
        ) to listOf("uber", "ola", "rapido", "namma yatri", "cab", "taxi")),
        "travel" to (listOf(
            "com.makemytrip", "com.goibibo", "com.ixigo.train.ixitrains", "cris.org.in.prs.ima", "com.redbus.android",
            "com.yatra.base", "com.cleartrip.android", "in.redbus.android", "com.irctc.railconnect",
        ) to listOf("makemytrip", "goibibo", "ixigo", "irctc", "redbus", "yatra", "cleartrip", "easemytrip", "booking", "airbnb", "flight", "train")),
        "movies" to (listOf(
            "com.bt.bms", "in.startv.hotstar", "com.district.app", "com.pvr.pvrcinemas", "in.paytminsider",
        ) to listOf("bookmyshow", "pvr", "inox", "district", "insider")),
        "music" to (listOf(
            "com.spotify.music", "com.google.android.apps.youtube.music", "com.jio.media.jiobeats", "com.gaana",
            "com.bsbportal.music", "com.amazon.mp3", "in.startv.hotstar.music",
        ) to listOf("spotify", "saavn", "gaana", "wynk", "youtube music", "lamhaa", "music")),
        "video" to (listOf(
            "com.google.android.youtube", "in.startv.hotstar", "com.netflix.mediaclient", "com.amazon.avod.thirdpartyclient",
            "com.jio.media.ondemand", "com.sonyliv", "com.graymatrix.did", "com.zee5",
        ) to listOf("youtube", "netflix", "hotstar", "prime video", "jiocinema", "sony liv", "zee5")),
        "payments" to (listOf(
            "com.google.android.apps.nbu.paisa.user", "net.one97.paytm", "com.phonepe.app", "in.org.npci.upiapp",
            "com.amazon.mShop.android.shopping", "com.freecharge.android", "com.mobikwik_new",
        ) to listOf("gpay", "google pay", "paytm", "phonepe", "bhim", "upi", "pay")),
        "social" to (listOf(
            "com.whatsapp", "com.instagram.android", "com.snapchat.android", "com.facebook.katana",
            "org.telegram.messenger", "com.twitter.android", "com.linkedin.android",
        ) to listOf("whatsapp", "instagram", "snapchat", "facebook", "telegram", "twitter", "linkedin")),
        "maps" to (listOf(
            "com.google.android.apps.maps", "com.mapmyindia.app", "in.mappls.app", "net.one97.paytm",
        ) to listOf("maps", "mappls", "waze")),
    )

    private val CATEGORY_ALIASES = mapOf(
        "food_delivery" to "food", "restaurant" to "food", "meal" to "food", "order_food" to "food", "dining" to "food",
        "groceries" to "grocery", "instamart" to "grocery", "quick_commerce" to "grocery",
        "ecommerce" to "shopping", "e-commerce" to "shopping", "buy" to "shopping", "fashion" to "shopping",
        "ride" to "cab", "taxi" to "cab", "rides" to "cab", "booking_ride" to "cab",
        "flight" to "travel", "train" to "travel", "bus" to "travel", "hotel" to "travel", "tickets" to "travel",
        "movie" to "movies", "cinema" to "movies",
        "song" to "music", "songs" to "music", "audio" to "music",
        "videos" to "video", "tv" to "video", "streaming" to "video",
        "upi" to "payments", "pay" to "payments", "payment" to "payments",
        "chat" to "social", "messaging" to "social", "message" to "social",
        "map" to "maps", "navigation" to "maps",
    )

    private fun findAppsFor(context: Context, rawCategory: String): String {
        val key = rawCategory.trim().lowercase().replace(' ', '_').replace('-', '_').let { CATEGORY_ALIASES[it] ?: it }
        val entry = CATALOG[key]
            ?: return err("unknown category \"$rawCategory\" — use one of: ${CATALOG.keys.joinToString()}")
        val (pkgs, words) = entry
        val apps = installedApps(context)
        val found = LinkedHashMap<String, AppEntry>()
        for (p in pkgs) apps.firstOrNull { it.pkg == p }?.let { found[it.pkg] = it }
        for (a in apps) {
            val l = norm(a.label)
            if (a.pkg !in found && words.any { w -> (" $l ").contains(" ${norm(w)} ") || (w.length >= 5 && l.contains(norm(w))) }) found[a.pkg] = a
        }
        val list = found.values.toList()
        if (list.isEmpty()) return "no installed app found for \"$rawCategory\" — tell the user none is installed"
        return "apps for $key (${list.size}): " + list.joinToString("; ") { "${it.label} (${it.pkg})" } +
            when (list.size) {
                1 -> " → only one: open it without asking"
                else -> " → several: if the user already named one (this chat) use that, otherwise ask which one"
            }
    }

    private fun openAppByName(context: Context, name: String, fresh: Boolean = false): String {
        val m = matches(context, name)
        if (m.isEmpty()) return err("no installed app matches \"$name\" — try find_app with a shorter word, or tell the user it isn't installed")
        val top = m.first()
        val tied = m.filter { it.second == top.second && it.first.pkg != top.first.pkg }
        // Several equally good matches (e.g. two "Photos" apps): launch the first
        // but tell the model, so it can say which one it chose.
        val li = context.packageManager.getLaunchIntentForPackage(top.first.pkg)
            ?: return err("can't launch ${top.first.label}")
        // fresh = start from the app's home screen instead of wherever it was left
        // (a product page, a cart, or another section like Instamart).
        if (fresh) li.addFlags(Intent.FLAG_ACTIVITY_CLEAR_TASK)
        val r = launch(context, li)
        if (r.startsWith(ERR)) return r
        return "opened ${top.first.label} (${top.first.pkg})" +
            if (tied.isNotEmpty()) "; other matches: " + tied.take(4).joinToString { it.first.label } else ""
    }

    private fun composeEmail(context: Context, to: String, subject: String, body: String): String {
        val uri = Uri.parse("mailto:${Uri.encode(to)}").buildUpon()
            .appendQueryParameter("subject", subject)
            .appendQueryParameter("body", body)
            .build()
        return launch(context, Intent(Intent.ACTION_SENDTO, uri))
    }

    private fun whatsapp(context: Context, phone: String, text: String): String {
        val digits = phone.filter { it.isDigit() }
        val uri = Uri.parse("https://wa.me/$digits?text=${Uri.encode(text)}")
        val r = view(context, uri, "com.whatsapp")
        return if (r.startsWith(ERR)) view(context, uri, null) else r
    }

    private fun dial(context: Context, phone: String): String =
        launch(context, Intent(Intent.ACTION_DIAL, Uri.parse("tel:${Uri.encode(phone)}")))

    /** Places the call immediately through Telecom (needs CALL_PHONE; works from background). */
    private fun callNow(context: Context, phone: String): String {
        if (!has(context, Manifest.permission.CALL_PHONE)) {
            return err("phone permission not granted — use dial_call instead or ask the user to allow it")
        }
        val uri = Uri.fromParts("tel", phone.filter { it.isDigit() || it == '+' }, null)
        return try {
            val tm = context.getSystemService(Context.TELECOM_SERVICE) as android.telecom.TelecomManager
            tm.placeCall(uri, android.os.Bundle())
            "calling $phone"
        } catch (e: Exception) {
            // Fallback path for OEMs that restrict placeCall.
            val r = launch(context, Intent(Intent.ACTION_CALL, uri))
            if (r.startsWith(ERR)) r else "calling $phone"
        }
    }

    private fun sms(context: Context, phone: String, text: String): String =
        launch(
            context,
            Intent(Intent.ACTION_SENDTO, Uri.parse("smsto:${Uri.encode(phone)}"))
                .putExtra("sms_body", text),
        )

    private fun reminder(context: Context, title: String): String =
        launch(
            context,
            Intent(Intent.ACTION_INSERT)
                .setData(CalendarContract.Events.CONTENT_URI)
                .putExtra(CalendarContract.Events.TITLE, title)
                .putExtra(
                    CalendarContract.EXTRA_EVENT_BEGIN_TIME,
                    System.currentTimeMillis() + 3600_000,
                ),
        )

    private fun navigate(context: Context, dest: String): String {
        val uri = Uri.parse("google.navigation:q=${Uri.encode(dest)}")
        val r = launch(context, Intent(Intent.ACTION_VIEW, uri).setPackage("com.google.android.apps.maps"))
        return if (r.startsWith(ERR)) {
            view(context, Uri.parse("geo:0,0?q=${Uri.encode(dest)}"), null)
        } else "navigation started to $dest"
    }

    private fun createEvent(context: Context, args: Map<String, Any?>): String {
        val start = OffsetDateTime.parse(arg(args, "start")).toInstant().toEpochMilli()
        val end = arg(args, "end").takeIf { it.isNotBlank() }
            ?.let { OffsetDateTime.parse(it).toInstant().toEpochMilli() }
            ?: (start + 3600_000)
        val i = Intent(Intent.ACTION_INSERT)
            .setData(CalendarContract.Events.CONTENT_URI)
            .putExtra(CalendarContract.Events.TITLE, arg(args, "title"))
            .putExtra(CalendarContract.EXTRA_EVENT_BEGIN_TIME, start)
            .putExtra(CalendarContract.EXTRA_EVENT_END_TIME, end)
        arg(args, "location").takeIf { it.isNotBlank() }
            ?.let { i.putExtra(CalendarContract.Events.EVENT_LOCATION, it) }
        arg(args, "description").takeIf { it.isNotBlank() }
            ?.let { i.putExtra(CalendarContract.Events.DESCRIPTION, it) }
        val r = launch(context, i)
        return if (r.startsWith(ERR)) r else "event form opened — user must tap save"
    }

    // ------------------------------------------------------------------ clock / device

    private fun setAlarm(context: Context, hour: Int, minute: Int, label: String): String {
        val i = Intent(AlarmClock.ACTION_SET_ALARM)
            .putExtra(AlarmClock.EXTRA_HOUR, hour)
            .putExtra(AlarmClock.EXTRA_MINUTES, minute)
            .putExtra(AlarmClock.EXTRA_SKIP_UI, true)
        if (label.isNotBlank()) i.putExtra(AlarmClock.EXTRA_MESSAGE, label)
        val r = launch(context, i)
        return if (r.startsWith(ERR)) r else "alarm set for %02d:%02d".format(hour, minute)
    }

    private fun setTimer(context: Context, seconds: Int, label: String): String {
        val i = Intent(AlarmClock.ACTION_SET_TIMER)
            .putExtra(AlarmClock.EXTRA_LENGTH, seconds)
            .putExtra(AlarmClock.EXTRA_SKIP_UI, true)
        if (label.isNotBlank()) i.putExtra(AlarmClock.EXTRA_MESSAGE, label)
        val r = launch(context, i)
        return if (r.startsWith(ERR)) r else "timer started for ${seconds}s"
    }

    private fun flashlight(context: Context, on: Boolean): String {
        val cm = context.getSystemService(Context.CAMERA_SERVICE) as CameraManager
        val id = cm.cameraIdList.firstOrNull { cid ->
            val c = cm.getCameraCharacteristics(cid)
            c.get(android.hardware.camera2.CameraCharacteristics.FLASH_INFO_AVAILABLE) == true
        } ?: return err("no flashlight on this device")
        cm.setTorchMode(id, on)
        return if (on) "flashlight on" else "flashlight off"
    }

    private fun setVolume(context: Context, level: Int): String {
        val am = context.getSystemService(Context.AUDIO_SERVICE) as AudioManager
        val max = am.getStreamMaxVolume(AudioManager.STREAM_MUSIC)
        val target = (max * level.coerceIn(0, 100) / 100.0).toInt()
        am.setStreamVolume(AudioManager.STREAM_MUSIC, target, AudioManager.FLAG_SHOW_UI)
        return "media volume set to $level%"
    }

    private fun copyToClipboard(context: Context, text: String): String {
        val cm = context.getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager
        cm.setPrimaryClip(ClipData.newPlainText("vyuan", text))
        return "copied to clipboard"
    }

    private fun battery(context: Context): String {
        val i = context.registerReceiver(null, IntentFilter(Intent.ACTION_BATTERY_CHANGED))
            ?: return err("battery info unavailable")
        val level = i.getIntExtra(BatteryManager.EXTRA_LEVEL, -1)
        val scale = i.getIntExtra(BatteryManager.EXTRA_SCALE, 100)
        val status = i.getIntExtra(BatteryManager.EXTRA_STATUS, -1)
        val charging = status == BatteryManager.BATTERY_STATUS_CHARGING ||
            status == BatteryManager.BATTERY_STATUS_FULL
        return JSONObject()
            .put("percent", if (level >= 0) level * 100 / scale else JSONObject.NULL)
            .put("charging", charging)
            .toString()
    }

    // ------------------------------------------------------------------ data tools

    private fun findContact(context: Context, query: String): String {
        if (!has(context, Manifest.permission.READ_CONTACTS)) {
            return err("contacts permission not granted — ask the user to allow it in Settings")
        }
        if (query.isBlank()) return err("empty query")
        val out = LinkedHashMap<String, JSONObject>()
        context.contentResolver.query(
            ContactsContract.CommonDataKinds.Phone.CONTENT_URI,
            arrayOf(
                ContactsContract.CommonDataKinds.Phone.CONTACT_ID,
                ContactsContract.CommonDataKinds.Phone.DISPLAY_NAME,
                ContactsContract.CommonDataKinds.Phone.NUMBER,
                ContactsContract.CommonDataKinds.Phone.TYPE,
            ),
            "${ContactsContract.CommonDataKinds.Phone.DISPLAY_NAME} LIKE ?",
            arrayOf("%$query%"),
            "${ContactsContract.CommonDataKinds.Phone.DISPLAY_NAME} ASC",
        )?.use { c ->
            while (c.moveToNext() && out.size < 8) {
                val id = c.getString(0)
                val entry = out.getOrPut(id) {
                    JSONObject().put("name", c.getString(1)).put("phones", JSONArray())
                }
                val phones = entry.getJSONArray("phones")
                val n = c.getString(2) ?: continue
                if (phones.length() < 3) phones.put(n)
            }
        }
        if (out.isEmpty()) return err("no contact matches '$query'")
        return JSONArray(out.values.toList()).toString()
    }

    private fun readCalendar(context: Context, daysIn: Int): String {
        if (!has(context, Manifest.permission.READ_CALENDAR)) {
            return err("calendar permission not granted — ask the user to allow it in Settings")
        }
        val days = daysIn.coerceIn(1, 30)
        val now = System.currentTimeMillis()
        val uri = CalendarContract.Instances.CONTENT_URI.buildUpon()
            .appendPath(now.toString())
            .appendPath((now + days * 86_400_000L).toString())
            .build()
        val rows = JSONArray()
        context.contentResolver.query(
            uri,
            arrayOf(
                CalendarContract.Instances.TITLE,
                CalendarContract.Instances.BEGIN,
                CalendarContract.Instances.END,
                CalendarContract.Instances.EVENT_LOCATION,
                CalendarContract.Instances.ALL_DAY,
            ),
            null, null, "${CalendarContract.Instances.BEGIN} ASC",
        )?.use { c ->
            while (c.moveToNext() && rows.length() < 25) {
                rows.put(
                    JSONObject()
                        .put("title", c.getString(0) ?: "(no title)")
                        .put("start", java.time.Instant.ofEpochMilli(c.getLong(1)).toString())
                        .put("end", java.time.Instant.ofEpochMilli(c.getLong(2)).toString())
                        .put("location", c.getString(3) ?: "")
                        .put("all_day", c.getInt(4) == 1),
                )
            }
        }
        return if (rows.length() == 0) "no events in the next $days day(s)" else rows.toString()
    }

    // OTPs/codes in notifications must not leave the phone.
    private val SECRETISH = Regex("otp|code|verification|password|pin\\b", RegexOption.IGNORE_CASE)
    private val DIGIT_RUN = Regex("\\b\\d{4,8}\\b")

    private fun redact(s: String): String =
        if (SECRETISH.containsMatchIn(s)) DIGIT_RUN.replace(s, "[redacted]") else s

    private fun readNotifications(context: Context): String {
        if (!VyuanNotificationListener.isAccessEnabled(context)) {
            return err("notification access not granted — enable it in vyuan Settings")
        }
        val items = VyuanNotificationListener.recentNotifications().take(15)
        if (items.isEmpty()) return "no recent notifications"
        val arr = JSONArray()
        for (n in items) {
            arr.put(
                JSONObject()
                    .put("key", n["key"])
                    .put("app", n["package"])
                    .put("from", redact((n["title"] as? String).orEmpty()).take(120))
                    .put("text", redact((n["text"] as? String).orEmpty()).take(240)),
            )
        }
        return arr.toString()
    }

    // ------------------------------------------------------------------ call/message services

    private fun notificationReply(key: String, text: String): String =
        if (VyuanNotificationListener.reply(key, text)) "reply sent"
        else err("no replyable notification — grant notification access first")

    private fun rejectCall(message: String): String {
        VyuanCallScreeningService.requestReject(message)
        return "will reject the next incoming call with that SMS"
    }
}
