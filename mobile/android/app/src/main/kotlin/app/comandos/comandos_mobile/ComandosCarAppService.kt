package app.comandos.comandos_mobile

import android.content.Intent
import androidx.car.app.CarAppService
import androidx.car.app.CarContext
import androidx.car.app.Screen
import androidx.car.app.ScreenManager
import androidx.car.app.Session
import androidx.car.app.constraints.ConstraintManager
import androidx.car.app.model.Action
import androidx.car.app.model.ActionStrip
import androidx.car.app.model.CarColor
import androidx.car.app.model.ItemList
import androidx.car.app.model.ListTemplate
import androidx.car.app.model.Pane
import androidx.car.app.model.PaneTemplate
import androidx.car.app.model.Row
import androidx.car.app.model.Template
import androidx.car.app.validation.HostValidator
import androidx.lifecycle.DefaultLifecycleObserver
import androidx.lifecycle.LifecycleOwner

/**
 * Native Android Auto entry point (Car App Library, IOT category).
 *
 * Appears directly in the truck's Android Auto launcher so the driver can pick
 * any active AI session and start/control Modo Auto without touching the phone.
 */
class ComandosCarAppService : CarAppService() {
    companion object {
        @Volatile
        var active: Boolean = false
            private set
    }

    override fun createHostValidator(): HostValidator {
        // Personal sideloaded/debug builds need to connect to both production
        // head units and Android Auto DHU without Play-only host restrictions.
        return HostValidator.ALLOW_ALL_HOSTS_VALIDATOR
    }

    override fun onCreateSession(): Session = ComandosCarSession()

    private inner class ComandosCarSession : Session() {
        init {
            lifecycle.addObserver(object : DefaultLifecycleObserver {
                override fun onStart(owner: LifecycleOwner) {
                    active = true
                }

                override fun onDestroy(owner: LifecycleOwner) {
                    active = false
                    EngineHolder.releaseIfIdle()
                }
            })
        }

        override fun onCreateScreen(intent: Intent): Screen {
            active = true
            try {
                EngineHolder.ensureHeadless(applicationContext)
            } catch (_: Exception) {
            }
            val root = SessionsCarScreen(carContext)
            val callState = NativeBridge.lastCarCallState
            if (callState["active"] == true) {
                val title = (callState["sessionTitle"] as? String)?.takeIf { it.isNotBlank() } ?: "ComandOS"
                carContext.getCarService(ScreenManager::class.java).push(root)
                return ActiveCallCarScreen(carContext, title)
            }
            return root
        }
    }
}

/**
 * Car screen #1: active AI sessions list (`ListTemplate`).
 * Tapping any session starts Modo Auto immediately on the truck's audio.
 */
class SessionsCarScreen(carContext: CarContext) : Screen(carContext) {
    private var loading: Boolean = true
    private var error: String? = null
    private var sessions: List<Map<String, String>> = emptyList()
    private var callActive: Boolean = NativeBridge.lastCarCallState["active"] == true
    private var activeCallTitle: String =
        (NativeBridge.lastCarCallState["sessionTitle"] as? String)?.takeIf { it.isNotBlank() } ?: "En llamada"

    private val callListener: (Map<String, Any?>) -> Unit = { st ->
        callActive = st["active"] == true
        activeCallTitle = (st["sessionTitle"] as? String)?.takeIf { it.isNotBlank() } ?: "En llamada"
        invalidate()
    }

    init {
        lifecycle.addObserver(object : DefaultLifecycleObserver {
            override fun onStart(owner: LifecycleOwner) {
                NativeBridge.addCarCallStateListener(callListener)
                refresh()
            }

            override fun onStop(owner: LifecycleOwner) {
                NativeBridge.removeCarCallStateListener(callListener)
            }
        })
    }

    private fun refresh() {
        loading = true
        error = null
        invalidate()
        NativeBridge.carListSessions(carContext.applicationContext) { list, err ->
            loading = false
            sessions = list
            error = err
            invalidate()
        }
    }

