package app.comandos.comandos_mobile

import android.content.ContentResolver
import android.net.Uri
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.support.v4.media.MediaBrowserCompat
import android.support.v4.media.MediaDescriptionCompat
import android.support.v4.media.MediaMetadataCompat
import android.support.v4.media.session.MediaSessionCompat
import android.support.v4.media.session.PlaybackStateCompat
import androidx.media.MediaBrowserServiceCompat
import java.util.concurrent.ConcurrentHashMap

/**
 * Rich Android Auto dashboard experience via [MediaBrowserServiceCompat] +
 * [CarArtProvider] (`content://` live artwork) + vector drawables.
 *
 * - 3 top-level `FLAG_BROWSABLE` tabs with crisp app vector icons:
 *   1. `Sesiones`: grouped with section headers ("Requieren atención" / "Activas"),
 *      custom per-session Orbita status icons, agent badge & last-reply preview.
 *   2. `Permisos`: dedicated quick-triage list of sessions waiting for approval.
 *   3. `Controles`: large color-coded action cards for Enviar / Repetir / Callar /
 *      Aprobar / Rechazar / Colgar.
 * - Now Playing + Coolwalk split-screen widget:
 *   - Live 512×512 canvas status card (`METADATA_KEY_ALBUM_ART_URI`) showing state,
 *     session name, Bluetooth route, and live spoken draft or reply preview.
 *   - Native custom vector transport buttons (`Enviar`, `Repetir`, `Aprobar`, `Colgar`).
 *   - Native Playback Queue (`setQueue`) listing all active sessions for 1-tap switching.
 *   - Voice search (`onPlayFromSearch`) to launch any session by name.
 */
class ComandosCarMediaService : MediaBrowserServiceCompat() {
    companion object {
        private const val ROOT_ID = "comandos_root"
        private const val TAB_SESSIONS = "tab:sessions"
        private const val TAB_ALERTS = "tab:alerts"
        private const val TAB_CONTROLS = "tab:controls"
        private const val ITEM_REFRESH = "action:refresh"
        private const val ITEM_EMPTY = "action:empty"
        private const val PREFIX_SESSION = "session:"
        private const val PREFIX_CMD = "cmd:"

        private const val ACTION_SEND = "comandos.action.SEND"
        private const val ACTION_REPEAT = "comandos.action.REPEAT"
        private const val ACTION_INTERRUPT = "comandos.action.INTERRUPT"
        private const val ACTION_APPROVE = "comandos.action.APPROVE"
        private const val ACTION_REJECT = "comandos.action.REJECT"
        private const val ACTION_HANGUP = "comandos.action.HANGUP"

        // Standard Android Auto content style & grouping keys.
        private const val EXTRA_CONTENT_STYLE_SUPPORTED =
            "android.media.browse.CONTENT_STYLE_SUPPORTED"
        private const val EXTRA_CONTENT_STYLE_PLAYABLE_HINT =
            "android.media.browse.CONTENT_STYLE_PLAYABLE_HINT"
        private const val EXTRA_CONTENT_STYLE_BROWSABLE_HINT =
            "android.media.browse.CONTENT_STYLE_BROWSABLE_HINT"
        private const val EXTRA_CONTENT_STYLE_GROUP_TITLE_HINT =
            "android.media.browse.CONTENT_STYLE_GROUP_TITLE_HINT"
        private const val CONTENT_STYLE_LIST = 1

        @Volatile
        var active: Boolean = false
            private set
    }

    private data class SessionEntry(
        val mediaId: String,
        val queueId: Long,
        val session: String,
        val title: String,
        val pane: String?,
        val agent: String,
        val state: String,
        val unread: Boolean,
        val subtitle: String,
        val askQuestion: String,
    )

