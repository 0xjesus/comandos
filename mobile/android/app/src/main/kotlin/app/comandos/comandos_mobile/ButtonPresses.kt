package app.comandos.comandos_mobile

import android.view.KeyEvent

/**
 * Turns the steering wheel's / headset's key events into one action per
 * press, for [CarService]:
 *
 * - a short press gives its action on release (`talk`, `next`, `previous`);
 * - a press held for [holdMs] (key repeats, or a late release) gives
 *   `cancel` once, and its release nothing more;
 * - a press whose release never arrives (some head units drop it) counts as
 *   a short press after [lostUpMs] ([pending]).
 *
 * Phones keep the long press of ⏯ / the headset hook for the Assistant
 * (Android's media key dispatcher sends us only the short press), so
 * `cancel` comes from holding ⏭ / ⏮ or a separate play or pause key.
 *
 * Pure (time comes in as arguments): `src/test/.../ButtonPressesTest.kt`.
 */
class ButtonPresses(private val holdMs: Long = 800, private val lostUpMs: Long = 1500) {
    private var key: Int? = null
    private var downAt = 0L
    private var held = false

    /** A press [pending] already gave: its late release gives nothing. */
    private var late: Int? = null

    /** A key went down. Returns `cancel` when this is the press being held. */
    fun down(keyCode: Int, repeat: Int, longPress: Boolean, nowMs: Long): String? {
        if (actionFor(keyCode) == null) return null
        if (repeat == 0 && !longPress) {
            late = null
            key = keyCode
            downAt = nowMs
            held = false
            return null
        }
        if (key != keyCode) {
            // A repeat of a press we did not see begin.
            key = keyCode
            downAt = nowMs
            held = false
        }
        if (!held && (longPress || nowMs - downAt >= holdMs)) {
            held = true
            return CANCEL
        }
        return null
    }

    /** A key went up. Returns the press's action, if it has not given one. */
    fun up(keyCode: Int, nowMs: Long): String? {
        val action = actionFor(keyCode) ?: return null
        if (key != keyCode) {
            if (late == keyCode) {
                late = null
                return null
            }
            return action // its down came before us: a short press
        }
        val wasHeld = held || nowMs - downAt >= holdMs
        val gave = held
        reset()
        return when {
            gave -> null
            wasHeld -> CANCEL
            else -> action
        }
    }

    /** A press still down after [lostUpMs] with no repeat: taken as a short press. */
    fun pending(nowMs: Long): String? {
        val k = key ?: return null
        if (held || nowMs - downAt < lostUpMs) return null
        reset()
        late = k
        return actionFor(k)
    }

    private fun reset() {
        key = null
        held = false
    }

    companion object {
        const val CANCEL = "cancel"

        fun actionFor(keyCode: Int): String? = when (keyCode) {
            KeyEvent.KEYCODE_MEDIA_PLAY_PAUSE, KeyEvent.KEYCODE_MEDIA_PLAY,
            KeyEvent.KEYCODE_MEDIA_PAUSE, KeyEvent.KEYCODE_HEADSETHOOK,
            -> "talk"
            KeyEvent.KEYCODE_MEDIA_NEXT -> "next"
            KeyEvent.KEYCODE_MEDIA_PREVIOUS -> "previous"
            else -> null
        }
    }
}
