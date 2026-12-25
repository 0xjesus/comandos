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
import android.os.Build
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.os.PowerManager
import android.util.Log
import android.view.KeyEvent

/**
 * Per-session phone-call foreground service (Modo Auto v2).
 *
 * Single owner of:
 * - Foreground service (`microphone | mediaPlayback`, START_NOT_STICKY)
 * - CPU partial wake lock (keeps Dart isolate + PCM stream alive with screen off)
 * - Unified communication audio mode (`MODE_IN_COMMUNICATION`) & modern
 *   `setCommunicationDevice` routing (BLE headset → Bluetooth SCO → wired → speaker/earpiece)
 * - AudioFocus + `OnModeChangedListener` (pauses cleanly on incoming cellular call)
 * - `AudioDeviceCallback` (Bluetooth disconnect pauses & falls to earpiece, never speaker)
 * - Persistent `CATEGORY_CALL` notification with Enviar / Interrumpir / Colgar actions.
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
        const val ACTION_UPDATE = "app.comandos.CALL_UPDATE"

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
    private lateinit var audioManager: AudioManager
    private var wakeLock: PowerManager.WakeLock? = null
    private var focusRequest: AudioFocusRequest? = null
    private var mediaSession: MediaSession? = null
    private var noticeTitle: String = "ComandOS · En llamada"
    private var noticeSubtitle: String = "Conectando audio…"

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
            if (!running) return
            val hasNewBt = addedDevices.any { isBluetoothComm(it) }
            val hasNewWired = addedDevices.any { isWiredComm(it) }
            if (hasNewBt || hasNewWired) {
                main.post { routeAudio(reconnecting = true) }
            }
        }

        override fun onAudioDevicesRemoved(removedDevices: Array<out AudioDeviceInfo>) {
            if (!running) return
            val lostBt = removedDevices.any { isBluetoothComm(it) }
            if (lostBt && wasBluetooth) {
                wasBluetooth = false
                // Never blast speakerphone when Bluetooth drops mid-call: pause and fall to earpiece.
                preferSpeaker = false
                main.post {
                    routeAudio(reconnecting = true, fallbackEarpiece = true)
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
                    audioManager.mode = AudioManager.MODE_IN_COMMUNICATION
                    routeAudio(reconnecting = true)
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
            setupCallAudio()
            setupMediaSession()
        } else {
            postUpdateNotice(noticeTitle, noticeSubtitle)
        }
        return START_NOT_STICKY
    }

    override fun onDestroy() {
        running = false
        instance = null
        main.removeCallbacksAndMessages(null)
        teardownMediaSession()
        teardownCallAudio()
        releaseWakeLock()
        super.onDestroy()
    }

    private fun acquireWakeLock() {
        try {
            val pm = getSystemService(PowerManager::class.java)
            wakeLock = pm?.newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "ComandOS:VoiceCall")?.apply {
                setReferenceCounted(false)
                // 4-hour safety cap; released explicitly in onDestroy().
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

    private fun setupCallAudio() {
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

        routeAudio(reconnecting = false)
    }

    private fun teardownCallAudio() {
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
            try {
                audioManager.clearCommunicationDevice()
            } catch (_: Exception) {
            }
        }
        commDeviceListener = null
        modeChangedListener = null
        try {
            audioManager.mode = AudioManager.MODE_NORMAL
        } catch (_: Exception) {
        }
        focusRequest?.let {
            try {
                audioManager.abandonAudioFocusRequest(it)
            } catch (_: Exception) {
            }
        }
        focusRequest = null
    }

    private fun routeAudio(reconnecting: Boolean, fallbackEarpiece: Boolean = false) {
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
                // 4 s timeout fallback to speaker if SCO negotiation stalls.
                routeTimeoutRunnable?.let(main::removeCallbacks)
                val timeout = Runnable {
                    if (!routeReadyDispatched && running) {
                        val spk = audioManager.availableCommunicationDevices.firstOrNull {
                            it.type == AudioDeviceInfo.TYPE_BUILTIN_SPEAKER
                        }
                        if (spk != null) {
                            try {
                                audioManager.setCommunicationDevice(spk)
                            } catch (_: Exception) {
                            }
                        }
                        activeRoute = "speaker"
                        wasBluetooth = false
                        dispatchRouteReady("speaker")
                    }
                }
                routeTimeoutRunnable = timeout
                main.postDelayed(timeout, 4000)
            }
        } else {
            @Suppress("DEPRECATION")
            audioManager.isSpeakerphoneOn = preferSpeaker && !fallbackEarpiece
            activeRoute = if (preferSpeaker && !fallbackEarpiece) "speaker" else "earpiece"
            scheduleRouteReady(activeRoute)
        }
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
        // 400 ms settle after AudioDevice confirmed so first TTS word is never clipped.
        main.postDelayed(r, 400)
    }

    private fun dispatchRouteReady(route: String) {
        routeTimeoutRunnable?.let(main::removeCallbacks)
        routeTimeoutRunnable = null
        routeReadyDispatched = true
        NativeBridge.callEvent(mapOf("type" to "route_ready", "route" to route))
    }

    private fun applySpeakerPreference(wantSpeaker: Boolean): String {
        preferSpeaker = wantSpeaker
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
        mediaSession = MediaSession(this, "ComandOS · Llamada").apply {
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