    private lateinit var mediaSession: MediaSessionCompat
    private val mainHandler = Handler(Looper.getMainLooper())
    private val sessionMap = ConcurrentHashMap<String, SessionEntry>()
    private val queueMap = ConcurrentHashMap<Long, SessionEntry>()
    @Volatile
    private var cachedSessions: List<SessionEntry> = emptyList()
    private var lastState: Map<String, Any?> = NativeBridge.lastCarCallState
    private var lastPublishedSig: String? = null
    private var lastPublishMs: Long = 0L
    private var pendingPublishRunnable: Runnable? = null

    private fun stateSignature(st: Map<String, Any?>): String = listOf(
        st["active"],
        st["sessionTitle"],
        st["state"],
        st["route"],
        st["detail"],
        st["draft"],
        st["preview"],
        st["askText"],
        st["error"],
    ).joinToString("|") { it?.toString().orEmpty() }

    private fun isUrgentStateChange(prev: Map<String, Any?>, next: Map<String, Any?>): Boolean =
        prev["active"] != next["active"] ||
            prev["state"] != next["state"] ||
            prev["sessionTitle"] != next["sessionTitle"] ||
            prev["askText"] != next["askText"] ||
            prev["error"] != next["error"]

    private val callListener: (Map<String, Any?>) -> Unit = { st ->
        val prev = lastState
        val sig = stateSignature(st)
        if (sig != lastPublishedSig) {
            lastState = st
            val now = SystemClock.elapsedRealtime()
            val urgent = isUrgentStateChange(prev, st)
            val elapsed = now - lastPublishMs
            pendingPublishRunnable?.let(mainHandler::removeCallbacks)
            pendingPublishRunnable = null
            if (urgent || elapsed >= 350L) {
                lastPublishedSig = sig
                lastPublishMs = now
                publishState(st)
                notifyChildrenChanged(TAB_CONTROLS)
            } else {
                val delay = (350L - elapsed).coerceAtLeast(50L)
                val r = Runnable {
                    pendingPublishRunnable = null
                    val cur = lastState
                    lastPublishedSig = stateSignature(cur)
                    lastPublishMs = SystemClock.elapsedRealtime()
                    publishState(cur)
                    notifyChildrenChanged(TAB_CONTROLS)
                }
                pendingPublishRunnable = r
                mainHandler.postDelayed(r, delay)
            }
        }
    }

    private val themeListener: () -> Unit = {
        lastPublishedSig = null
        publishState(lastState)
        if (cachedSessions.isNotEmpty()) updateQueue(cachedSessions)
        notifyChildrenChanged(TAB_SESSIONS)
        notifyChildrenChanged(TAB_ALERTS)
        notifyChildrenChanged(TAB_CONTROLS)
    }

    override fun onCreate() {
        super.onCreate()
        active = true

        mediaSession = MediaSessionCompat(this, "ComandOSAuto").apply {
            setCallback(sessionCallback)
            setQueueTitle("Cambiar sesión")
            isActive = true
        }
        sessionToken = mediaSession.sessionToken

        NativeBridge.addCarCallStateListener(callListener)
        NativeBridge.addCarThemeListener(themeListener)
        publishState(NativeBridge.lastCarCallState)
    }

    override fun onDestroy() {
        active = false
        pendingPublishRunnable?.let(mainHandler::removeCallbacks)
        pendingPublishRunnable = null
        NativeBridge.removeCarCallStateListener(callListener)
        NativeBridge.removeCarThemeListener(themeListener)
        mediaSession.isActive = false
        mediaSession.release()
        EngineHolder.releaseIfIdle()
        super.onDestroy()
    }

    override fun onGetRoot(
        clientPackageName: String,
        clientUid: Int,
        rootHints: Bundle?,
    ): BrowserRoot {
        try {
            EngineHolder.ensureHeadless(applicationContext)
        } catch (_: Exception) {
        }
        val extras = Bundle().apply {
            putBoolean(EXTRA_CONTENT_STYLE_SUPPORTED, true)
            putInt(EXTRA_CONTENT_STYLE_PLAYABLE_HINT, CONTENT_STYLE_LIST)
            putInt(EXTRA_CONTENT_STYLE_BROWSABLE_HINT, CONTENT_STYLE_LIST)
        }
        return BrowserRoot(ROOT_ID, extras)
    }

