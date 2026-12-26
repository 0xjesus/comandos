package app.comandos.comandos_mobile

import android.net.Uri
import android.os.Bundle
import android.support.v4.media.MediaBrowserCompat
import android.support.v4.media.MediaDescriptionCompat
import android.support.v4.media.MediaMetadataCompat
import android.support.v4.media.session.MediaSessionCompat
import android.support.v4.media.session.PlaybackStateCompat
import androidx.media.MediaBrowserServiceCompat
import java.util.concurrent.ConcurrentHashMap

/**
 * Android Auto entry point using [MediaBrowserServiceCompat].
 *
 * Android Auto 18+ requires ROOT children to be `FLAG_BROWSABLE` tabs (never
 * bare `FLAG_PLAYABLE` items at root, or the browse UI collapses to Play/Stop):
 * - Tab 1 ("Sesiones"): vertical list of active AI sessions; tap one to start Modo Auto.
 * - Tab 2 ("Controles"): one-tap rows for Enviar / Repetir / Interrumpir / Aprobar / Rechazar / Colgar.
 * - Now Playing view: live session title, status, draft/reply preview + custom actions.
 */
class ComandosCarMediaService : MediaBrowserServiceCompat() {
    companion object {
        private const val ROOT_ID = "comandos_root"
        private const val TAB_SESSIONS = "tab:sessions"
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

        // Standard Android Auto content style keys.
        private const val EXTRA_CONTENT_STYLE_SUPPORTED =
            "android.media.browse.CONTENT_STYLE_SUPPORTED"
        private const val EXTRA_CONTENT_STYLE_PLAYABLE_HINT =
            "android.media.browse.CONTENT_STYLE_PLAYABLE_HINT"
        private const val EXTRA_CONTENT_STYLE_BROWSABLE_HINT =
            "android.media.browse.CONTENT_STYLE_BROWSABLE_HINT"
        private const val CONTENT_STYLE_LIST = 1

        @Volatile
        var active: Boolean = false
            private set
    }

    private lateinit var mediaSession: MediaSessionCompat
    private val sessionMeta = ConcurrentHashMap<String, Triple<String, String, String?>>()
    private var lastState: Map<String, Any?> = NativeBridge.lastCarCallState

    private val callListener: (Map<String, Any?>) -> Unit = { st ->
        lastState = st
        publishState(st)
        notifyChildrenChanged(TAB_CONTROLS)
    }

    override fun onCreate() {
        super.onCreate()
        active = true

        mediaSession = MediaSessionCompat(this, "ComandOSAuto").apply {
            setCallback(sessionCallback)
            isActive = true
        }
        sessionToken = mediaSession.sessionToken

        NativeBridge.addCarCallStateListener(callListener)
        publishState(NativeBridge.lastCarCallState)
    }

    override fun onDestroy() {
        active = false
        NativeBridge.removeCarCallStateListener(callListener)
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

    private fun androidResUri(resId: Int): Uri =
        Uri.parse("android.resource://android/$resId")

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
            .setIconUri(androidResUri(iconRes))
            .setExtras(extras)
            .build()
        return MediaBrowserCompat.MediaItem(desc, MediaBrowserCompat.MediaItem.FLAG_BROWSABLE)
    }

    override fun onLoadChildren(
        parentId: String,
        result: Result<MutableList<MediaBrowserCompat.MediaItem>>,
    ) {
        when (parentId) {
            ROOT_ID -> {
                // Top-level Android Auto tabs MUST be FLAG_BROWSABLE.
                val tabs = mutableListOf(
                    browsableTab(
                        id = TAB_SESSIONS,
                        title = "Sesiones",
                        subtitle = "Elige una sesión para Modo Auto",
                        iconRes = android.R.drawable.ic_menu_agenda,
                    ),
                    browsableTab(
                        id = TAB_CONTROLS,
                        title = "Controles",
                        subtitle = "Enviar, repetir, aprobar o colgar",
                        iconRes = android.R.drawable.ic_btn_speak_now,
                    ),
                )
                result.sendResult(tabs)
            }

            TAB_SESSIONS -> {
                result.detach()
                NativeBridge.carListSessions(applicationContext) { list, err ->
                    val items = mutableListOf<MediaBrowserCompat.MediaItem>()
                    sessionMeta.clear()

                    if (list.isEmpty()) {
                        val msg = err ?: "Sin sesiones activas. Abre ComandOS en el cel."
                        items.add(
                            playableItem(
                                id = ITEM_EMPTY,
                                title = "Sin sesiones disponibles",
                                subtitle = msg,
                            ),
                        )
                    } else {
                        for (entry in list) {
                            val session = entry["session"] ?: continue
                            val title = (entry["title"] ?: session).take(60)
                            val pane = entry["pane"]?.takeIf { it.isNotBlank() }
                            val subtitle = (entry["subtitle"] ?: "Toca para iniciar Modo Auto").take(80)
                            val mediaId = "$PREFIX_SESSION$session|${pane.orEmpty()}"
                            sessionMeta[mediaId] = Triple(session, title, pane)
                            items.add(playableItem(mediaId, title, subtitle))
                        }
                    }

                    items.add(
                        playableItem(
                            id = ITEM_REFRESH,
                            title = "Actualizar sesiones",
                            subtitle = "Recargar lista desde tu computadora",
                        ),
                    )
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
                            subtitle = "Ve a Sesiones y toca una para iniciar Modo Auto",
                        ),
                    )
                } else {
                    if (isAsk) {
                        items.add(
                            playableItem(
                                id = "${PREFIX_CMD}approve",
                                title = "Aprobar permiso",
                                subtitle = askText.ifEmpty { title },
                            ),
                        )
                        items.add(
                            playableItem(
                                id = "${PREFIX_CMD}reject",
                                title = "Rechazar permiso",
                                subtitle = askText.ifEmpty { title },
                            ),
                        )
                    }
                    items.add(
                        playableItem(
                            id = "${PREFIX_CMD}send",
                            title = "Enviar borrador",
                            subtitle = if (draft.isNotEmpty()) draft.take(80) else "($title · $detail)",
                        ),
                    )
                    items.add(
                        playableItem(
                            id = "${PREFIX_CMD}repeat",
                            title = "Repetir última respuesta",
                            subtitle = title,
                        ),
                    )
                    items.add(
                        playableItem(
                            id = "${PREFIX_CMD}interrupt",
                            title = "Interrumpir voz",
                            subtitle = "Callar y volver a escuchar",
                        ),
                    )
                    items.add(
                        playableItem(
                            id = "${PREFIX_CMD}hangup",
                            title = "Colgar Modo Auto",
                            subtitle = "Terminar llamada de $title",
                        ),
                    )
                }
                result.sendResult(items)
            }