    private fun maxListItems(): Int = try {
        val cm = carContext.getCarService(ConstraintManager::class.java)
        cm.getContentLimit(ConstraintManager.CONTENT_LIMIT_TYPE_LIST).coerceIn(4, 12)
    } catch (_: Exception) {
        6
    }

    override fun onGetTemplate(): Template {
        val stripBuilder = ActionStrip.Builder()
            .addAction(
                Action.Builder()
                    .setTitle("Actualizar")
                    .setOnClickListener { refresh() }
                    .build(),
            )
        if (callActive) {
            stripBuilder.addAction(
                Action.Builder()
                    .setTitle("Llamada")
                    .setOnClickListener {
                        screenManager.push(ActiveCallCarScreen(carContext, activeCallTitle))
                    }
                    .build(),
            )
        }

        val builder = ListTemplate.Builder()
            .setTitle("ComandOS · Sesiones")
            .setHeaderAction(Action.APP_ICON)
            .setActionStrip(stripBuilder.build())

        if (loading && sessions.isEmpty()) {
            return builder.setLoading(true).build()
        }

        val listBuilder = ItemList.Builder()
        val limit = maxListItems()
        if (sessions.isEmpty()) {
            listBuilder.setNoItemsMessage(
                error ?: "Sin sesiones activas. Abre ComandOS en tu teléfono para vincular.",
            )
        } else {
            for (item in sessions.take(limit)) {
                val id = item["session"] ?: continue
                val title = (item["title"] ?: id).take(60)
                val pane = item["pane"]?.takeIf { it.isNotBlank() }
                val subtitle = (item["subtitle"] ?: "Toca para Modo Auto").take(80)
                val row = Row.Builder()
                    .setTitle(title)
                    .addText(subtitle)
                    .setOnClickListener {
                        NativeBridge.carStartCall(
                            carContext.applicationContext,
                            session = id,
                            title = title,
                            pane = pane,
                        ) { _, _ -> }
                        screenManager.push(ActiveCallCarScreen(carContext, title))
                    }
                    .build()
                listBuilder.addItem(row)
            }
        }
        return builder.setSingleList(listBuilder.build()).build()
    }
}

/**
 * Car screen #2: live Modo Auto call controls (`PaneTemplate`).
 * Mirrors live state from Dart's `CallEngine` and exposes big car-safe actions.
 */
