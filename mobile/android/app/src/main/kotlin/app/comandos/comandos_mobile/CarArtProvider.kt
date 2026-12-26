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
 * via `content://<package>.carart/...` URIs.
 *
 * Android Auto requires `content://` or `android.resource://` URIs (ignoring
 * raw `file://` or oversized IPC bitmaps). This provider renders crisp Orbita
 * dark cards on-demand and caches them under `cacheDir/car-art/`.
 */
class CarArtProvider : ContentProvider() {
    companion object {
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
            .build()

        fun actionIconUri(context: Context, kind: String): Uri = Uri.Builder()
            .scheme("content")
            .authority(authority(context))
            .appendPath("action")
            .appendQueryParameter("kind", kind)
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
        val dir = File(ctx.cacheDir, "car-art").apply { mkdirs() }
        val key = sha16(uri.toString())
        val outFile = File(dir, "$key.png")

        if (!outFile.exists() || outFile.length() == 0L) {
            pruneCache(dir)
            val bmp = when (uri.pathSegments.firstOrNull()) {
                "session" -> renderSessionIcon(
                    label = uri.getQueryParameter("label").orEmpty(),
                    agent = uri.getQueryParameter("agent").orEmpty(),
                    state = uri.getQueryParameter("state").orEmpty(),
                    unread = uri.getQueryParameter("unread") == "1",
                )
                "action" -> renderActionIcon(uri.getQueryParameter("kind").orEmpty())
                "nowplaying" -> renderNowPlayingCard(
                    title = uri.getQueryParameter("title").orEmpty(),
                    state = uri.getQueryParameter("state").orEmpty(),
                    detail = uri.getQueryParameter("detail").orEmpty(),
                    body = uri.getQueryParameter("body").orEmpty(),
                    route = uri.getQueryParameter("route").orEmpty(),
                )
                else -> renderActionIcon("sessions")
            }
            val tmp = File(dir, "$key.tmp")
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
        if (files.size <= 48) return
        files.sortedBy { it.lastModified() }.take(files.size - 32).forEach { it.delete() }
    }

    private fun sha16(s: String): String {
        val bytes = MessageDigest.getInstance("SHA-256").digest(s.toByteArray())
        return bytes.take(8).joinToString("") { "%02x".format(it) }
    }

    private fun accentForSession(state: String, unread: Boolean): Int = when {
        state == "ask" -> Color.parseColor("#F59E0B")     // amber
        state == "limit" -> Color.parseColor("#EF4444")   // red
        state == "work" -> Color.parseColor("#38BDF8")    // cyan
        unread -> Color.parseColor("#A855F7")             // violet
        else -> Color.parseColor("#22C55E")               // emerald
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
        label: String,
        agent: String,
        state: String,
        unread: Boolean,
    ): Bitmap {
        val size = 256
        val bmp = Bitmap.createBitmap(size, size, Bitmap.Config.ARGB_8888)
        val c = Canvas(bmp)
        val accent = accentForSession(state, unread)

        // Dark Orbita rounded tile
        val bgPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            shader = LinearGradient(
                0f, 0f, size.toFloat(), size.toFloat(),
                Color.parseColor("#181C26"), Color.parseColor("#0D1017"),
                Shader.TileMode.CLAMP,
            )
        }
        c.drawRoundRect(RectF(8f, 8f, size - 8f, size - 8f), 44f, 44f, bgPaint)

        // Status border ring
        val ring = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            style = Paint.Style.STROKE
            strokeWidth = 9f
            color = accent
        }
        c.drawRoundRect(RectF(12f, 12f, size - 12f, size - 12f), 42f, 42f, ring)

        // Top-right status dot / alert badge
        val dot = Paint(Paint.ANTI_ALIAS_FLAG).apply { color = accent }
        c.drawCircle(size - 44f, 44f, 16f, dot)

