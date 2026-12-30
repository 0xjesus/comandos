package app.comandos.comandos_mobile

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.media.AudioAttributes
import android.media.AudioDeviceCallback
import android.media.AudioDeviceInfo
import android.media.AudioFocusRequest
import android.media.AudioManager
import android.net.Uri
import android.os.Build
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.os.PowerManager
import android.telecom.DisconnectCause
import android.util.Log
import androidx.core.telecom.CallAttributesCompat
import androidx.core.telecom.CallControlScope
import androidx.core.telecom.CallEndpointCompat
import androidx.core.telecom.CallsManager
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.flow.collectLatest
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.atomic.AtomicBoolean

/**
 * Per-session phone-call foreground service (Modo Auto v2).
 *
 * Registers a real self-managed VoIP call through Android Jetpack `core-telecom`
 * ([CallsManager]) so car Bluetooth HFP displays `ComandOS · <sesión>` instead
 * of Android's dummy `10000000000` number, negotiates car HFP mic + speakers
 * cleanly, and delivers native steering-wheel Hang-Up events.
 *
 * Falls back gracefully to direct [AudioManager.MODE_IN_COMMUNICATION] +
 * `setCommunicationDevice` if Telecom refuses the call on an edge OEM.
 *
 * Deliberately does NOT own a second MediaSession (`ComandosCarMediaService`
 * owns the sole Android Auto MediaSessionCompat) so Bluetooth AVRCP / HFP never
 * fights over playback state or auto-hangs up calls.
 */
class VoiceCallService : Service() {
    companion object {
        private const val ID = 7003
        private const val CHANNEL = "voice_call"
        private const val TAG = "VoiceCallService"

        const val EXTRA_TITLE = "title"
        const val EXTRA_SUBTITLE = "subtitle"

        const val ACTION_HANG_UP = "app.comandos.CALL_HANG_UP"
        const val ACTION_SEND = "app.comandos.CALL_SEND"
        const val ACTION_INTERRUPT = "app.comandos.CALL_INTERRUPT"
        private const val ACTION_STOP_CALL = "app.comandos.CALL_STOP_INTERNAL"

        private val mainHandler = Handler(Looper.getMainLooper())
        private val pendingStopCallbacks = CopyOnWriteArrayList<() -> Unit>()

        @Volatile
        var running: Boolean = false
            private set

        @Volatile
        private var instance: VoiceCallService? = null

        fun start(context: Context, title: String, subtitle: String): Boolean = try {
            val intent = Intent(context, VoiceCallService::class.java).apply {
                putExtra(EXTRA_TITLE, title)
                putExtra(EXTRA_SUBTITLE, subtitle)
            }
            context.startForegroundService(intent)
            true
        } catch (e: Exception) {
            Log.w(TAG, "startForegroundService failed", e)
            false
        }

        /**
         * Cleanly disconnects Telecom (so the car HFP link releases immediately
         * and subsequent «Leer» playback returns to A2DP/speaker) before stopping
         * the service. Always invokes [onStopped] once within <= 1 s.
         */
        fun stop(context: Context, onStopped: (() -> Unit)? = null) {
            val fired = AtomicBoolean(false)
            fun finishOnce() {
                if (fired.compareAndSet(false, true)) {
                    onStopped?.invoke()
                }
            }
            val inst = instance
            if (inst == null && !running) {
                try {
                    context.stopService(Intent(context, VoiceCallService::class.java))
                } catch (_: Exception) {
                }
                finishOnce()
                return
            }
            if (onStopped != null) {
                val cb: () -> Unit = { finishOnce() }
                pendingStopCallbacks.add(cb)
                mainHandler.postDelayed({
                    pendingStopCallbacks.remove(cb)
                    finishOnce()
                }, 950L)
            }
            if (inst != null) {
                mainHandler.post { inst.beginCleanStop() }
            } else {
                try {
                    context.stopService(Intent(context, VoiceCallService::class.java))
                } catch (_: Exception) {
                }
                finishOnce()
            }
        }

        private fun flushStopCallbacks() {
            val copy = pendingStopCallbacks.toList()
            pendingStopCallbacks.clear()
            for (cb in copy) {
                try {
                    cb()
                } catch (_: Exception) {
                }
            }
        }

        fun updateNotice(title: String, subtitle: String) {
            instance?.postUpdateNotice(title, subtitle)
        }

        fun setSpeaker(preferSpeaker: Boolean): String {
            return instance?.applySpeakerPreference(preferSpeaker) ?: "none"
        }

        fun currentRoute(): String = instance?.activeRoute ?: "none"
    }