    private fun drawableUri(resId: Int): Uri = Uri.Builder()
        .scheme(ContentResolver.SCHEME_ANDROID_RESOURCE)
        .authority(resources.getResourcePackageName(resId))
        .appendPath(resources.getResourceTypeName(resId))
        .appendPath(resources.getResourceEntryName(resId))
        .build()

    private fun browsableTab(
        id: String,
        title: String,
        subtitle: String,
        iconRes: Int,
    ): MediaBrowserCompat.MediaItem {
        val extras = Bundle().apply {
            putInt(EXTRA_CONTENT_STYLE_PLAYABLE_HINT, CONTENT_STYLE_LIST)
            putInt(EXTRA_CONTENT_STYLE_BROWSABLE_HINT, CONTENT_STYLE_LIST)
        }
        val desc = MediaDescriptionCompat.Builder()
            .setMediaId(id)
            .setTitle(title)
            .setSubtitle(subtitle)
            .setIconUri(drawableUri(iconRes))
            .setExtras(extras)
            .build()
        return MediaBrowserCompat.MediaItem(desc, MediaBrowserCompat.MediaItem.FLAG_BROWSABLE)
    }

    private fun playableItem(
        id: String,
        title: String,
        subtitle: String,
        iconUri: Uri,
        groupTitle: String? = null,
    ): MediaBrowserCompat.MediaItem {
        val extras = Bundle().apply {
            if (!groupTitle.isNullOrBlank()) {
                putString(EXTRA_CONTENT_STYLE_GROUP_TITLE_HINT, groupTitle)
            }
        }
        val desc = MediaDescriptionCompat.Builder()
            .setMediaId(id)
            .setTitle(title)
            .setSubtitle(subtitle)
            .setIconUri(iconUri)
            .setExtras(extras)
            .build()
        return MediaBrowserCompat.MediaItem(desc, MediaBrowserCompat.MediaItem.FLAG_PLAYABLE)
    }

    private fun parseSessions(raw: List<Map<String, String>>): List<SessionEntry> {
        val out = mutableListOf<SessionEntry>()
        sessionMap.clear()
        queueMap.clear()
        var qid = 1L
        for (entry in raw) {
            val session = entry["session"] ?: continue
            val title = (entry["title"] ?: session).take(56)
            val pane = entry["pane"]?.takeIf { it.isNotBlank() }
            val agent = entry["agent"].orEmpty()
            val state = entry["state"] ?: "idle"
            val unread = entry["unread"] == "1"
            val subtitle = (entry["subtitle"] ?: "Toca para Modo Auto").take(90)
            val askQuestion = entry["askQuestion"].orEmpty()
            val mediaId = "$PREFIX_SESSION$session|${pane.orEmpty()}"
            val item = SessionEntry(
                mediaId = mediaId,
                queueId = qid++,
                session = session,
                title = title,
                pane = pane,
                agent = agent,
                state = state,
                unread = unread,
                subtitle = subtitle,
                askQuestion = askQuestion,
            )
            sessionMap[mediaId] = item
            queueMap[item.queueId] = item
            out.add(item)
        }
        cachedSessions = out
        updateQueue(out)
        return out
    }

    private fun updateQueue(entries: List<SessionEntry>) {
        val q = entries.take(15).map { s ->
            val desc = MediaDescriptionCompat.Builder()
                .setMediaId(s.mediaId)
                .setTitle(s.title)
                .setSubtitle(s.subtitle)
                .setIconUri(CarArtProvider.sessionIconUri(this, s.title, s.agent, s.state, s.unread))
                .build()
            MediaSessionCompat.QueueItem(desc, s.queueId)
        }
        mediaSession.setQueue(q)
    }

