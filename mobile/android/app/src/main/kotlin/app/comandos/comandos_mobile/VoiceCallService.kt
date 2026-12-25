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
import android.media.MediaMetadata
import android.media.session.MediaSession
import android.media.session.PlaybackState
import android.net.Uri
import android.os.Build
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.os.PowerManager
import android.telecom.DisconnectCause
import android.util.Log
import android.view.KeyEvent
import androidx.core.telecom.CallAttributesCompat
import androidx.core.telecom.CallControlScope
import androidx.core.telecom.CallEndpointCompat
import androidx.core.telecom.CallsManager
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.flow.collectLatest
import kotlinx.coroutines.launch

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

        fun stop(context: Context) {
            context.stopService(Intent(context, VoiceCallService::class.java))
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

    private lateinit var audioManager: AudioManager
    private var wakeLock: PowerManager.WakeLock? = null
    private var focusRequest: AudioFocusRequest? = null
    private var mediaSession: MediaSession? = null
    private var noticeTitle: String = "ComandOS"
    private var noticeSubtitle: String = "Conectando audio…"

    // Core-Telecom state
    private var telecomRegistered: Boolean = false
    private var telecomScope: CallControlScope? = null
    private var telecomEndSignal: CompletableDeferred<Unit>? = null
    private var availableEndpoints: List<CallEndpointCompat> = emptyList()
    private var usingTelecom: Boolean = false

    @Volatile
    private var activeRoute: String = "none"
    private var preferSpeaker: Boolean = true
    private var wasBluetooth: Boolean = false
    private var routeReadyDispatched: Boolean = false
    private var routeTimeoutRunnable: Runnable? = null
    private var settleRunnable: Runnable? = null

    private var commDeviceListener: AudioManager.OnCommunicationDeviceChangedListener? = null
    private var modeChangedListener: AudioManager.OnModeChangedListener? = null

    private val deviceCallback = object : AudioDeviceCallback() {
        override fun onAudioDevicesAdded(addedDevices: Array<out AudioDeviceInfo>) {
            if (!running || usingTelecom) return
            val hasNewBt = addedDevices.any { isBluetoothComm(it) }
            val hasNewWired = addedDevices.any { isWiredComm(it) }
            if (hasNewBt || hasNewWired) {
                main.post { routeAudioFallback(reconnecting = true) }
            }
        }

        override fun onAudioDevicesRemoved(removedDevices: Array<out AudioDeviceInfo>) {
            if (!running || usingTelecom) return
            val lostBt = removedDevices.any { isBluetoothComm(it) }
            if (lostBt && wasBluetooth) {
                wasBluetooth = false
                preferSpeaker = false
                main.post {
                    routeAudioFallback(reconnecting = true, fallbackEarpiece = true)
                    NativeBridge.callEvent(mapOf("type" to "held", "reason" to "bt_lost", "route" to activeRoute))
                }
            }
        }
    }

    private val focusListener = AudioManager.OnAudioFocusChangeListener { change ->
        when (change) {
            AudioManager.AUDIOFOCUS_LOSS,
            AudioManager.AUDIOFOCUS_LOSS_TRANSIENT,
            AudioManager.AUDIOFOCUS_LOSS_TRANSIENT_CAN_DUCK -> {
                NativeBridge.callEvent(mapOf("type" to "held", "reason" to "focus"))
            }
            AudioManager.AUDIOFOCUS_GAIN -> {
                main.post {
                    if (!usingTelecom) {
                        audioManager.mode = AudioManager.MODE_IN_COMMUNICATION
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
        try {
            if (Build.VERSION.SDK_INT >= 30) {
                try {
                    startForeground(
                        ID,
                        n,
                        ServiceInfo.FOREGROUND_SERVICE_TYPE_MICROPHONE or ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PLAYBACK,
                    )
                } catch (se: SecurityException) {
                    Log.w(TAG, "MICROPHONE FGS refused; falling back to MEDIA_PLAYBACK", se)
                    startForeground(ID, n, ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PLAYBACK)
                }
            } else {
                startForeground(ID, n)
            }
        } catch (e: Exception) {
            Log.e(TAG, "startForeground failed", e)
            stopSelf()
            return START_NOT_STICKY
        }

        if (!running) {
            running = true
            instance = this
            audioManager = getSystemService(AudioManager::class.java)
            acquireWakeLock()
            setupMediaSession()
            startTelecomOrFallback()
        } else {
            postUpdateNotice(noticeTitle, noticeSubtitle)
        }
        return START_NOT_STICKY
    }

    override fun onDestroy() {
        running = false
        instance = null
        main.removeCallbacksAndMessages(null)
        telecomEndSignal?.complete(Unit)
        telecomEndSignal = null
        telecomScope = null
        serviceScope.cancel()
        teardownMediaSession()
        teardownFallbackAudio()
        releaseWakeLock()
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

                // Safety fallback timer if Telecom endpoint callback delays > 4 s.
                scheduleRouteTimeout()

                cm.addCall(
                    callAttributes = attrs,
                    onAnswer = { _ -> },
                    onDisconnect = { _ ->
                        NativeBridge.callEvent(mapOf("type" to "action", "action" to "hangup"))
                        endSignal.complete(Unit)
                    },
                    onSetActive = {
                        NativeBridge.callEvent(mapOf("type" to "resumed", "route" to activeRoute))
                    },
                    onSetInactive = {
                        NativeBridge.callEvent(mapOf("type" to "held", "reason" to "phone_call"))
                    },
                ) {
                    telecomScope = this
                    val epJob = launch {
                        availableEndpoints.collectLatest { eps ->
                            this@VoiceCallService.availableEndpoints = eps
                            val bt = eps.firstOrNull { it.type == CallEndpointCompat.TYPE_BLUETOOTH }
                            val wired = eps.firstOrNull { it.type == CallEndpointCompat.TYPE_WIRED_HEADSET }
                            val spk = eps.firstOrNull { it.type == CallEndpointCompat.TYPE_SPEAKER }
                            val target = when {
                                bt != null -> bt
                                wired != null -> wired
                                preferSpeaker && spk != null -> spk
                                else -> null
                            }
                            if (target != null && !routeReadyDispatched) {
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
                            val name = endpointRouteName(ep.type)
                            val prevBt = wasBluetooth
                            activeRoute = name
                            wasBluetooth = ep.type == CallEndpointCompat.TYPE_BLUETOOTH
                            if (prevBt && !wasBluetooth && running) {
                                // Bluetooth disconnected mid-call: pause cleanly.
                                NativeBridge.callEvent(mapOf("type" to "held", "reason" to "bt_lost", "route" to name))
                            } else {
                                scheduleRouteReady(name)
                            }
                        }
                    }

                    launch {
                        try {
                            setActive()
                        } catch (e: Exception) {
                            Log.w(TAG, "setActive failed", e)
                        }
                        // Keep Telecom call alive until service stops or car hangs up.
                        endSignal.await()
                        epJob.cancel()
                        curJob.cancel()
                        try {
                            disconnect(DisconnectCause(DisconnectCause.LOCAL))
                        } catch (_: Exception) {
                        }
                    }
                }
            } catch (e: Exception) {
                Log.w(TAG, "Core-Telecom unavailable, falling back to AudioManager", e)
                usingTelecom = false
                if (running) {
                    setupFallbackAudio()
                }
            }
        }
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
        val attrs = AudioAttributes.Builder()
            .setUsage(AudioAttributes.USAGE_VOICE_COMMUNICATION)
            .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH)
            .build()
        val req = AudioFocusRequest.Builder(AudioManager.AUDIOFOCUS_GAIN)
            .setAudioAttributes(attrs)
            .setAcceptsDelayedFocusGain(true)
            .setOnAudioFocusChangeListener(focusListener, main)
            .build()
        focusRequest = req
        audioManager.requestAudioFocus(req)

        audioManager.mode = AudioManager.MODE_IN_COMMUNICATION
        audioManager.registerAudioDeviceCallback(deviceCallback, main)

        if (Build.VERSION.SDK_INT >= 31) {
            val modeListener = AudioManager.OnModeChangedListener { mode ->
                if (mode == AudioManager.MODE_IN_CALL || mode == AudioManager.MODE_RINGTONE) {
                    NativeBridge.callEvent(mapOf("type" to "held", "reason" to "phone_call"))
                }
            }
            modeChangedListener = modeListener
            audioManager.addOnModeChangedListener(mainExecutor, modeListener)

            val devListener = AudioManager.OnCommunicationDeviceChangedListener { device ->
                val name = routeName(device)
                activeRoute = name
                wasBluetooth = device != null && isBluetoothComm(device)
                scheduleRouteReady(name)
            }
            commDeviceListener = devListener
            audioManager.addOnCommunicationDeviceChangedListener(mainExecutor, devListener)
        }

        routeAudioFallback(reconnecting = false)
    }

    private fun teardownFallbackAudio() {
        try {
            audioManager.unregisterAudioDeviceCallback(deviceCallback)
        } catch (_: Exception) {
        }
        if (Build.VERSION.SDK_INT >= 31) {
            commDeviceListener?.let {
                try {
                    audioManager.removeOnCommunicationDeviceChangedListener(it)
                } catch (_: Exception) {
                }
            }
            modeChangedListener?.let {
                try {
                    audioManager.removeOnModeChangedListener(it)
                } catch (_: Exception) {
                }
            }
            if (!usingTelecom) {
                try {
                    audioManager.clearCommunicationDevice()
                } catch (_: Exception) {
                }
            }
        }
        commDeviceListener = null
        modeChangedListener = null
        if (!usingTelecom) {
            try {
                audioManager.mode = AudioManager.MODE_NORMAL
            } catch (_: Exception) {
            }
        }
        focusRequest?.let {
            try {
                audioManager.abandonAudioFocusRequest(it)
            } catch (_: Exception) {
            }
        }
        focusRequest = null
    }

    private fun routeAudioFallback(reconnecting: Boolean, fallbackEarpiece: Boolean = false) {
        if (Build.VERSION.SDK_INT >= 31) {
            val devs = audioManager.availableCommunicationDevices
            val target = pickDevice(devs, preferSpeaker && !fallbackEarpiece)
            if (target != null) {
                val ok = try {
                    audioManager.setCommunicationDevice(target)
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
            @Suppress("DEPRECATION")
            audioManager.isSpeakerphoneOn = preferSpeaker && !fallbackEarpiece
            activeRoute = if (preferSpeaker && !fallbackEarpiece) "speaker" else "earpiece"
            scheduleRouteReady(activeRoute)
        }
    }

    private fun scheduleRouteTimeout() {
        routeTimeoutRunnable?.let(main::removeCallbacks)
        val timeout = Runnable {
            if (!routeReadyDispatched && running) {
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
            if (!running) return@Runnable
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
        if (Build.VERSION.SDK_INT >= 31 && running) {
            val devs = audioManager.availableCommunicationDevices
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
                    audioManager.setCommunicationDevice(target)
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
        devices.firstOrNull { isBleHeadset(it) }?.let { return it }
        devices.firstOrNull { it.type == AudioDeviceInfo.TYPE_BLUETOOTH_SCO }?.let { return it }
        devices.firstOrNull { isWiredComm(it) }?.let { return it }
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

    private fun setupMediaSession() {
        mediaSession = MediaSession(this, "ComandOS").apply {
            setCallback(object : MediaSession.Callback() {
                override fun onMediaButtonEvent(mediaButtonIntent: Intent): Boolean {
                    val ev: KeyEvent = (
                        if (Build.VERSION.SDK_INT >= 33) {
                            mediaButtonIntent.getParcelableExtra(Intent.EXTRA_KEY_EVENT, KeyEvent::class.java)
                        } else {
                            @Suppress("DEPRECATION")
                            mediaButtonIntent.getParcelableExtra(Intent.EXTRA_KEY_EVENT)
                        }
                        ) ?: return super.onMediaButtonEvent(mediaButtonIntent)
                    if (ev.action != KeyEvent.ACTION_UP) return true
                    when (ev.keyCode) {
                        KeyEvent.KEYCODE_ENDCALL, KeyEvent.KEYCODE_MEDIA_STOP ->
                            NativeBridge.callEvent(mapOf("type" to "action", "action" to "hangup"))
                        KeyEvent.KEYCODE_HEADSETHOOK,
                        KeyEvent.KEYCODE_MEDIA_PLAY_PAUSE,
                        KeyEvent.KEYCODE_MEDIA_PLAY,
                        KeyEvent.KEYCODE_MEDIA_PAUSE ->
                            NativeBridge.callEvent(mapOf("type" to "action", "action" to "interrupt"))
                        else -> return super.onMediaButtonEvent(mediaButtonIntent)
                    }
                    return true
                }

                override fun onPlay() = NativeBridge.callEvent(mapOf("type" to "action", "action" to "interrupt"))
                override fun onPause() = NativeBridge.callEvent(mapOf("type" to "action", "action" to "interrupt"))
                override fun onStop() = NativeBridge.callEvent(mapOf("type" to "action", "action" to "hangup"))
            })
            setPlaybackState(
                PlaybackState.Builder()
                    .setActions(
                        PlaybackState.ACTION_PLAY_PAUSE or
                            PlaybackState.ACTION_PLAY or
                            PlaybackState.ACTION_PAUSE or
                            PlaybackState.ACTION_STOP,
                    )
                    .setState(PlaybackState.STATE_PLAYING, 0, 1f)
                    .build(),
            )
            setMetadata(
                MediaMetadata.Builder()
                    .putString(MediaMetadata.METADATA_KEY_TITLE, noticeTitle)
                    .putString(MediaMetadata.METADATA_KEY_ARTIST, "ComandOS")
                    .build(),
            )
            isActive = true
        }
    }

    private fun teardownMediaSession() {
        mediaSession?.run {
            isActive = false
            release()
        }
        mediaSession = null
    }

    private fun postUpdateNotice(title: String, subtitle: String) {
        main.post {
            if (!running) return@post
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
