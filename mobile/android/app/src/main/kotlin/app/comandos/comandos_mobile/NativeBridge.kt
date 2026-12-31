package app.comandos.comandos_mobile

import android.Manifest
import android.app.Activity
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.provider.OpenableColumns
import android.provider.Settings
import java.io.File
import java.io.FileOutputStream
import org.json.JSONArray
import org.json.JSONObject
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.embedding.engine.plugins.activity.ActivityAware
import io.flutter.embedding.engine.plugins.activity.ActivityPluginBinding
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.PluginRegistry

/**
 * The app's own platform channel `comandos/native`: notifications, the keep-alive
 * service, notification taps and the QR scanner. Replaces four plugins
 * (flutter_local_notifications, flutter_foreground_task, mobile_scanner + ML Kit).
 */
class NativeBridge :
    FlutterPlugin,
    ActivityAware,
    MethodChannel.MethodCallHandler,
    PluginRegistry.NewIntentListener,
    PluginRegistry.ActivityResultListener,
    PluginRegistry.RequestPermissionsResultListener {

    companion object {
        private const val REQ_SCAN = 7101
        private const val REQ_NOTIF = 7102
        private const val REQ_BLUETOOTH = 7103
        private const val REQ_PICK_FILE = 7104
        private const val MAX_PICK_BYTES = 100L * 1024L * 1024L
        private const val PREFS = "comandos_car"
        private const val KEY_QUEUE = "replies"

        /** A car reply must be answered before the broadcast window closes. */
        private const val REPLY_MS = 9000L

        /** The bridge of the running engine (null while no Dart runs). */
        @Volatile
        private var live: NativeBridge? = null

        @Volatile
        var lastCarCallState: Map<String, Any?> = mapOf("active" to false)
            private set

        private val carCallListeners = java.util.concurrent.CopyOnWriteArraySet<(Map<String, Any?>) -> Unit>()
        private val carThemeListeners = java.util.concurrent.CopyOnWriteArraySet<() -> Unit>()

        fun addCarCallStateListener(listener: (Map<String, Any?>) -> Unit) {
            carCallListeners.add(listener)
        }

        fun removeCarCallStateListener(listener: (Map<String, Any?>) -> Unit) {
            carCallListeners.remove(listener)
        }

        fun addCarThemeListener(listener: () -> Unit) {
            carThemeListeners.add(listener)
        }

        fun removeCarThemeListener(listener: () -> Unit) {
            carThemeListeners.remove(listener)
        }

        private fun notifyCarThemeChanged() {
            Handler(Looper.getMainLooper()).post {
                for (l in carThemeListeners) {
                    try {
                        l()
                    } catch (_: Exception) {
                    }
                }
            }
        }

        private fun updateCarCallState(state: Map<String, Any?>) {
            if (state == lastCarCallState) return
            lastCarCallState = state
            Handler(Looper.getMainLooper()).post {
                for (l in carCallListeners) {
                    try {
                        l(state)
                    } catch (_: Exception) {
                    }
                }
            }
        }

        private fun invokeWithBoot(
            context: Context,
            method: String,
            args: Any?,
            retriesLeft: Int = 14,
            onResult: (Any?) -> Unit,
            onError: (String) -> Unit,
        ) {
            val main = Handler(Looper.getMainLooper())
            main.post {
                val ch = live?.channel
                if (ch == null) {
                    try {
                        EngineHolder.ensureHeadless(context.applicationContext)
                    } catch (_: Exception) {
                    }
                    if (retriesLeft <= 0) {
                        onError("ComandOS tardó en arrancar. Abre la app una vez en el teléfono.")
                        return@post
                    }
                    main.postDelayed(
                        { invokeWithBoot(context, method, args, retriesLeft - 1, onResult, onError) },
                        350L,
                    )
                    return@post
                }
                ch.invokeMethod(method, args, object : MethodChannel.Result {
                    override fun success(result: Any?) = onResult(result)
                    override fun error(code: String, message: String?, details: Any?) =
                        onError(message ?: "Error en ComandOS ($code)")
                    override fun notImplemented() {
                        if (retriesLeft > 0) {
                            main.postDelayed(
                                { invokeWithBoot(context, method, args, retriesLeft - 1, onResult, onError) },
                                350L,
                            )
                        } else {
                            onError("ComandOS aún está iniciando.")
                        }
                    }
                })
            }
        }

        fun carListSessions(
            context: Context,
            done: (List<Map<String, String>>, String?) -> Unit,
        ) {
            invokeWithBoot(
                context = context,
                method = "carListSessions",
                args = null,
                onResult = { res ->
                    val rawList = res as? List<*> ?: emptyList<Any?>()
                    val mapped = rawList.mapNotNull { entry ->
                        val m = entry as? Map<*, *> ?: return@mapNotNull null
                        val out = HashMap<String, String>()
                        for ((k, v) in m) {
                            if (k is String && v is String) out[k] = v
                        }
                        if (out["session"].isNullOrBlank()) null else out
                    }
                    done(mapped, null)
                },
                onError = { err -> done(emptyList(), err) },
            )
        }

        fun carStartCall(
            context: Context,
            session: String,
            title: String,
            pane: String?,
            done: (Boolean, String?) -> Unit,
        ) {
            val args = HashMap<String, Any?>()
            args["session"] = session
            args["title"] = title
            if (!pane.isNullOrBlank()) args["pane"] = pane
            invokeWithBoot(
                context = context,
                method = "carStartCall",
                args = args,
                onResult = { res -> done(res == true, null) },
                onError = { err -> done(false, err) },
            )
        }

        fun carCallAction(
            context: Context,
            action: String,
            done: (Boolean) -> Unit,
        ) {
            invokeWithBoot(
                context = context,
                method = "carCallAction",
                args = mapOf("action" to action),
                onResult = { res -> done(res == true) },
                onError = { done(false) },
            )
        }

        /**
         * Hands a car reply to Dart and calls [done] once with the outcome to
         * show. Without a running engine the reply waits on disk and Dart
         * (started now) handles it as soon as it boots.
         */
        fun carReply(context: Context, args: Map<String, String?>, done: (String) -> Unit) {
            val ch = live?.channel
            if (ch == null) {
                queue(context, args)
                try {
                    EngineHolder.ensureHeadless(context)
                } catch (_: Exception) {
                }
                done("Guardado; lo proceso en cuanto ComandOS arranque.")
                return
            }
            var finished = false
            val main = Handler(Looper.getMainLooper())
            fun finish(outcome: String) {
                if (finished) return
                finished = true
                done(outcome)
            }
            main.postDelayed({ finish("Sigue en proceso; revisa la sesión antes de repetirlo.") }, REPLY_MS)
            ch.invokeMethod("carReply", args, object : MethodChannel.Result {
                override fun success(result: Any?) = finish(result as? String ?: "Hecho.")
                override fun error(code: String, message: String?, details: Any?) =
                    finish("No pude procesar la respuesta; no envié nada.")
                override fun notImplemented() = finish("ComandOS aún está arrancando; no envié nada.")
            })
        }

        /**
         * Voice call lifecycle & control event from [VoiceCallService]:
         * `route_ready`, `route_changed`, `held`, `resumed`, `action`
         * (`send`, `interrupt`, `hangup`).
         */
        fun callEvent(event: Map<String, Any?>) {
            Handler(Looper.getMainLooper()).post {
                live?.channel?.invokeMethod("callEvent", event)
            }
        }

        fun carRead(tag: String, session: String?) {
            live?.channel?.invokeMethod("carRead", mapOf("tag" to tag, "session" to session))
        }

        private fun queue(context: Context, args: Map<String, String?>) {
            val prefs = context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
            val list = try {
                JSONArray(prefs.getString(KEY_QUEUE, "[]"))
            } catch (_: Exception) {
                JSONArray()
            }
            val o = JSONObject()
            for ((k, v) in args) if (v != null) o.put(k, v)
            list.put(o)
            prefs.edit().putString(KEY_QUEUE, list.toString()).apply()
        }

        private fun takeQueue(context: Context): List<Map<String, String>> {
            val prefs = context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
            val raw = prefs.getString(KEY_QUEUE, "[]") ?: "[]"
            prefs.edit().remove(KEY_QUEUE).apply()
            val list = try {
                JSONArray(raw)
            } catch (_: Exception) {
                return emptyList()
            }
            return (0 until list.length()).mapNotNull { i ->
                val o = list.optJSONObject(i) ?: return@mapNotNull null
                o.keys().asSequence().associateWith { k -> o.optString(k) }
            }
        }
    }

    private lateinit var context: Context
    private var channel: MethodChannel? = null
    private var binding: ActivityPluginBinding? = null
    private var pendingTap: Map<String, String>? = null
    private var scanResult: MethodChannel.Result? = null
    private var pickFileResult: MethodChannel.Result? = null
    private var notifPermResult: MethodChannel.Result? = null
    private var btPermResult: MethodChannel.Result? = null

    override fun onAttachedToEngine(b: FlutterPlugin.FlutterPluginBinding) {
        context = b.applicationContext
        channel = MethodChannel(b.binaryMessenger, "comandos/native").also { it.setMethodCallHandler(this) }
        live = this
    }

    override fun onDetachedFromEngine(b: FlutterPlugin.FlutterPluginBinding) {
        channel?.setMethodCallHandler(null)
        channel = null
        if (live === this) live = null
    }

    // ---- Activity ----------------------------------------------------------

    override fun onAttachedToActivity(b: ActivityPluginBinding) {
        binding = b
        EngineHolder.activityAttached = true
        b.addOnNewIntentListener(this)
        b.addActivityResultListener(this)
        b.addRequestPermissionsResultListener(this)
        if (takeIntent(b.activity.intent)) channel?.invokeMethod("tap", null)
    }

    override fun onDetachedFromActivity() {
        binding?.removeOnNewIntentListener(this)
        binding?.removeActivityResultListener(this)
        binding?.removeRequestPermissionsResultListener(this)
        binding = null
        EngineHolder.activityAttached = false
        scanResult?.success(mapOf("error" to "cancelled"))
        scanResult = null
        pickFileResult?.success(null)
        pickFileResult = null
        notifPermResult?.success(false)
        notifPermResult = null
        btPermResult?.success(false)
        btPermResult = null
    }

    override fun onReattachedToActivityForConfigChanges(b: ActivityPluginBinding) = onAttachedToActivity(b)

    override fun onDetachedFromActivityForConfigChanges() = onDetachedFromActivity()

    override fun onNewIntent(intent: Intent): Boolean {
        if (!takeIntent(intent)) return false
        channel?.invokeMethod("tap", null)
        return true
    }

    /** Keeps the session of a notification tap until Dart asks for it. */
    private fun takeIntent(intent: Intent?): Boolean {
        if (intent?.action != Notifier.ACTION_OPEN_CHAT) return false
        val tap = HashMap<String, String>()
        intent.getStringExtra(Notifier.EXTRA_SESSION)?.let { tap["session"] = it }
        intent.getStringExtra(Notifier.EXTRA_PANE)?.let { tap["pane"] = it }
        pendingTap = tap
        // Handled once: a recreated activity must not reopen the chat.
        intent.action = Intent.ACTION_MAIN
        return true
    }

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?): Boolean {
        if (requestCode == REQ_SCAN) {
            val r = scanResult ?: return true
            scanResult = null
            val text = data?.getStringExtra(ScanActivity.EXTRA_TEXT)
            if (resultCode == Activity.RESULT_OK && text != null) {
                r.success(mapOf("text" to text))
            } else {
                r.success(mapOf("error" to (data?.getStringExtra(ScanActivity.EXTRA_ERROR) ?: "cancelled")))
            }
            return true
        }
        if (requestCode == REQ_PICK_FILE) {
            val r = pickFileResult ?: return true
            pickFileResult = null
            val uri = if (resultCode == Activity.RESULT_OK) data?.data else null
            if (uri == null) {
                r.success(null)
                return true
            }
            copyPickedUriToCache(uri, r)
            return true
        }
        return false
    }

    private fun copyPickedUriToCache(uri: Uri, result: MethodChannel.Result) {
        val main = Handler(Looper.getMainLooper())
        Thread {
            try {
                val resolver = context.contentResolver
                var displayName = "archivo"
                resolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)?.use { c ->
                    if (c.moveToFirst()) {
                        val idx = c.getColumnIndex(OpenableColumns.DISPLAY_NAME)
                        if (idx >= 0) {
                            val candidate = c.getString(idx)?.trim().orEmpty()
                            if (candidate.isNotEmpty()) displayName = candidate
                        }
                    }
                }
                val mime = resolver.getType(uri)?.trim().takeUnless { it.isNullOrEmpty() }
                    ?: "application/octet-stream"
                val safeName = displayName
                    .replace(Regex("[^A-Za-z0-9._-]"), "_")
                    .trimStart('.')
                    .take(100)
                    .ifEmpty { "archivo" }
                val dir = File(context.cacheDir, "picked_uploads").apply { mkdirs() }
                val outFile = File(dir, "${System.currentTimeMillis()}_$safeName")
                var total = 0L
                val input = resolver.openInputStream(uri)
                if (input == null) {
                    main.post { result.success(mapOf("error" to "No se pudo leer el archivo seleccionado")) }
                    return@Thread
                }
                input.use { src ->
                    FileOutputStream(outFile).use { dst ->
                        val buf = ByteArray(64 * 1024)
                        while (true) {
                            val n = src.read(buf)
                            if (n <= 0) break
                            total += n
                            if (total > MAX_PICK_BYTES) {
                                outFile.delete()
                                main.post { result.success(mapOf("error" to "El archivo rebasa el límite de 100 MB")) }
                                return@Thread
                            }
                            dst.write(buf, 0, n)
                        }
                    }
                }
                if (total == 0L) {
                    outFile.delete()
                    main.post { result.success(mapOf("error" to "El archivo seleccionado está vacío")) }
                    return@Thread
                }
                main.post {
                    result.success(
                        mapOf(
                            "path" to outFile.absolutePath,
                            "name" to displayName,
                            "mime" to mime,
                            "size" to total,
                        ),
                    )
                }
            } catch (e: Exception) {
                main.post {
                    result.success(mapOf("error" to (e.message ?: "No se pudo copiar el archivo")))
                }
            }
        }.start()
    }

    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray,
    ): Boolean {
        val granted = grantResults.isNotEmpty() && grantResults[0] == PackageManager.PERMISSION_GRANTED
        return when (requestCode) {
            REQ_NOTIF -> {
                val r = notifPermResult ?: return true
                notifPermResult = null
                r.success(granted)
                true
            }
            REQ_BLUETOOTH -> {
                val r = btPermResult ?: return true
                btPermResult = null
                r.success(granted)
                true
            }
            else -> false
        }
    }

    // ---- Calls from Dart ---------------------------------------------------

    private fun notificationsAllowed(): Boolean {
        if (Build.VERSION.SDK_INT >= 33 &&
            context.checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED
        ) {
            return false
        }
        return Notifier.enabled(context)
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "notificationsAllowed" -> result.success(notificationsAllowed())
            "requestNotifications" -> {
                val activity = binding?.activity
                when {
                    notificationsAllowed() -> result.success(true)
                    Build.VERSION.SDK_INT < 33 || activity == null -> result.success(false)
                    notifPermResult != null -> result.error("busy", "permission request in progress", null)
                    else -> {
                        notifPermResult = result
                        activity.requestPermissions(arrayOf(Manifest.permission.POST_NOTIFICATIONS), REQ_NOTIF)
                    }
                }
            }
            "watchStart" -> result.success(WatchService.start(context))
            "watchStop" -> {
                WatchService.stop(context)
                result.success(null)
            }
            "watchRunning" -> result.success(WatchService.isRunning)
            "dictationStart" -> result.success(DictationService.start(context))
            "dictationStop" -> {
                DictationService.stop(context)
                result.success(null)
            }
            "callStart" -> {
                val title = call.argument<String>("title") ?: "ComandOS · En llamada"
                val subtitle = call.argument<String>("subtitle") ?: "Conectando audio…"
                result.success(VoiceCallService.start(context, title, subtitle))
            }
            "callStop" -> {
                VoiceCallService.stop(context) {
                    Handler(Looper.getMainLooper()).post {
                        try {
                            result.success(null)
                        } catch (_: Exception) {
                        }
                    }
                }
            }
            "callUpdateNotice" -> {
                val title = call.argument<String>("title") ?: "ComandOS · En llamada"
                val subtitle = call.argument<String>("subtitle") ?: ""
                VoiceCallService.updateNotice(title, subtitle)
                result.success(null)
            }
            "callSetSpeaker" -> {
                val speaker = call.argument<Boolean>("speaker") ?: true
                result.success(VoiceCallService.setSpeaker(speaker))
            }
            "callRoute" -> result.success(VoiceCallService.currentRoute())
            "carCallState" -> {
                val raw = call.arguments as? Map<*, *>
                if (raw != null) {
                    val clean = HashMap<String, Any?>()
                    for ((k, v) in raw) {
                        if (k is String) clean[k] = v
                    }
                    updateCarCallState(clean)
                }
                result.success(null)
            }
            "carTheme" -> {
                val raw = call.arguments as? Map<*, *>
                if (raw != null) {
                    val clean = HashMap<String, String>()
                    for ((k, v) in raw) {
                        if (k is String && v is String) clean[k] = v
                    }
                    if (CarArtProvider.updateTheme(context, clean)) {
                        notifyCarThemeChanged()
                    }
                }
                result.success(null)
            }
            "requestBluetooth" -> {
                // The car's microphone over Bluetooth (Android 12+ asks for it).
                val activity = binding?.activity
                when {
                    Build.VERSION.SDK_INT < 31 -> result.success(true)
                    context.checkSelfPermission(Manifest.permission.BLUETOOTH_CONNECT) == PackageManager.PERMISSION_GRANTED ->
                        result.success(true)
                    activity == null -> result.success(false)
                    btPermResult != null -> result.success(false)
                    else -> {
                        btPermResult = result
                        activity.requestPermissions(arrayOf(Manifest.permission.BLUETOOTH_CONNECT), REQ_BLUETOOTH)
                    }
                }
            }
            "watchTakeLost" -> result.success(WatchService.takeLost(context))
            "notify" -> {
                Notifier.show(
                    context,
                    tag = call.argument<String>("tag") ?: "comandos",
                    urgent = call.argument<Boolean>("urgent") ?: false,
                    title = call.argument<String>("title") ?: "ComandOS",
                    body = call.argument<String>("body") ?: "",
                    session = call.argument<String>("session"),
                    pane = call.argument<String>("pane"),
                    whenMs = (call.argument<Number>("when") ?: 0).toLong(),
                    speech = call.argument<String>("speech"),
                    sender = call.argument<String>("sender"),
                    askSig = call.argument<String>("askSig"),
                )
                result.success(null)
            }
            "takeCarReplies" -> result.success(takeQueue(context))
            "carReplied" -> {
                val tag = call.argument<String>("tag")
                if (tag != null) {
                    Notifier.replied(
                        context, tag,
                        call.argument<String>("text") ?: "",
                        call.argument<String>("say") ?: "Hecho.",
                        null, null,
                    )
                }
                result.success(null)
            }
            "cancel" -> {
                call.argument<String>("tag")?.let { Notifier.cancel(context, it) }
                result.success(null)
            }
            "cancelAll" -> {
                Notifier.cancelAll(context)
                result.success(null)
            }
            "takeTap" -> {
                result.success(pendingTap)
                pendingTap = null
            }
            "scanQr" -> {
                val activity = binding?.activity
                when {
                    activity == null -> result.success(mapOf("error" to "failed"))
                    scanResult != null -> result.success(mapOf("error" to "busy"))
                    else -> {
                        scanResult = result
                        activity.startActivityForResult(Intent(activity, ScanActivity::class.java), REQ_SCAN)
                    }
                }
            }
            "pickFile" -> {
                val activity = binding?.activity
                when {
                    activity == null -> result.success(mapOf("error" to "No hay ventana activa para elegir archivo"))
                    pickFileResult != null -> result.success(mapOf("error" to "Ya hay un selector de archivo abierto"))
                    else -> {
                        pickFileResult = result
                        val intent = Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
                            addCategory(Intent.CATEGORY_OPENABLE)
                            type = "*/*"
                            putExtra(Intent.EXTRA_ALLOW_MULTIPLE, false)
                        }
                        try {
                            activity.startActivityForResult(intent, REQ_PICK_FILE)
                        } catch (_: Exception) {
                            pickFileResult = null
                            result.success(mapOf("error" to "No hay selector de archivos disponible"))
                        }
                    }
                }
            }
            "openUrl" -> {
                val raw = call.argument<String>("url")?.trim().orEmpty()
                val lower = raw.lowercase()
                val allowed = lower.startsWith("https://") || lower.startsWith("http://") || lower.startsWith("mailto:")
                if (!allowed || raw.any { it.isISOControl() }) {
                    result.success(false)
                } else {
                    try {
                        val intent = Intent(Intent.ACTION_VIEW, Uri.parse(raw)).apply {
                            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                        }
                        context.startActivity(intent)
                        result.success(true)
                    } catch (_: Exception) {
                        result.success(false)
                    }
                }
            }
            "openSettings" -> {
                val notif = call.argument<Boolean>("notifications") ?: false
                val intent = if (notif) {
                    Intent(Settings.ACTION_APP_NOTIFICATION_SETTINGS)
                        .putExtra(Settings.EXTRA_APP_PACKAGE, context.packageName)
                } else {
                    Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, Uri.fromParts("package", context.packageName, null))
                }
                intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                try {
                    context.startActivity(intent)
                    result.success(true)
                } catch (_: Exception) {
                    result.success(false)
                }
            }
            "prepareMediaPlayback" -> {
                // Only reset communication routing when no active voice call is running.
                // Ensures "Leer" / inline audio always plays on media output (phone loudspeaker
                // or car Bluetooth A2DP stereo), never stuck on earpiece / SCO call mode.
                if (!VoiceCallService.running) {
                    try {
                        val am = context.getSystemService(android.media.AudioManager::class.java)
                        if (am != null) {
                            if (android.os.Build.VERSION.SDK_INT >= 31) {
                                try {
                                    am.clearCommunicationDevice()
                                } catch (_: Exception) {
                                }
                            }
                            @Suppress("DEPRECATION")
                            try {
                                if (am.isBluetoothScoOn) {
                                    am.stopBluetoothSco()
                                    am.isBluetoothScoOn = false
                                }
                                if (am.isSpeakerphoneOn) {
                                    am.isSpeakerphoneOn = false
                                }
                            } catch (_: Exception) {
                            }
                            val curMode = am.mode
                            if (curMode == android.media.AudioManager.MODE_IN_COMMUNICATION ||
                                (android.os.Build.VERSION.SDK_INT >= 33 && curMode == android.media.AudioManager.MODE_COMMUNICATION_REDIRECT)
                            ) {
                                am.mode = android.media.AudioManager.MODE_NORMAL
                            }
                        }
                    } catch (_: Exception) {
                    }
                }
                result.success(!VoiceCallService.running)
            }
            else -> result.notImplemented()
        }
    }
}