    override fun onLoadChildren(
        parentId: String,
        result: Result<MutableList<MediaBrowserCompat.MediaItem>>,
    ) {
        when (parentId) {
            ROOT_ID -> {
                val tabs = mutableListOf(
                    browsableTab(
                        id = TAB_SESSIONS,
                        title = "Sesiones",
                        subtitle = "Tus sesiones activas de IA",
                        iconRes = R.drawable.ic_car_sessions,
                    ),
                    browsableTab(
                        id = TAB_ALERTS,
                        title = "Permisos",
                        subtitle = "Sesiones esperando aprobación",
                        iconRes = R.drawable.ic_car_alerts,
                    ),
                    browsableTab(
                        id = TAB_CONTROLS,
                        title = "Controles",
                        subtitle = "Enviar, repetir, aprobar o colgar",
                        iconRes = R.drawable.ic_car_controls,
                    ),
                )
                result.sendResult(tabs)
            }

            TAB_SESSIONS -> {
                result.detach()
                NativeBridge.carListSessions(applicationContext) { raw, err ->
                    val parsed = parseSessions(raw)
                    val items = mutableListOf<MediaBrowserCompat.MediaItem>()

                    if (parsed.isEmpty()) {
                        val msg = err ?: "Sin sesiones activas. Abre ComandOS en tu cel."
                        items.add(
                            playableItem(
                                id = ITEM_EMPTY,
                                title = "Sin sesiones disponibles",
                                subtitle = msg,
                                iconUri = CarArtProvider.actionIconUri(this, "refresh"),
                            ),
                        )
                    } else {
                        for (s in parsed) {
                            val group = if (s.state == "ask" || s.state == "limit" || s.unread) {
                                "Requieren atención"
                            } else {
                                "Sesiones activas"
                            }
                            items.add(
                                playableItem(
                                    id = s.mediaId,
                                    title = s.title,
                                    subtitle = s.subtitle,
                                    iconUri = CarArtProvider.sessionIconUri(
                                        this,
                                        s.title,
                                        s.agent,
                                        s.state,
                                        s.unread,
                                    ),
                                    groupTitle = group,
                                ),
                            )
                        }
                    }

                    items.add(
                        playableItem(
                            id = ITEM_REFRESH,
                            title = "Actualizar sesiones",
                            subtitle = "Recargar lista desde tu computadora",
                            iconUri = CarArtProvider.actionIconUri(this, "refresh"),
                            groupTitle = "Acciones",
                        ),
                    )
                    result.sendResult(items)
                }
            }

            TAB_ALERTS -> {
                result.detach()
                NativeBridge.carListSessions(applicationContext) { raw, err ->
                    val parsed = parseSessions(raw)
                    val urgent = parsed.filter { it.state == "ask" || it.state == "limit" || it.unread }
                    val items = mutableListOf<MediaBrowserCompat.MediaItem>()
                    if (urgent.isEmpty()) {
                        items.add(
                            playableItem(
                                id = ITEM_REFRESH,
                                title = "Todo al día",
                                subtitle = err ?: "No hay permisos ni alertas pendientes · Toca para actualizar",
                                iconUri = CarArtProvider.actionIconUri(this, "approve"),
                            ),
                        )
                    } else {
                        for (s in urgent) {
                            val group = if (s.state == "ask") "Permisos pendientes" else "Respuestas nuevas"
                            items.add(
                                playableItem(
                                    id = s.mediaId,
                                    title = s.title,
                                    subtitle = s.askQuestion.ifBlank { s.subtitle },
                                    iconUri = CarArtProvider.sessionIconUri(
                                        this,
                                        s.title,
                                        s.agent,
                                        s.state,
                                        s.unread,
                                    ),
                                    groupTitle = group,
                                ),
                            )
                        }
                    }
                    result.sendResult(items)
                }
            }

            TAB_CONTROLS -> {
                val st = lastState
                val isActive = st["active"] == true
                val title = (st["sessionTitle"] as? String)?.takeIf { it.isNotBlank() } ?: "Sin llamada"
                val detail = (st["detail"] as? String)?.takeIf { it.isNotBlank() }
                    ?: if (isActive) "Modo Auto activo" else "Elige una sesión en la pestaña Sesiones"
                val draft = (st["draft"] as? String)?.trim().orEmpty()
                val askText = (st["askText"] as? String)?.trim().orEmpty()
                val isAsk = (st["state"] as? String) == "askPending"

                val items = mutableListOf<MediaBrowserCompat.MediaItem>()
                if (!isActive) {
                    items.add(
                        playableItem(
                            id = ITEM_REFRESH,
                            title = "Sin llamada activa",
                            subtitle = "Ve a Sesiones y toca una para arrancar Modo Auto",
                            iconUri = CarArtProvider.actionIconUri(this, "sessions"),
                        ),
                    )
                } else {
                    if (isAsk) {
                        items.add(
                            playableItem(
                                id = "${PREFIX_CMD}approve",
                                title = "Aprobar permiso",
                                subtitle = askText.ifEmpty { title },
                                iconUri = CarArtProvider.actionIconUri(this, "approve"),
                                groupTitle = "Permiso en $title",
                            ),
                        )
                        items.add(
                            playableItem(
                                id = "${PREFIX_CMD}reject",
                                title = "Rechazar permiso",
                                subtitle = askText.ifEmpty { title },
                                iconUri = CarArtProvider.actionIconUri(this, "reject"),
                                groupTitle = "Permiso en $title",
                            ),
                        )
                    }
                    items.add(
                        playableItem(
                            id = "${PREFIX_CMD}send",
                            title = "Enviar borrador",
                            subtitle = if (draft.isNotEmpty()) draft.take(80) else "$title · $detail",
                            iconUri = CarArtProvider.actionIconUri(this, "send"),
                            groupTitle = "Llamada activa · $title",
                        ),
                    )
                    items.add(
                        playableItem(
                            id = "${PREFIX_CMD}repeat",
                            title = "Repetir última respuesta",
                            subtitle = "Escuchar el último mensaje de $title",
                            iconUri = CarArtProvider.actionIconUri(this, "repeat"),
                            groupTitle = "Llamada activa · $title",
                        ),
                    )
                    items.add(
                        playableItem(
                            id = "${PREFIX_CMD}interrupt",
                            title = "Interrumpir voz",
                            subtitle = "Callar y volver a escuchar",
                            iconUri = CarArtProvider.actionIconUri(this, "interrupt"),
                            groupTitle = "Llamada activa · $title",
                        ),
                    )
                    items.add(
                        playableItem(
                            id = "${PREFIX_CMD}hangup",
                            title = "Colgar Modo Auto",
                            subtitle = "Terminar llamada de $title",
                            iconUri = CarArtProvider.actionIconUri(this, "hangup"),
                            groupTitle = "Llamada activa · $title",
                        ),
                    )
                }
                result.sendResult(items)
            }

            else -> result.sendResult(mutableListOf())
        }
    }

