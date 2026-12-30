package app.comandos.comandos_mobile

import android.content.ContentProvider
import android.content.ContentValues
import android.content.Context
import android.database.Cursor
import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.LinearGradient
import android.graphics.Paint
import android.graphics.RectF
import android.graphics.Shader
import android.graphics.Typeface
import android.net.Uri
import android.os.ParcelFileDescriptor
import android.text.Layout
import android.text.StaticLayout
import android.text.TextPaint
import java.io.File
import java.io.FileOutputStream
import java.security.MessageDigest

/**
 * Serves dynamic high-contrast PNG artwork and status cards to Android Auto
 * via `content://<package>.carart/...` URIs, styled with the user's active
 * ComandOS theme palette (synced from `DesktopPaletteController` / `/prefs`).
 */
class CarArtProvider : ContentProvider() {
    data class ThemeColors(
        val id: String = "noche",
        val bg: Int = Color.parseColor("#0B0E14"),
        val panel: Int = Color.parseColor("#161B26"),
        val line: Int = Color.parseColor("#252C3B"),
        val text: Int = Color.parseColor("#F1F5F9"),
        val dim: Int = Color.parseColor("#94A3B8"),
        val brand: Int = Color.parseColor("#38BDF8"),
        val waiting: Int = Color.parseColor("#F59E0B"),
        val done: Int = Color.parseColor("#22C55E"),
        val working: Int = Color.parseColor("#38BDF8"),
        val err: Int = Color.parseColor("#EF4444"),
        val tag: String = "noche",
    )

    companion object {
        private const val PREFS = "comandos_car_theme"

        @Volatile
        private var currentTheme: ThemeColors? = null

        private fun parseColorOr(hex: String?, fallback: Int): Int {
            if (hex.isNullOrBlank()) return fallback
            return try {
                Color.parseColor(hex.trim())
            } catch (_: Exception) {
                fallback
            }
        }

        fun theme(context: Context): ThemeColors {
            currentTheme?.let { return it }
            val p = context.applicationContext.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
            val def = ThemeColors()
            val loaded = ThemeColors(
                id = p.getString("id", def.id) ?: def.id,
                bg = parseColorOr(p.getString("bg", null), def.bg),
                panel = parseColorOr(p.getString("panel", null), def.panel),
                line = parseColorOr(p.getString("line", null), def.line),
                text = parseColorOr(p.getString("text", null), def.text),
                dim = parseColorOr(p.getString("dim", null), def.dim),
                brand = parseColorOr(p.getString("brand", null), def.brand),
                waiting = parseColorOr(p.getString("waiting", null), def.waiting),
                done = parseColorOr(p.getString("done", null), def.done),
                working = parseColorOr(p.getString("working", null), def.working),
                err = parseColorOr(p.getString("err", null), def.err),
                tag = p.getString("tag", def.tag) ?: def.tag,
            )
            currentTheme = loaded
            return loaded
        }

        fun updateTheme(context: Context, map: Map<String, String>): Boolean {
            val prev = theme(context)
            val id = map["id"]?.takeIf { it.isNotBlank() } ?: prev.id
            val bg = parseColorOr(map["bg"], prev.bg)
            val panel = parseColorOr(map["panel"], prev.panel)
            val line = parseColorOr(map["line"], prev.line)
            val text = parseColorOr(map["text"], prev.text)
            val dim = parseColorOr(map["dim"], prev.dim)
            val brand = parseColorOr(map["brand"], prev.brand)
            val waiting = parseColorOr(map["waiting"], prev.waiting)
            val done = parseColorOr(map["done"], prev.done)
            val working = parseColorOr(map["working"], prev.working)
            val err = parseColorOr(map["err"], prev.err)
            val sig = "$id|$bg|$panel|$line|$text|$dim|$brand|$waiting|$done|$working|$err"
            val tag = Integer.toHexString(sig.hashCode())
            if (tag == prev.tag) return false

            val next = ThemeColors(
                id = id,
                bg = bg,
                panel = panel,
                line = line,
                text = text,
                dim = dim,
                brand = brand,
                waiting = waiting,
                done = done,
                working = working,
                err = err,
                tag = tag,
            )
            currentTheme = next
            val ed = context.applicationContext.getSharedPreferences(PREFS, Context.MODE_PRIVATE).edit()
            for ((k, v) in map) ed.putString(k, v)
            ed.putString("tag", tag)
            ed.apply()
            return true
        }

        fun authority(context: Context): String = "${context.packageName}.carart"

        fun sessionIconUri(
            context: Context,
            label: String,
            agent: String,
            state: String,
            unread: Boolean,
        ): Uri = Uri.Builder()
            .scheme("content")
            .authority(authority(context))
            .appendPath("session")
            .appendQueryParameter("label", label.take(32))
            .appendQueryParameter("agent", agent.take(16))
            .appendQueryParameter("state", state.take(16))
            .appendQueryParameter("unread", if (unread) "1" else "0")
            .appendQueryParameter("t", theme(context).tag)
            .build()

        fun actionIconUri(context: Context, kind: String): Uri = Uri.Builder()
            .scheme("content")
            .authority(authority(context))
            .appendPath("action")
            .appendQueryParameter("kind", kind)
            .appendQueryParameter("t", theme(context).tag)
            .build()

        fun nowPlayingUri(
            context: Context,
            title: String,
            state: String,
            detail: String,
            body: String,
            route: String,
            version: Long,
        ): Uri = Uri.Builder()
            .scheme("content")
            .authority(authority(context))
            .appendPath("nowplaying")
            .appendQueryParameter("title", title.take(40))
            .appendQueryParameter("state", state.take(20))
            .appendQueryParameter("detail", detail.take(48))
            .appendQueryParameter("body", body.take(180))
            .appendQueryParameter("route", route.take(20))
            .appendQueryParameter("t", theme(context).tag)
            .appendQueryParameter("v", version.toString())
            .build()
    }

