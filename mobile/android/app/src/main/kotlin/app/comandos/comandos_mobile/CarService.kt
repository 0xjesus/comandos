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
import android.media.AudioFormat
import android.media.AudioTrack
import android.media.MediaMetadata
import android.media.session.MediaSession
import android.media.session.PlaybackState
import android.os.Build
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.os.SystemClock
import android.util.Log
import android.view.KeyEvent

/**
 * Modo auto in a call: keeps ComandOS alive and listening with the screen off
 * or another app (Maps, Waze) in front, and receives the steering-wheel and
 * headset buttons through a media session:
 * ⏯ talk / cut the reading / confirm · ⏭ next split · ⏮ repeat · held
 * ⏭ / ⏮ cancel ([ButtonPresses]).
 * Started by Dart when the call starts (the app is on screen then, as Android
 * requires for the microphone) and stopped when it ends.
 */
class CarService : Service() {
    companion object {
        private const val ID = 7002
        private const val CHANNEL = "car"
        const val ACTION_HANG_UP = "app.comandos.CAR_HANG_UP"

        private const val TAG = "CarService"

        @Volatile
        var running: Boolean = false
            private set

        /**
         * Plays ~0.3 s of silence so this app is the one that «played last»
         * and the steering wheel's buttons come to Modo auto's session. It
         * asks for no audio focus: music already playing goes on.
         */
        fun claimButtons() {
            Thread({
                val rate = 16000
                val frames = rate * 3 / 10
                val track = try {
                    AudioTrack.Builder()
                        .setAudioAttributes(
                            AudioAttributes.Builder()
                                .setUsage(AudioAttributes.USAGE_MEDIA)
                                .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH)
                                .build(),
                        )
                        .setAudioFormat(
                            AudioFormat.Builder()
                                .setEncoding(AudioFormat.ENCODING_PCM_16BIT)
                                .setSampleRate(rate)
                                .setChannelMask(AudioFormat.CHANNEL_OUT_MONO)
                                .build(),
                        )
                        .setTransferMode(AudioTrack.MODE_STATIC)
                        .setBufferSizeInBytes(frames * 2)
                        .build()
                } catch (e: Exception) {
                    Log.w(TAG, "claim: no audio track", e)
                    return@Thread
                }
                try {
                    track.write(ShortArray(frames), 0, frames)
                    track.play()
                    Thread.sleep(400)
                    track.stop()
                } catch (e: Exception) {
                    Log.w(TAG, "claim failed", e)
                } finally {
                    track.release()
                }
            }, "car-claim").start()
        }

        fun start(context: Context): Boolean = try {
            context.startForegroundService(Intent(context, CarService::class.java))
            true
        } catch (_: Exception) {
            false
        }