    private fun dispatch(action: String) {
        NativeBridge.carCallAction(applicationContext, action) { _ -> }
    }

    private fun startSessionCall(session: String, title: String, pane: String?) {
        publishState(
            mapOf(
                "active" to true,
                "session" to session,
                "sessionTitle" to title,
                "state" to "connecting",
                "detail" to "Conectando Modo Auto…",
                "route" to "bluetooth",
            ),
        )
        NativeBridge.carStartCall(
            applicationContext,
            session = session,
            title = title,
            pane = pane,
        ) { ok, err ->
            if (!ok && err != null) {
                publishState(
                    mapOf(
                        "active" to false,
                        "sessionTitle" to title,
                        "detail" to err,
                        "error" to err,
                    ),
                )
            }
        }
    }

    private val sessionCallback = object : MediaSessionCompat.Callback() {
        override fun onPlayFromMediaId(mediaId: String?, extras: Bundle?) {
            val id = mediaId ?: return
            if (id == ITEM_REFRESH || id == ITEM_EMPTY) {
                notifyChildrenChanged(TAB_SESSIONS)
                notifyChildrenChanged(TAB_ALERTS)
                notifyChildrenChanged(TAB_CONTROLS)
                return
            }
            if (id.startsWith(PREFIX_CMD)) {
                dispatch(id.removePrefix(PREFIX_CMD))
                return
            }
            if (!id.startsWith(PREFIX_SESSION)) return

            val cached = sessionMap[id]
            if (cached != null) {
                startSessionCall(cached.session, cached.title, cached.pane)
            } else {
                val body = id.removePrefix(PREFIX_SESSION)
                val parts = body.split("|", limit = 2)
                startSessionCall(parts[0], parts[0], parts.getOrNull(1)?.takeIf { it.isNotBlank() })
            }
        }

        override fun onSkipToQueueItem(id: Long) {
            val entry = queueMap[id] ?: return
            startSessionCall(entry.session, entry.title, entry.pane)
        }

        override fun onPlayFromSearch(query: String?, extras: Bundle?) {
            val q = query?.trim().orEmpty().lowercase()
            val match = if (q.isNotEmpty()) {
                cachedSessions.firstOrNull {
                    it.title.lowercase().contains(q) || it.session.lowercase().contains(q)
                }
            } else {
                cachedSessions.firstOrNull()
            }
            if (match != null) {
                startSessionCall(match.session, match.title, match.pane)
            } else {
                NativeBridge.carListSessions(applicationContext) { raw, _ ->
                    val parsed = parseSessions(raw)
                    val target = parsed.firstOrNull {
                        q.isNotEmpty() && (it.title.lowercase().contains(q) || it.session.lowercase().contains(q))
                    } ?: parsed.firstOrNull()
                    if (target != null) {
                        startSessionCall(target.session, target.title, target.pane)
                    }
                }
            }
        }

        override fun onPlay() {
            val st = lastState
            if (st["active"] != true) {
                notifyChildrenChanged(TAB_SESSIONS)
                return
            }
            val callState = st["state"] as? String ?: ""
            val hasDraft = (st["draft"] as? String)?.trim().orEmpty().isNotEmpty()
            when {
                callState == "askPending" -> dispatch("approve")
                hasDraft -> dispatch("send")
                callState == "speaking" -> dispatch("interrupt")
                else -> dispatch("repeat")
            }
        }

        override fun onPause() {
            // When VoiceCallService holds an active Telecom/HFP call, Android Auto
            // automatically sends media onPause/onStop while switching audio to HFP.
            // Ignore system media pause during an active call unless explicitly
            // triggered via custom actions or Controles; only interrupt if speaking.
            val st = lastState
            if (st["active"] != true) return
            val callState = st["state"] as? String ?: ""
            if (callState == "speaking") {
                dispatch("interrupt")
            }
        }

        override fun onStop() {
            // Never auto-hangup an active Telecom phone call from a system
            // MediaSession stop (Android Auto fires onStop when HFP takes over
            // from media). Explicit hangup uses ACTION_HANGUP, Controles tab,
            // or the car's native Telecom steering-wheel Hang-Up button.
            if (!VoiceCallService.running) {
                dispatch("hangup")
            }
        }

        override fun onSkipToNext() {
            val st = lastState
            val hasDraft = (st["draft"] as? String)?.trim().orEmpty().isNotEmpty()
            if (hasDraft) dispatch("send") else dispatch("repeat")
        }

        override fun onSkipToPrevious() {
            dispatch("repeat")
        }

        override fun onCustomAction(action: String?, extras: Bundle?) {
            when (action) {
                ACTION_SEND -> dispatch("send")
                ACTION_REPEAT -> dispatch("repeat")
                ACTION_INTERRUPT -> dispatch("interrupt")
                ACTION_APPROVE -> dispatch("approve")
                ACTION_REJECT -> dispatch("reject")
                ACTION_HANGUP -> dispatch("hangup")
            }
        }
    }