    override fun onCreate(): Boolean = true
    override fun getType(uri: Uri): String = "image/png"
    override fun query(u: Uri, p: Array<out String>?, s: String?, a: Array<out String>?, o: String?): Cursor? = null
    override fun insert(uri: Uri, values: ContentValues?): Uri? = null
    override fun delete(uri: Uri, selection: String?, selectionArgs: Array<out String>?): Int = 0
    override fun update(uri: Uri, values: ContentValues?, selection: String?, selectionArgs: Array<out String>?): Int = 0

    override fun openFile(uri: Uri, mode: String): ParcelFileDescriptor? {
        val ctx = context ?: return null
        val t = theme(ctx)
        val dir = File(ctx.cacheDir, "car-art").apply { mkdirs() }
        val key = sha16(uri.toString())
        val outFile = File(dir, "$key.png")

        if (!outFile.exists() || outFile.length() == 0L) {
            pruneCache(dir)
            val bmp = when (uri.pathSegments.firstOrNull()) {
                "session" -> renderSessionIcon(
                    t = t,
                    label = uri.getQueryParameter("label").orEmpty(),
                    agent = uri.getQueryParameter("agent").orEmpty(),
                    state = uri.getQueryParameter("state").orEmpty(),
                    unread = uri.getQueryParameter("unread") == "1",
                )
                "action" -> renderActionIcon(t, uri.getQueryParameter("kind").orEmpty())
                "nowplaying" -> renderNowPlayingCard(
                    t = t,
                    title = uri.getQueryParameter("title").orEmpty(),
                    state = uri.getQueryParameter("state").orEmpty(),
                    detail = uri.getQueryParameter("detail").orEmpty(),
                    body = uri.getQueryParameter("body").orEmpty(),
                    route = uri.getQueryParameter("route").orEmpty(),
                )
                else -> renderActionIcon(t, "sessions")
            }
            val tmp = File(dir, "$key.${Thread.currentThread().id}.tmp")
            FileOutputStream(tmp).use { fos ->
                bmp.compress(Bitmap.CompressFormat.PNG, 95, fos)
            }
            bmp.recycle()
            tmp.renameTo(outFile)
        }
        return ParcelFileDescriptor.open(outFile, ParcelFileDescriptor.MODE_READ_ONLY)
    }

    private fun pruneCache(dir: File) {
        val files = dir.listFiles() ?: return
        if (files.size <= 64) return
        files.sortedBy { it.lastModified() }.take(files.size - 40).forEach { it.delete() }
    }