    private val main = Handler(Looper.getMainLooper())
    private val serviceScope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)

    private var audioManager: AudioManager? = null
    private var wakeLock: PowerManager.WakeLock? = null
    private var focusRequest: AudioFocusRequest? = null
    private var noticeTitle: String = "ComandOS"
    private var noticeSubtitle: String = "Conectando audio…"

    // Core-Telecom state
    private var telecomRegistered: Boolean = false
    private var telecomScope: CallControlScope? = null
    private var telecomEndSignal: CompletableDeferred<Unit>? = null
    private var availableEndpoints: List<CallEndpointCompat> = emptyList()
    private var usingTelecom: Boolean = false
    @Volatile
    private var stopping: Boolean = false

    @Volatile
    private var activeRoute: String = "none"
    private var preferSpeaker: Boolean = true
    private var userPinnedSpeaker: Boolean = false
    private var wasBluetooth: Boolean = false
    private var btLostEmitted: Boolean = false
    private var routeReadyDispatched: Boolean = false
    private var routeTimeoutRunnable: Runnable? = null
    private var settleRunnable: Runnable? = null
    private var btLostDebounceRunnable: Runnable? = null

    private var commDeviceListener: AudioManager.OnCommunicationDeviceChangedListener? = null
    private var modeChangedListener: AudioManager.OnModeChangedListener? = null

    private val deviceCallback = object : AudioDeviceCallback() {
        override fun onAudioDevicesAdded(addedDevices: Array<out AudioDeviceInfo>) {
            if (!running || stopping || usingTelecom) return
            val hasNewBt = addedDevices.any { isBluetoothComm(it) }
            val hasNewWired = addedDevices.any { isWiredComm(it) }
            if (hasNewBt || hasNewWired) {
                main.post { routeAudioFallback(reconnecting = true) }
            }
        }

        override fun onAudioDevicesRemoved(removedDevices: Array<out AudioDeviceInfo>) {
            if (!running || stopping || usingTelecom) return
            val lostBt = removedDevices.any { isBluetoothComm(it) }
            if (lostBt && wasBluetooth) {
                wasBluetooth = false
                preferSpeaker = false
                main.post {
                    routeAudioFallback(reconnecting = true, fallbackEarpiece = true)
                    scheduleBtLostHold(activeRoute)
                }
            }
        }
    }

    private val focusListener = AudioManager.OnAudioFocusChangeListener { change ->
        if (!running || stopping) return@OnAudioFocusChangeListener
        when (change) {
            AudioManager.AUDIOFOCUS_LOSS,
            AudioManager.AUDIOFOCUS_LOSS_TRANSIENT -> {
                NativeBridge.callEvent(mapOf("type" to "held", "reason" to "focus"))
            }
            AudioManager.AUDIOFOCUS_LOSS_TRANSIENT_CAN_DUCK -> {
                // Navigation prompts (Maps/Waze) duck briefly: never hold or kill the call.
            }
            AudioManager.AUDIOFOCUS_GAIN -> {
                main.post {
                    if (!running || stopping) return@post
                    if (!usingTelecom) {
                        audioManager?.mode = AudioManager.MODE_IN_COMMUNICATION
                        routeAudioFallback(reconnecting = true)
                    }
                    NativeBridge.callEvent(mapOf("type" to "resumed", "route" to activeRoute))
                }
            }
        }
    }

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        when (intent?.action) {
            ACTION_STOP_CALL -> {
                beginCleanStop()
                return START_NOT_STICKY
            }
            ACTION_HANG_UP -> {
                NativeBridge.callEvent(mapOf("type" to "action", "action" to "hangup"))
                return START_NOT_STICKY
            }
            ACTION_SEND -> {
                NativeBridge.callEvent(mapOf("type" to "action", "action" to "send"))
                return START_NOT_STICKY
            }
            ACTION_INTERRUPT -> {
                NativeBridge.callEvent(mapOf("type" to "action", "action" to "interrupt"))
                return START_NOT_STICKY
            }
        }

        intent?.getStringExtra(EXTRA_TITLE)?.takeIf { it.isNotBlank() }?.let { noticeTitle = it }
        intent?.getStringExtra(EXTRA_SUBTITLE)?.takeIf { it.isNotBlank() }?.let { noticeSubtitle = it }

        val n = buildNotification()
        var micFgsDenied = false
        try {
            when {
                Build.VERSION.SDK_INT >= 34 -> {
                    try {
                        startForeground(
                            ID,
                            n,
                            ServiceInfo.FOREGROUND_SERVICE_TYPE_PHONE_CALL or ServiceInfo.FOREGROUND_SERVICE_TYPE_MICROPHONE,
                        )
                    } catch (se: SecurityException) {
                        Log.w(TAG, "MICROPHONE FGS refused on API 34+; falling back to PHONE_CALL only", se)
                        micFgsDenied = true
                        startForeground(ID, n, ServiceInfo.FOREGROUND_SERVICE_TYPE_PHONE_CALL)
                    }
                }
                Build.VERSION.SDK_INT >= 30 -> {
                    try {
                        startForeground(ID, n, ServiceInfo.FOREGROUND_SERVICE_TYPE_MICROPHONE)
                    } catch (se: SecurityException) {
                        Log.w(TAG, "MICROPHONE FGS refused on API 30-33", se)
                        micFgsDenied = true
                        startForeground(ID, n)
                    }
                }
                else -> startForeground(ID, n)
            }
        } catch (e: Exception) {
            Log.e(TAG, "startForeground failed", e)
            stopSelf()
            return START_NOT_STICKY
        }

        if (micFgsDenied) {
            NativeBridge.callEvent(mapOf("type" to "mic_fgs_denied"))
        }

        if (!running) {
            running = true
            stopping = false
            instance = this
            userPinnedSpeaker = false
            wasBluetooth = false
            btLostEmitted = false
            routeReadyDispatched = false
            activeRoute = "none"
            audioManager = getSystemService(AudioManager::class.java)
            acquireWakeLock()
            startTelecomOrFallback()
        } else if (!stopping) {
            // Re-entrant callStart (e.g. rapid session switch from Android Auto):
            // refresh notification and re-emit route_ready so Dart never stalls 5 s.
            postUpdateNotice(noticeTitle, noticeSubtitle)
            if (routeReadyDispatched && activeRoute != "none") {
                NativeBridge.callEvent(mapOf("type" to "route_ready", "route" to activeRoute))
            } else {
                scheduleRouteTimeout()
            }
        }
        return START_NOT_STICKY
    }

    private fun beginCleanStop() {
        if (stopping) return
        stopping = true
        main.removeCallbacksAndMessages(null)
        routeTimeoutRunnable = null
        settleRunnable = null
        btLostDebounceRunnable = null

        val signal = telecomEndSignal
        val scope = telecomScope
        telecomEndSignal = null
        telecomScope = null

        if (usingTelecom && (signal != null || scope != null)) {
            serviceScope.launch {
                try {
                    signal?.complete(Unit)
                    if (scope != null) {
                        withTimeoutOrNull(700L) {
                            withContext(NonCancellable) {
                                try {
                                    scope.disconnect(DisconnectCause(DisconnectCause.LOCAL))
                                } catch (e: Exception) {
                                    Log.w(TAG, "telecom disconnect failed", e)
                                }
                            }
                        }
                    }
                } finally {
                    stopSelf()
                }
            }
        } else {
            stopSelf()
        }
    }

    override fun onDestroy() {
        running = false
        stopping = false
        instance = null
        main.removeCallbacksAndMessages(null)
        telecomEndSignal?.complete(Unit)
        telecomEndSignal = null
        telecomScope = null
        serviceScope.cancel()
        teardownAllAudio()
        releaseWakeLock()
        flushStopCallbacks()
        EngineHolder.releaseIfIdle()
        super.onDestroy()
    }

    private fun startTelecomOrFallback() {
        val displayName = noticeTitle.ifBlank { "ComandOS" }
        serviceScope.launch {
            try {
                val cm = CallsManager(this@VoiceCallService)
                if (!telecomRegistered) {
                    cm.registerAppWithTelecom(CallsManager.CAPABILITY_BASELINE)
                    telecomRegistered = true
                }
                val attrs = CallAttributesCompat(
                    displayName = displayName,
                    address = Uri.parse("sip:comandos@comandos.app"),
                    direction = CallAttributesCompat.DIRECTION_OUTGOING,
                    callType = CallAttributesCompat.CALL_TYPE_AUDIO_CALL,
                    callCapabilities = CallAttributesCompat.SUPPORTS_SET_INACTIVE,
                )
                val endSignal = CompletableDeferred<Unit>()
                telecomEndSignal = endSignal
                usingTelecom = true

                // Safety fallback timer if Telecom endpoint callback delays > 3.5 s.
                scheduleRouteTimeout()

                cm.addCall(
                    callAttributes = attrs,
                    onAnswer = { _ -> },
                    onDisconnect = { _ ->
                        NativeBridge.callEvent(mapOf("type" to "action", "action" to "hangup"))
                        endSignal.complete(Unit)
                        main.postDelayed({
                            if (running && !stopping) beginCleanStop()
                        }, 250L)
                    },
                    onSetActive = {
                        NativeBridge.callEvent(mapOf("type" to "resumed", "route" to activeRoute))
                    },
                    onSetInactive = {
                        NativeBridge.callEvent(mapOf("type" to "held", "reason" to "phone_call"))
                    },
                ) {
                    telecomScope = this

                    launch {
                        // Activate the Telecom call BEFORE observing/switching endpoints so
                        // requestEndpointChange is never raced against dialing setup.
                        try {
                            setActive()
                        } catch (e: Exception) {
                            Log.w(TAG, "setActive failed", e)
                        }

                        // On API 31-33 Core-Telecom's legacy backend may not always flip
                        // AudioManager into MODE_IN_COMMUNICATION automatically on all OEMs.
                        if (Build.VERSION.SDK_INT in 31..33) {
                            try {
                                val am = audioManager
                                if (am != null && am.mode == AudioManager.MODE_NORMAL) {
                                    am.mode = AudioManager.MODE_IN_COMMUNICATION
                                }
                            } catch (_: Exception) {
                            }
                        }

                        val epJob = launch {
                            availableEndpoints.collectLatest { eps ->
                                this@VoiceCallService.availableEndpoints = eps
                                if (stopping) return@collectLatest
                                val bt = eps.firstOrNull { it.type == CallEndpointCompat.TYPE_BLUETOOTH }
                                val wired = eps.firstOrNull { it.type == CallEndpointCompat.TYPE_WIRED_HEADSET }
                                val spk = eps.firstOrNull { it.type == CallEndpointCompat.TYPE_SPEAKER }
                                val target = when {
                                    // Always auto-promote to car/headset Bluetooth when it appears
                                    // (even after initial 350 ms earpiece/speaker ready) unless user pinned speaker.
                                    bt != null && !userPinnedSpeaker && activeRoute != "bluetooth" -> bt
                                    bt == null && wired != null && !userPinnedSpeaker && activeRoute != "wired" -> wired
                                    !routeReadyDispatched && preferSpeaker && spk != null -> spk
                                    else -> null
                                }
                                if (target != null) {
                                    try {
                                        requestEndpointChange(target)
                                    } catch (e: Exception) {
                                        Log.w(TAG, "requestEndpointChange failed", e)
                                    }
                                }
                            }
                        }

                        val curJob = launch {
                            currentCallEndpoint.collectLatest { ep ->
                                if (stopping) return@collectLatest
                                val name = endpointRouteName(ep.type)
                                val prevBt = wasBluetooth
                                activeRoute = name
                                wasBluetooth = ep.type == CallEndpointCompat.TYPE_BLUETOOTH

                                if (wasBluetooth) {
                                    cancelBtLostHold()
                                    if (btLostEmitted) {
                                        btLostEmitted = false
                                        NativeBridge.callEvent(mapOf("type" to "resumed", "route" to name))
                                    } else {
                                        scheduleRouteReady(name)
                                    }
                                } else if (prevBt && !userPinnedSpeaker && running) {
                                    // Debounce 1.5 s so transient HFP renegotiation blips never freeze the call.
                                    scheduleBtLostHold(name)
                                } else {
                                    scheduleRouteReady(name)
                                }
                            }
                        }

                        // Keep Telecom call alive until clean stop or remote hang-up.
                        endSignal.await()
                        epJob.cancel()
                        curJob.cancel()
                        withContext(NonCancellable) {
                            try {
                                disconnect(DisconnectCause(DisconnectCause.LOCAL))
                            } catch (_: Exception) {
                            }
                        }
                    }
                }
            } catch (e: Exception) {
                Log.w(TAG, "Core-Telecom unavailable, falling back to AudioManager", e)
                usingTelecom = false
                if (running && !stopping) {
                    setupFallbackAudio()
                }
            }
        }
    }

    private fun scheduleBtLostHold(route: String) {
        btLostDebounceRunnable?.let(main::removeCallbacks)
        val r = Runnable {
            btLostDebounceRunnable = null
            if (!running || stopping || wasBluetooth || userPinnedSpeaker) return@Runnable
            btLostEmitted = true
            NativeBridge.callEvent(mapOf("type" to "held", "reason" to "bt_lost", "route" to route))
        }
        btLostDebounceRunnable = r
        main.postDelayed(r, 1500L)
    }

    private fun cancelBtLostHold() {
        btLostDebounceRunnable?.let(main::removeCallbacks)
        btLostDebounceRunnable = null
    }

    private fun endpointRouteName(type: Int): String = when (type) {
        CallEndpointCompat.TYPE_BLUETOOTH -> "bluetooth"
        CallEndpointCompat.TYPE_WIRED_HEADSET -> "wired"
        CallEndpointCompat.TYPE_SPEAKER -> "speaker"
        CallEndpointCompat.TYPE_EARPIECE -> "earpiece"
        else -> "other"
    }

    private fun acquireWakeLock() {
        try {
            val pm = getSystemService(PowerManager::class.java)
            wakeLock = pm?.newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "ComandOS:VoiceCall")?.apply {
                setReferenceCounted(false)
                acquire(4 * 60 * 60 * 1000L)
            }
        } catch (e: Exception) {
            Log.w(TAG, "WakeLock failed", e)
        }
    }

    private fun releaseWakeLock() {
        try {
            wakeLock?.let { if (it.isHeld) it.release() }
        } catch (_: Exception) {
        }
        wakeLock = null
    }

    private fun setupFallbackAudio() {
        val am = audioManager ?: return
        val attrs = AudioAttributes.Builder()
            .setUsage(AudioAttributes.USAGE_VOICE_COMMUNICATION)
            .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH)
            .build()
        val req = AudioFocusRequest.Builder(AudioManager.AUDIOFOCUS_GAIN_TRANSIENT)
            .setAudioAttributes(attrs)
            .setAcceptsDelayedFocusGain(true)
            .setOnAudioFocusChangeListener(focusListener, main)
            .build()
        focusRequest = req
        am.requestAudioFocus(req)

        am.mode = AudioManager.MODE_IN_COMMUNICATION
        am.registerAudioDeviceCallback(deviceCallback, main)

        if (Build.VERSION.SDK_INT >= 31) {
            val modeListener = AudioManager.OnModeChangedListener { mode ->
                if (!running || stopping) return@OnModeChangedListener
                if (mode == AudioManager.MODE_IN_CALL || mode == AudioManager.MODE_RINGTONE) {
                    NativeBridge.callEvent(mapOf("type" to "held", "reason" to "phone_call"))
                }
            }
            modeChangedListener = modeListener
            am.addOnModeChangedListener(mainExecutor, modeListener)

            val devListener = AudioManager.OnCommunicationDeviceChangedListener { device ->
                if (!running || stopping) return@OnCommunicationDeviceChangedListener
                val name = routeName(device)
                activeRoute = name
                val isBt = device != null && isBluetoothComm(device)
                wasBluetooth = isBt
                if (isBt) {
                    cancelBtLostHold()
                    if (btLostEmitted) {
                        btLostEmitted = false
                        NativeBridge.callEvent(mapOf("type" to "resumed", "route" to name))
                        return@OnCommunicationDeviceChangedListener
                    }
                }
                scheduleRouteReady(name)
            }
            commDeviceListener = devListener
            am.addOnCommunicationDeviceChangedListener(mainExecutor, devListener)
        }

        routeAudioFallback(reconnecting = false)
    }

    /**
     * Always clears communication routing and restores MODE_NORMAL on service
     * teardown — even when Core-Telecom was active — so subsequent «Leer» media
     * playback is guaranteed to output to car A2DP stereo or phone loudspeaker.
     */
    private fun teardownAllAudio() {
        val am = audioManager
        if (am != null) {
            try {
                am.unregisterAudioDeviceCallback(deviceCallback)
            } catch (_: Exception) {
            }
            if (Build.VERSION.SDK_INT >= 31) {
                commDeviceListener?.let {
                    try {
                        am.removeOnCommunicationDeviceChangedListener(it)
                    } catch (_: Exception) {
                    }
                }
                modeChangedListener?.let {
                    try {
                        am.removeOnModeChangedListener(it)
                    } catch (_: Exception) {
                    }
                }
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
            try {
                val curMode = am.mode
                if (curMode == AudioManager.MODE_IN_COMMUNICATION ||
                    (Build.VERSION.SDK_INT >= 33 && curMode == AudioManager.MODE_COMMUNICATION_REDIRECT)
                ) {
                    am.mode = AudioManager.MODE_NORMAL
                }
            } catch (_: Exception) {
            }
            focusRequest?.let {
                try {
                    am.abandonAudioFocusRequest(it)
                } catch (_: Exception) {
                }
            }
        }
        commDeviceListener = null
        modeChangedListener = null
        focusRequest = null
    }

    private fun routeAudioFallback(reconnecting: Boolean, fallbackEarpiece: Boolean = false) {
        val am = audioManager ?: return
        if (Build.VERSION.SDK_INT >= 31) {
            val devs = am.availableCommunicationDevices
            val target = pickDevice(devs, preferSpeaker && !fallbackEarpiece)
            if (target != null) {
                val ok = try {
                    am.setCommunicationDevice(target)
                } catch (e: Exception) {
                    Log.w(TAG, "setCommunicationDevice failed", e)
                    false
                }
                val name = routeName(target)
                activeRoute = name
                wasBluetooth = isBluetoothComm(target)
                if (!ok && !routeReadyDispatched) {
                    scheduleRouteReady(name)
                }
            } else {
                activeRoute = if (preferSpeaker && !fallbackEarpiece) "speaker" else "earpiece"
                scheduleRouteReady(activeRoute)
            }
            if (!reconnecting && !routeReadyDispatched) {
                scheduleRouteTimeout()
            }
        } else {
            val hasBt = am.getDevices(AudioManager.GET_DEVICES_OUTPUTS).any {
                it.type == AudioDeviceInfo.TYPE_BLUETOOTH_SCO
            }
            @Suppress("DEPRECATION")
            if (hasBt && !userPinnedSpeaker && !fallbackEarpiece) {
                try {
                    am.startBluetoothSco()
                    am.isBluetoothScoOn = true
                    am.isSpeakerphoneOn = false
                } catch (_: Exception) {
                }
                wasBluetooth = true
                activeRoute = "bluetooth"
            } else {
                try {
                    if (am.isBluetoothScoOn) {
                        am.stopBluetoothSco()
                        am.isBluetoothScoOn = false
                    }
                    am.isSpeakerphoneOn = preferSpeaker && !fallbackEarpiece
                } catch (_: Exception) {
                }
                wasBluetooth = false
                activeRoute = if (preferSpeaker && !fallbackEarpiece) "speaker" else "earpiece"
            }
            scheduleRouteReady(activeRoute)
        }
    }

    private fun scheduleRouteTimeout() {
        routeTimeoutRunnable?.let(main::removeCallbacks)
        val timeout = Runnable {
            if (!routeReadyDispatched && running && !stopping) {
                activeRoute = if (activeRoute != "none") activeRoute else "speaker"
                dispatchRouteReady(activeRoute)
            }
        }
        routeTimeoutRunnable = timeout
        main.postDelayed(timeout, 3500)
    }

    private fun scheduleRouteReady(route: String) {
        settleRunnable?.let(main::removeCallbacks)
        val r = Runnable {
            if (!running || stopping) return@Runnable
            if (!routeReadyDispatched) {
                dispatchRouteReady(route)
            } else {
                NativeBridge.callEvent(mapOf("type" to "route_changed", "route" to route))
            }
        }
        settleRunnable = r
        main.postDelayed(r, 350)
    }

    private fun dispatchRouteReady(route: String) {
        routeTimeoutRunnable?.let(main::removeCallbacks)
        routeTimeoutRunnable = null
        routeReadyDispatched = true
        NativeBridge.callEvent(mapOf("type" to "route_ready", "route" to route))
    }

    private fun applySpeakerPreference(wantSpeaker: Boolean): String {
        preferSpeaker = wantSpeaker
        userPinnedSpeaker = wantSpeaker
        if (usingTelecom && telecomScope != null) {
            val eps = availableEndpoints
            val target = when {
                wantSpeaker -> eps.firstOrNull { it.type == CallEndpointCompat.TYPE_SPEAKER }
                    ?: eps.firstOrNull { it.type == CallEndpointCompat.TYPE_BLUETOOTH }
                else -> eps.firstOrNull { it.type == CallEndpointCompat.TYPE_BLUETOOTH }
                    ?: eps.firstOrNull { it.type == CallEndpointCompat.TYPE_WIRED_HEADSET }
                    ?: eps.firstOrNull { it.type == CallEndpointCompat.TYPE_EARPIECE }
            }
            if (target != null) {
                serviceScope.launch {
                    try {
                        telecomScope?.requestEndpointChange(target)
                    } catch (_: Exception) {
                    }
                }
                activeRoute = endpointRouteName(target.type)
                return activeRoute
            }
        }
        val am = audioManager
        if (Build.VERSION.SDK_INT >= 31 && running && am != null) {
            val devs = am.availableCommunicationDevices
            val bt = devs.firstOrNull { isBluetoothComm(it) }
            val wired = devs.firstOrNull { isWiredComm(it) }
            val target = when {
                wantSpeaker -> devs.firstOrNull { it.type == AudioDeviceInfo.TYPE_BUILTIN_SPEAKER } ?: bt ?: wired
                bt != null -> bt
                wired != null -> wired
                else -> devs.firstOrNull { it.type == AudioDeviceInfo.TYPE_BUILTIN_EARPIECE }
            }
            if (target != null) {
                try {
                    am.setCommunicationDevice(target)
                } catch (_: Exception) {
                }
                activeRoute = routeName(target)
                wasBluetooth = isBluetoothComm(target)
                NativeBridge.callEvent(mapOf("type" to "route_changed", "route" to activeRoute))
            }
        }
        return activeRoute
    }

    private fun pickDevice(devices: List<AudioDeviceInfo>, wantSpeaker: Boolean): AudioDeviceInfo? {
        if (!userPinnedSpeaker) {
            devices.firstOrNull { isBleHeadset(it) }?.let { return it }
            devices.firstOrNull { it.type == AudioDeviceInfo.TYPE_BLUETOOTH_SCO }?.let { return it }
            devices.firstOrNull { isWiredComm(it) }?.let { return it }
        }
        return if (wantSpeaker) {
            devices.firstOrNull { it.type == AudioDeviceInfo.TYPE_BUILTIN_SPEAKER }
                ?: devices.firstOrNull { it.type == AudioDeviceInfo.TYPE_BUILTIN_EARPIECE }
        } else {
            devices.firstOrNull { it.type == AudioDeviceInfo.TYPE_BUILTIN_EARPIECE }
                ?: devices.firstOrNull { it.type == AudioDeviceInfo.TYPE_BUILTIN_SPEAKER }
        }
    }

    private fun isBleHeadset(d: AudioDeviceInfo): Boolean =
        Build.VERSION.SDK_INT >= 31 && d.type == AudioDeviceInfo.TYPE_BLE_HEADSET

    private fun isBluetoothComm(d: AudioDeviceInfo): Boolean =
        d.type == AudioDeviceInfo.TYPE_BLUETOOTH_SCO || isBleHeadset(d)

    private fun isWiredComm(d: AudioDeviceInfo): Boolean =
        d.type == AudioDeviceInfo.TYPE_WIRED_HEADSET || d.type == AudioDeviceInfo.TYPE_USB_HEADSET

    private fun routeName(d: AudioDeviceInfo?): String = when {
        d == null -> "none"
        isBluetoothComm(d) -> "bluetooth"
        isWiredComm(d) -> "wired"
        d.type == AudioDeviceInfo.TYPE_BUILTIN_SPEAKER -> "speaker"
        d.type == AudioDeviceInfo.TYPE_BUILTIN_EARPIECE -> "earpiece"
        else -> "other"
    }

    private fun postUpdateNotice(title: String, subtitle: String) {
        main.post {
            if (!running || stopping) return@post
            noticeTitle = title
            noticeSubtitle = subtitle
            val nm = getSystemService(NotificationManager::class.java)
            nm?.notify(ID, buildNotification())
        }
    }

    private fun buildNotification(): Notification {
        val nm = getSystemService(NotificationManager::class.java)
        if (nm?.getNotificationChannel(CHANNEL) == null) {
            nm?.createNotificationChannel(
                NotificationChannel(CHANNEL, getString(R.string.call_channel), NotificationManager.IMPORTANCE_LOW)
                    .apply {
                        description = getString(R.string.call_channel_desc)
                        setShowBadge(false)
                        setSound(null, null)
                        enableVibration(false)
                    },
            )
        }
        val open = PendingIntent.getActivity(
            this,
            0,
            Intent(this, MainActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP),
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
        )
        fun actionIntent(reqCode: Int, action: String): PendingIntent = PendingIntent.getService(
            this,
            reqCode,
            Intent(this, VoiceCallService::class.java).setAction(action),
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
        )
        val icon = android.graphics.drawable.Icon.createWithResource(this, R.drawable.ic_stat_comandos)
        return Notification.Builder(this, CHANNEL)
            .setSmallIcon(R.drawable.ic_stat_comandos)
            .setColor(Notifier.ACCENT)
            .setContentTitle(noticeTitle)
            .setContentText(noticeSubtitle)
            .setOngoing(true)
            .setShowWhen(true)
            .setUsesChronometer(true)
            .setCategory(Notification.CATEGORY_CALL)
            .setContentIntent(open)
            .addAction(
                Notification.Action.Builder(icon, getString(R.string.call_send), actionIntent(1, ACTION_SEND)).build(),
            )
            .addAction(
                Notification.Action.Builder(icon, getString(R.string.call_interrupt), actionIntent(2, ACTION_INTERRUPT)).build(),
            )
            .addAction(
                Notification.Action.Builder(icon, getString(R.string.call_hang_up), actionIntent(3, ACTION_HANG_UP)).build(),
            )
            .apply {
                if (Build.VERSION.SDK_INT >= 31) {
                    setForegroundServiceBehavior(Notification.FOREGROUND_SERVICE_IMMEDIATE)
                }
            }
            .build()
    }
}