    private fun publishState(st: Map<String, Any?>) {
        val isActive = st["active"] == true
        val title = (st["sessionTitle"] as? String)?.takeIf { it.isNotBlank() } ?: "ComandOS"
        val callState = st["state"] as? String ?: "idle"
        val route = st["route"] as? String ?: "bluetooth"
        val detail = (st["detail"] as? String)?.takeIf { it.isNotBlank() }
            ?: if (isActive) "Modo Auto activo" else "Abre la pestaña Sesiones"
        val draft = (st["draft"] as? String)?.trim().orEmpty()
        val preview = (st["preview"] as? String)?.trim().orEmpty()
        val askText = (st["askText"] as? String)?.trim().orEmpty()
        val error = (st["error"] as? String)?.trim().orEmpty()
        val hasDraft = draft.isNotEmpty()
        val isSpeaking = callState == "speaking"
        val isAsk = callState == "askPending"

        val bodyText = when {
            error.isNotEmpty() -> error
            isAsk && askText.isNotEmpty() -> "Permiso: $askText"
            hasDraft -> "Borrador: $draft"
            preview.isNotEmpty() -> preview
            else -> detail
        }

        val artUri = CarArtProvider.nowPlayingUri(
            context = this,
            title = title,
            state = if (isActive) callState else "idle",
            detail = detail,
            body = bodyText,
            route = route,
            version = 1L,
        ).toString()

        val metadata = MediaMetadataCompat.Builder()
            .putString(MediaMetadataCompat.METADATA_KEY_TITLE, title)
            .putString(MediaMetadataCompat.METADATA_KEY_ARTIST, detail)
            .putString(MediaMetadataCompat.METADATA_KEY_ALBUM, bodyText.take(160))
            .putString(MediaMetadataCompat.METADATA_KEY_ALBUM_ART_URI, artUri)
            .putString(MediaMetadataCompat.METADATA_KEY_ART_URI, artUri)
            .putString(MediaMetadataCompat.METADATA_KEY_DISPLAY_ICON_URI, artUri)
            .build()
        mediaSession.setMetadata(metadata)

        val pbState = when {
            !isActive -> PlaybackStateCompat.STATE_NONE
            callState == "connecting" || callState == "committing" -> PlaybackStateCompat.STATE_BUFFERING
            else -> PlaybackStateCompat.STATE_PLAYING
        }

        val actions = PlaybackStateCompat.ACTION_PLAY or
            PlaybackStateCompat.ACTION_PAUSE or
            PlaybackStateCompat.ACTION_PLAY_PAUSE or
            PlaybackStateCompat.ACTION_STOP or
            PlaybackStateCompat.ACTION_PLAY_FROM_MEDIA_ID or
            PlaybackStateCompat.ACTION_PLAY_FROM_SEARCH or
            PlaybackStateCompat.ACTION_SKIP_TO_QUEUE_ITEM or
            PlaybackStateCompat.ACTION_SKIP_TO_NEXT or
            PlaybackStateCompat.ACTION_SKIP_TO_PREVIOUS

        val stateBuilder = PlaybackStateCompat.Builder()
            .setActions(actions)
            .setState(pbState, PlaybackStateCompat.PLAYBACK_POSITION_UNKNOWN, 1.0f)

        if (isActive) {
            if (isAsk) {
                stateBuilder.addCustomAction(ACTION_APPROVE, "Aprobar", R.drawable.ic_car_approve)
                stateBuilder.addCustomAction(ACTION_REJECT, "Rechazar", R.drawable.ic_car_reject)
            } else {
                if (hasDraft) {
                    stateBuilder.addCustomAction(ACTION_SEND, "Enviar", R.drawable.ic_car_send)
                }
                if (isSpeaking) {
                    stateBuilder.addCustomAction(ACTION_INTERRUPT, "Interrumpir", R.drawable.ic_car_stop_voice)
                } else {
                    stateBuilder.addCustomAction(ACTION_REPEAT, "Repetir", R.drawable.ic_car_repeat)
                }
            }
            stateBuilder.addCustomAction(ACTION_HANGUP, "Colgar", R.drawable.ic_car_hangup)
        }

        mediaSession.setPlaybackState(stateBuilder.build())
    }
}