    private fun sha16(s: String): String {
        val bytes = MessageDigest.getInstance("SHA-256").digest(s.toByteArray())
        return bytes.take(8).joinToString("") { "%02x".format(it) }
    }

    private fun accentForSession(t: ThemeColors, state: String, unread: Boolean): Int = when {
        state == "ask" -> t.waiting
        state == "limit" -> t.err
        state == "work" -> t.working
        unread -> t.brand
        else -> t.done
    }

    private fun monogram(label: String): String {
        val parts = label.trim().split(Regex("[\\s._-]+")).filter { it.isNotEmpty() }
        return when {
            parts.size >= 2 -> "${parts[0][0]}${parts[1][0]}".uppercase()
            parts.size == 1 && parts[0].length >= 2 -> parts[0].substring(0, 2).uppercase()
            parts.size == 1 -> parts[0].uppercase()
            else -> "CO"
        }
    }

    private fun renderSessionIcon(
        t: ThemeColors,
        label: String,
        agent: String,
        state: String,
        unread: Boolean,
    ): Bitmap {
        val size = 256
        val bmp = Bitmap.createBitmap(size, size, Bitmap.Config.ARGB_8888)
        val c = Canvas(bmp)
        val accent = accentForSession(t, state, unread)

        val bgPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            shader = LinearGradient(
                0f, 0f, size.toFloat(), size.toFloat(),
                t.panel, t.bg,
                Shader.TileMode.CLAMP,
            )
        }
        c.drawRoundRect(RectF(8f, 8f, size - 8f, size - 8f), 44f, 44f, bgPaint)