        fun stop(context: Context) {
            context.stopService(Intent(context, CarService::class.java))
        }
    }

    private var session: MediaSession? = null

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (intent?.action == ACTION_HANG_UP) {
            NativeBridge.carButton("hangup")
            return START_NOT_STICKY
        }
        val n = notification()
        try {
            if (Build.VERSION.SDK_INT >= 30) {
                // The microphone type needs RECORD_AUDIO granted; without it the
                // call still keeps playing (and the buttons work).
                try {
                    startForeground(
                        ID, n,
                        ServiceInfo.FOREGROUND_SERVICE_TYPE_MICROPHONE or ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PLAYBACK,
                    )
                } catch (_: SecurityException) {
                    startForeground(ID, n, ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PLAYBACK)
                }
            } else {
                startForeground(ID, n)
            }
        } catch (_: Exception) {
            stopSelf()
            return START_NOT_STICKY
        }
        running = true
        if (session == null) {
            session = mediaSession()
            claimButtons()
        }
        return START_NOT_STICKY
    }

    override fun onDestroy() {
        running = false
        main.removeCallbacksAndMessages(null)
        session?.run {
            isActive = false
            release()
        }
        session = null
        super.onDestroy()
    }

    private val main = Handler(Looper.getMainLooper())
    private val presses = ButtonPresses()

    /**
     * The phone routes media buttons to the active session of the app that
     * played audio last (Android 8+). The session says it is playing, and
     * [claimButtons] plays a moment of silence at the start of the call (and
     * whenever Dart asks, e.g. after the phone's own voice spoke, which plays
     * from the TTS engine's process, not ours).
     */
    private fun mediaSession(): MediaSession = MediaSession(this, "ComandOS · Modo auto").apply {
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
                if (ButtonPresses.actionFor(ev.keyCode) == null) return super.onMediaButtonEvent(mediaButtonIntent)
                val now = SystemClock.uptimeMillis()
                val action = when (ev.action) {
                    KeyEvent.ACTION_DOWN -> {
                        val a = presses.down(ev.keyCode, ev.repeatCount, ev.isLongPress, now)
                        // A release that never comes still counts as a press.
                        if (ev.repeatCount == 0) {
                            main.postDelayed({ presses.pending(SystemClock.uptimeMillis())?.let(::press) }, 1600)
                        }
                        a
                    }
                    KeyEvent.ACTION_UP -> presses.up(ev.keyCode, now)
                    else -> null
                }
                action?.let(::press)
                return true
            }

            // Head units that call the transport controls directly.
            override fun onPlay() = press("talk")
            override fun onPause() = press("talk")
            override fun onStop() = press(ButtonPresses.CANCEL)
            override fun onSkipToNext() = press("next")
            override fun onSkipToPrevious() = press("previous")
        })
        setPlaybackState(
            PlaybackState.Builder()
                .setActions(
                    PlaybackState.ACTION_PLAY_PAUSE or PlaybackState.ACTION_PLAY or PlaybackState.ACTION_PAUSE or
                        PlaybackState.ACTION_STOP or PlaybackState.ACTION_SKIP_TO_NEXT or
                        PlaybackState.ACTION_SKIP_TO_PREVIOUS,
                )
                .setState(PlaybackState.STATE_PLAYING, 0, 1f)
                .build(),
        )
        // What the car's screen shows for the «playing» session.
        setMetadata(
            MediaMetadata.Builder()
                .putString(MediaMetadata.METADATA_KEY_TITLE, getString(R.string.car_title))
                .putString(MediaMetadata.METADATA_KEY_ARTIST, "ComandOS")
                .build(),
        )
        isActive = true
    }

    private fun press(action: String) {
        Log.i(TAG, "button: $action")
        NativeBridge.carButton(action)
    }

    private fun notification(): Notification {
        val nm = getSystemService(NotificationManager::class.java)
        if (nm?.getNotificationChannel(CHANNEL) == null) {
            nm?.createNotificationChannel(
                NotificationChannel(CHANNEL, getString(R.string.car_channel), NotificationManager.IMPORTANCE_LOW)
                    .apply {
                        description = getString(R.string.car_channel_desc)
                        setShowBadge(false)
                        setSound(null, null)
                        enableVibration(false)
                    },
            )
        }
        val open = PendingIntent.getActivity(
            this, 0,
            Intent(this, MainActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP),
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
        )
        val hangUp = PendingIntent.getService(
            this, 1,
            Intent(this, CarService::class.java).setAction(ACTION_HANG_UP),
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
        )
        return Notification.Builder(this, CHANNEL)
            .setSmallIcon(R.drawable.ic_stat_comandos)
            .setColor(Notifier.ACCENT)
            .setContentTitle(getString(R.string.car_title))
            .setContentText(getString(R.string.car_text))
            .setOngoing(true)
            .setShowWhen(false)
            .setCategory(Notification.CATEGORY_CALL)
            .setContentIntent(open)
            .addAction(
                Notification.Action.Builder(
                    android.graphics.drawable.Icon.createWithResource(this, R.drawable.ic_stat_comandos),
                    getString(R.string.car_hang_up), hangUp,
                ).build(),
            )
            .apply {
                if (Build.VERSION.SDK_INT >= 31) setForegroundServiceBehavior(Notification.FOREGROUND_SERVICE_IMMEDIATE)
            }
            .build()
    }
}