            else -> result.sendResult(mutableListOf())
        }
    }

    private fun playableItem(
        id: String,
        title: String,
        subtitle: String,
    ): MediaBrowserCompat.MediaItem {
        val desc = MediaDescriptionCompat.Builder()
            .setMediaId(id)
            .setTitle(title)
            .setSubtitle(subtitle)
            .build()
        return MediaBrowserCompat.MediaItem(desc, MediaBrowserCompat.MediaItem.FLAG_PLAYABLE)
    }

    private fun dispatch(action: String) {
        NativeBridge.carCallAction(applicationContext, action) { _ -> }
    }

    private val sessionCallback = object : MediaSessionCompat.Callback() {
        override fun onPlayFromMediaId(mediaId: String?, extras: Bundle?) {
            val id = mediaId ?: return
            if (id == ITEM_REFRESH || id == ITEM_EMPTY) {
                notifyChildrenChanged(TAB_SESSIONS)
                notifyChildrenChanged(TAB_CONTROLS)
                return
            }
            if (id.startsWith(PREFIX_CMD)) {
                dispatch(id.removePrefix(PREFIX_CMD))
                return
            }
            if (!id.startsWith(PREFIX_SESSION)) return

            val cached = sessionMeta[id]
            val session: String
            val title: String
            val pane: String?
            if (cached != null) {
                session = cached.first
                title = cached.second
                pane = cached.third
            } else {
                val body = id.removePrefix(PREFIX_SESSION)
                val parts = body.split("|", limit = 2)
                session = parts[0]
                pane = parts.getOrNull(1)?.takeIf { it.isNotBlank() }
                title = session
            }

            publishState(
                mapOf(
                    "active" to true,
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
            val st = lastState
            if (st["active"] != true) return
            val callState = st["state"] as? String ?: ""
            when (callState) {
                "speaking" -> dispatch("interrupt")
                "askPending" -> dispatch("reject")
                else -> dispatch("repeat")
            }
        }

        override fun onStop() {
            dispatch("hangup")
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
        val detail = (st["detail"] as? String)?.takeIf { it.isNotBlank() }
            ?: if (isActive) "Modo Auto activo" else "Abre la pestaña Sesiones"
        val draft = (st["draft"] as? String)?.trim().orEmpty()
        val preview = (st["preview"] as? String)?.trim().orEmpty()
        val askText = (st["askText"] as? String)?.trim().orEmpty()
        val error = (st["error"] as? String)?.trim().orEmpty()
        val hasDraft = draft.isNotEmpty()
        val isSpeaking = callState == "speaking"
        val isAsk = callState == "askPending"

        val subtitle = when {
            error.isNotEmpty() -> error
            isAsk && askText.isNotEmpty() -> "Permiso: $askText"
            hasDraft -> "Borrador: $draft"
            preview.isNotEmpty() -> preview
            else -> detail
        }

        val metadata = MediaMetadataCompat.Builder()
            .putString(MediaMetadataCompat.METADATA_KEY_TITLE, title)
            .putString(MediaMetadataCompat.METADATA_KEY_ARTIST, detail)
            .putString(MediaMetadataCompat.METADATA_KEY_ALBUM, subtitle.take(160))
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
            PlaybackStateCompat.ACTION_SKIP_TO_NEXT or
            PlaybackStateCompat.ACTION_SKIP_TO_PREVIOUS

        val stateBuilder = PlaybackStateCompat.Builder()
            .setActions(actions)
            .setState(pbState, PlaybackStateCompat.PLAYBACK_POSITION_UNKNOWN, 1.0f)

        if (isActive) {
            if (isAsk) {
                stateBuilder.addCustomAction(
                    ACTION_APPROVE,
                    "Aprobar",
                    android.R.drawable.ic_input_add,
                )
                stateBuilder.addCustomAction(
                    ACTION_REJECT,
                    "Rechazar",
                    android.R.drawable.ic_delete,
                )
            } else {
                if (hasDraft) {
                    stateBuilder.addCustomAction(
                        ACTION_SEND,
                        "Enviar",
                        android.R.drawable.ic_menu_send,
                    )
                }
                if (isSpeaking) {
                    stateBuilder.addCustomAction(
                        ACTION_INTERRUPT,
                        "Interrumpir",
                        android.R.drawable.ic_media_pause,
                    )
                } else {
                    stateBuilder.addCustomAction(
                        ACTION_REPEAT,
                        "Repetir",
                        android.R.drawable.ic_menu_revert,
                    )
                }
            }
            stateBuilder.addCustomAction(
                ACTION_HANGUP,
                "Colgar",
                android.R.drawable.ic_menu_close_clear_cancel,
            )
        }

        mediaSession.setPlaybackState(stateBuilder.build())
    }
}