        // Big crisp monogram
        val monoPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            color = Color.WHITE
            textSize = 92f
            typeface = Typeface.create(Typeface.SANS_SERIF, Typeface.BOLD)
            textAlign = Paint.Align.CENTER
        }
        c.drawText(monogram(label), size / 2f, 146f, monoPaint)

        // Bottom agent pill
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

    private fun renderActionIcon(kind: String): Bitmap {
        val size = 256
        val bmp = Bitmap.createBitmap(size, size, Bitmap.Config.ARGB_8888)
        val c = Canvas(bmp)

        val (accent, symbol, caption) = when (kind) {
            "send" -> Triple(Color.parseColor("#22C55E"), "➤", "ENVIAR")
            "repeat" -> Triple(Color.parseColor("#38BDF8"), "↻", "REPETIR")
            "interrupt" -> Triple(Color.parseColor("#F59E0B"), "❚❚", "CALLAR")
            "approve" -> Triple(Color.parseColor("#10B981"), "✓", "APROBAR")
            "reject" -> Triple(Color.parseColor("#EF4444"), "✕", "RECHAZAR")
            "hangup" -> Triple(Color.parseColor("#EF4444"), "✕", "COLGAR")
            "refresh" -> Triple(Color.parseColor("#94A3B8"), "↻", "ACTUALIZAR")
            else -> Triple(Color.parseColor("#38BDF8"), "●", "AUTO")
        }

        val bg = Paint(Paint.ANTI_ALIAS_FLAG).apply { color = Color.parseColor("#141821") }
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
            color = Color.WHITE
            textSize = 28f
            typeface = Typeface.create(Typeface.SANS_SERIF, Typeface.BOLD)
            textAlign = Paint.Align.CENTER
        }
        c.drawText(caption, size / 2f, 212f, capPaint)
        return bmp
    }

    private fun renderNowPlayingCard(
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
            "listening" -> Pair(Color.parseColor("#22C55E"), "● ESCUCHANDO")
            "speaking" -> Pair(Color.parseColor("#38BDF8"), "● HABLANDO")
            "askPending" -> Pair(Color.parseColor("#F59E0B"), "▲ PERMISO")
            "committing", "connecting" -> Pair(Color.parseColor("#A855F7"), "● CONECTANDO")
            "held" -> Pair(Color.parseColor("#94A3B8"), "❚❚ EN PAUSA")
            else -> Pair(Color.parseColor("#64748B"), "● COMANDOS")
        }

        // Rich dark card background
        val bg = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            shader = LinearGradient(
                0f, 0f, 0f, size.toFloat(),
                Color.parseColor("#161B26"), Color.parseColor("#0B0E14"),
                Shader.TileMode.CLAMP,
            )
        }
        c.drawRect(0f, 0f, size.toFloat(), size.toFloat(), bg)

        // Top accent bar
        val bar = Paint(Paint.ANTI_ALIAS_FLAG).apply { color = accent }
        c.drawRect(0f, 0f, size.toFloat(), 14f, bar)

        // Status pill
        val pillBg = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            color = Color.argb(50, Color.red(accent), Color.green(accent), Color.blue(accent))
        }
        c.drawRoundRect(RectF(28f, 36f, 340f, 94f), 28f, 28f, pillBg)
        val badgePaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            color = accent
            textSize = 30f
            typeface = Typeface.create(Typeface.SANS_SERIF, Typeface.BOLD)
        }
        c.drawText(badge, 50f, 76f, badgePaint)

        // Route label top-right
        val routeText = when (route) {
            "bluetooth" -> "BT"
            "wired" -> "AUX"
            "speaker" -> "ALT"
            else -> "AUTO"
        }
        val routePaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            color = Color.parseColor("#94A3B8")
            textSize = 26f
            typeface = Typeface.create(Typeface.SANS_SERIF, Typeface.BOLD)
            textAlign = Paint.Align.RIGHT
        }
        c.drawText(routeText, size - 28f, 74f, routePaint)

        // Session title
        val titlePaint = TextPaint(Paint.ANTI_ALIAS_FLAG).apply {
            color = Color.WHITE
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

        // Divider
        val div = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            color = Color.parseColor("#252C3B")
            strokeWidth = 2f
        }
        c.drawLine(28f, 186f, size - 28f, 186f, div)

        // Live body preview (draft / reply / permission / detail)
        val content = body.ifBlank { detail }.ifBlank { "Elige una sesión para hablar" }
        val bodyPaint = TextPaint(Paint.ANTI_ALIAS_FLAG).apply {
            color = Color.parseColor("#E2E8F0")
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