        val ring = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            style = Paint.Style.STROKE
            strokeWidth = 9f
            color = accent
        }
        c.drawRoundRect(RectF(12f, 12f, size - 12f, size - 12f), 42f, 42f, ring)

        val dot = Paint(Paint.ANTI_ALIAS_FLAG).apply { color = accent }
        c.drawCircle(size - 44f, 44f, 16f, dot)

        val monoPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            color = t.text
            textSize = 92f
            typeface = Typeface.create(Typeface.SANS_SERIF, Typeface.BOLD)
            textAlign = Paint.Align.CENTER
        }
        c.drawText(monogram(label), size / 2f, 146f, monoPaint)

        val tag = when {
            state == "ask" -> "PERMISO"
            state == "work" -> "PENSANDO"
            agent.isNotBlank() -> agent.uppercase().take(8)
            else -> "IA"
        }
        val pillPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            color = Color.argb(55, Color.red(accent), Color.green(accent), Color.blue(accent))
        }
        c.drawRoundRect(RectF(36f, 180f, size - 36f, 228f), 16f, 16f, pillPaint)

        val tagPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            color = accent
            textSize = 28f
            typeface = Typeface.create(Typeface.SANS_SERIF, Typeface.BOLD)
            textAlign = Paint.Align.CENTER
        }
        c.drawText(tag, size / 2f, 214f, tagPaint)
        return bmp
    }

    private fun renderActionIcon(t: ThemeColors, kind: String): Bitmap {
        val size = 256
        val bmp = Bitmap.createBitmap(size, size, Bitmap.Config.ARGB_8888)
        val c = Canvas(bmp)

        val (accent, symbol, caption) = when (kind) {
            "send" -> Triple(t.done, "➤", "ENVIAR")
            "repeat" -> Triple(t.brand, "↻", "REPETIR")
            "interrupt" -> Triple(t.waiting, "❚❚", "CALLAR")
            "approve" -> Triple(t.done, "✓", "APROBAR")
            "reject" -> Triple(t.err, "✕", "RECHAZAR")
            "hangup" -> Triple(t.err, "✕", "COLGAR")
            "refresh" -> Triple(t.dim, "↻", "ACTUALIZAR")
            else -> Triple(t.brand, "●", "AUTO")
        }

        val bg = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            shader = LinearGradient(
                0f, 0f, size.toFloat(), size.toFloat(),
                t.panel, t.bg,
                Shader.TileMode.CLAMP,
            )
        }
        c.drawRoundRect(RectF(8f, 8f, size - 8f, size - 8f), 44f, 44f, bg)

        val border = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            style = Paint.Style.STROKE
            strokeWidth = 9f
            color = accent
        }
        c.drawRoundRect(RectF(12f, 12f, size - 12f, size - 12f), 42f, 42f, border)

        val symPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            color = accent
            textSize = 98f
            typeface = Typeface.create(Typeface.SANS_SERIF, Typeface.BOLD)
            textAlign = Paint.Align.CENTER
        }
        c.drawText(symbol, size / 2f, 148f, symPaint)

        val capPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            color = t.text
            textSize = 28f
            typeface = Typeface.create(Typeface.SANS_SERIF, Typeface.BOLD)
            textAlign = Paint.Align.CENTER
        }
        c.drawText(caption, size / 2f, 212f, capPaint)
        return bmp
    }

    private fun renderNowPlayingCard(
        t: ThemeColors,
        title: String,
        state: String,
        detail: String,
        body: String,
        route: String,
    ): Bitmap {
        val size = 512
        val bmp = Bitmap.createBitmap(size, size, Bitmap.Config.ARGB_8888)
        val c = Canvas(bmp)

        val (accent, badge) = when (state) {
            "listening" -> Pair(t.done, "● ESCUCHANDO")
            "speaking" -> Pair(t.working, "● HABLANDO")
            "askPending" -> Pair(t.waiting, "▲ PERMISO")
            "committing", "connecting" -> Pair(t.brand, "● CONECTANDO")
            "held" -> Pair(t.dim, "❚❚ EN PAUSA")
            else -> Pair(t.brand, "● COMANDOS")
        }

        val bg = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            shader = LinearGradient(
                0f, 0f, 0f, size.toFloat(),
                t.panel, t.bg,
                Shader.TileMode.CLAMP,
            )
        }
        c.drawRect(0f, 0f, size.toFloat(), size.toFloat(), bg)

        val bar = Paint(Paint.ANTI_ALIAS_FLAG).apply { color = accent }
        c.drawRect(0f, 0f, size.toFloat(), 14f, bar)

        val pillBg = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            color = Color.argb(50, Color.red(accent), Color.green(accent), Color.blue(accent))
        }
        c.drawRoundRect(RectF(28f, 36f, 350f, 94f), 28f, 28f, pillBg)
        val badgePaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            color = accent
            textSize = 30f
            typeface = Typeface.create(Typeface.SANS_SERIF, Typeface.BOLD)
        }
        c.drawText(badge, 50f, 76f, badgePaint)

        val routeText = when (route) {
            "bluetooth" -> "BT"
            "wired" -> "AUX"
            "speaker" -> "ALT"
            else -> "AUTO"
        }
        val routePaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            color = t.dim
            textSize = 26f
            typeface = Typeface.create(Typeface.SANS_SERIF, Typeface.BOLD)
            textAlign = Paint.Align.RIGHT
        }
        c.drawText(routeText, size - 28f, 74f, routePaint)

        val titlePaint = TextPaint(Paint.ANTI_ALIAS_FLAG).apply {
            color = t.text
            textSize = 44f
            typeface = Typeface.create(Typeface.SANS_SERIF, Typeface.BOLD)
        }
        val titleText = title.ifBlank { "ComandOS" }
        val titleLayout = StaticLayout.Builder
            .obtain(titleText, 0, titleText.length, titlePaint, size - 56)
            .setAlignment(Layout.Alignment.ALIGN_NORMAL)
            .setMaxLines(1)
            .build()
        c.save()
        c.translate(28f, 118f)
        titleLayout.draw(c)
        c.restore()

        val div = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            color = t.line
            strokeWidth = 2f
        }
        c.drawLine(28f, 186f, size - 28f, 186f, div)

        val content = body.ifBlank { detail }.ifBlank { "Elige una sesión para hablar" }
        val bodyPaint = TextPaint(Paint.ANTI_ALIAS_FLAG).apply {
            color = t.text
            textSize = 34f
            typeface = Typeface.create(Typeface.SANS_SERIF, Typeface.NORMAL)
        }
        val bodyLayout = StaticLayout.Builder
            .obtain(content, 0, content.length, bodyPaint, size - 56)
            .setAlignment(Layout.Alignment.ALIGN_NORMAL)
            .setLineSpacing(6f, 1.0f)
            .setMaxLines(6)
            .build()
        c.save()
        c.translate(28f, 208f)
        bodyLayout.draw(c)
        c.restore()

        return bmp
    }
}