class ActiveCallCarScreen(
    carContext: CarContext,
    private val initialTitle: String,
) : Screen(carContext) {

    private var state: Map<String, Any?> = NativeBridge.lastCarCallState
    private var poppedOnEnd: Boolean = false

    private val listener: (Map<String, Any?>) -> Unit = { st ->
        state = st
        if (st["active"] == false && st["ended"] == true && !poppedOnEnd) {
            poppedOnEnd = true
            try {
                screenManager.pop()
            } catch (_: Exception) {
                invalidate()
            }
        } else {
            invalidate()
        }
    }

    init {
        lifecycle.addObserver(object : DefaultLifecycleObserver {
            override fun onStart(owner: LifecycleOwner) {
                NativeBridge.addCarCallStateListener(listener)
                state = NativeBridge.lastCarCallState
                invalidate()
            }

            override fun onStop(owner: LifecycleOwner) {
                NativeBridge.removeCarCallStateListener(listener)
            }
        })
    }

    private fun routeLabel(route: String): String = when (route) {
        "bluetooth" -> "Bluetooth"
        "wired" -> "Audífonos"
        "speaker" -> "Altavoz"
        "earpiece" -> "Auricular"
        else -> "Audio"
    }

    private fun dispatch(action: String) {
        NativeBridge.carCallAction(carContext.applicationContext, action) { _ -> }
    }

    override fun onGetTemplate(): Template {
        val title = (state["sessionTitle"] as? String)?.takeIf { it.isNotBlank() } ?: initialTitle
        val callState = state["state"] as? String ?: "connecting"
        val detail = (state["detail"] as? String)?.takeIf { it.isNotBlank() } ?: "Conectando Modo Auto…"
        val route = routeLabel(state["route"] as? String ?: "none")
        val draft = (state["draft"] as? String)?.trim().orEmpty()
        val preview = (state["preview"] as? String)?.trim().orEmpty()
        val askText = (state["askText"] as? String)?.trim().orEmpty()
        val errorBanner = (state["error"] as? String)?.trim().orEmpty()
        val hasDraft = draft.isNotEmpty()
        val isSpeaking = callState == "speaking"
        val isAsk = callState == "askPending"

        val paneBuilder = Pane.Builder()
            .addRow(
                Row.Builder()
                    .setTitle(detail.take(60))
                    .addText("Ruta: $route")
                    .build(),
            )

        val secondaryTitle = when {
            errorBanner.isNotEmpty() -> "Aviso"
            isAsk && askText.isNotEmpty() -> "Permiso pendiente"
            hasDraft -> "Borrador listo"
            preview.isNotEmpty() -> "Última respuesta"
            else -> "Habla normal · di «enviar» o «repetir»"
        }
        val secondaryBody = when {
            errorBanner.isNotEmpty() -> errorBanner
            isAsk && askText.isNotEmpty() -> askText
            hasDraft -> draft
            preview.isNotEmpty() -> preview
            else -> "Toca Repetir para escuchar la última respuesta."
        }
        paneBuilder.addRow(
            Row.Builder()
                .setTitle(secondaryTitle.take(60))
                .addText(secondaryBody.take(140))
                .build(),
        )

        if (isAsk) {
            paneBuilder.addAction(
                Action.Builder()
                    .setTitle("Aprobar")
                    .setBackgroundColor(CarColor.PRIMARY)
                    .setOnClickListener { dispatch("approve") }
                    .build(),
            )
            paneBuilder.addAction(
                Action.Builder()
                    .setTitle("Rechazar")
                    .setBackgroundColor(CarColor.RED)
                    .setOnClickListener { dispatch("reject") }
                    .build(),
            )
        } else {
            val primaryAction = when {
                hasDraft -> Action.Builder()
                    .setTitle("Enviar")
                    .setBackgroundColor(CarColor.PRIMARY)
                    .setOnClickListener { dispatch("send") }
                    .build()
                isSpeaking -> Action.Builder()
                    .setTitle("Interrumpir")
                    .setBackgroundColor(CarColor.PRIMARY)
                    .setOnClickListener { dispatch("interrupt") }
                    .build()
                else -> Action.Builder()
                    .setTitle("Repetir")
                    .setBackgroundColor(CarColor.PRIMARY)
                    .setOnClickListener { dispatch("repeat") }
                    .build()
            }
            paneBuilder.addAction(primaryAction)
            paneBuilder.addAction(
                Action.Builder()
                    .setTitle("Colgar")
                    .setBackgroundColor(CarColor.RED)
                    .setOnClickListener {
                        dispatch("hangup")
                        poppedOnEnd = true
                        try {
                            screenManager.pop()
                        } catch (_: Exception) {
                        }
                    }
                    .build(),
            )
        }

        val stripBuilder = ActionStrip.Builder()
        if (isAsk) {
            stripBuilder.addAction(
                Action.Builder()
                    .setTitle("Colgar")
                    .setOnClickListener {
                        dispatch("hangup")
                        poppedOnEnd = true
                        try {
                            screenManager.pop()
                        } catch (_: Exception) {
                        }
                    }
                    .build(),
            )
        } else if (hasDraft) {
            stripBuilder.addAction(
                Action.Builder()
                    .setTitle(if (isSpeaking) "Interrumpir" else "Repetir")
                    .setOnClickListener { dispatch(if (isSpeaking) "interrupt" else "repeat") }
                    .build(),
            )
        }

        val templateBuilder = PaneTemplate.Builder(paneBuilder.build())
            .setTitle(title.take(48))
            .setHeaderAction(Action.BACK)

        if (isAsk || hasDraft) {
            templateBuilder.setActionStrip(stripBuilder.build())
        }
        return templateBuilder.build()
    }
}
