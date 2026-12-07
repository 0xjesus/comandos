package app.comandos.comandos_mobile

import android.view.KeyEvent
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

class ButtonPressesTest {
    private val play = KeyEvent.KEYCODE_MEDIA_PLAY_PAUSE
    private val next = KeyEvent.KEYCODE_MEDIA_NEXT

    @Test
    fun `a short press gives its action on release, once`() {
        val p = ButtonPresses()
        assertNull(p.down(play, 0, false, 0))
        assertEquals("talk", p.up(play, 120))
        assertNull(p.pending(5000))
    }

    @Test
    fun `holding a key gives cancel once and nothing on release`() {
        val p = ButtonPresses()
        assertNull(p.down(next, 0, false, 0))
        assertNull(p.down(next, 1, false, 500))
        assertEquals("cancel", p.down(next, 2, true, 850))
        assertNull(p.down(next, 3, false, 900))
        assertNull(p.up(next, 1500))
    }

    @Test
    fun `a late release without repeats is a hold too`() {
        val p = ButtonPresses()
        p.down(next, 0, false, 0)
        assertEquals("cancel", p.up(next, 1000))
    }

    @Test
    fun `a lost release still counts as a press`() {
        val p = ButtonPresses()
        p.down(KeyEvent.KEYCODE_HEADSETHOOK, 0, false, 0)
        assertNull(p.pending(1000))
        assertEquals("talk", p.pending(1600))
        // The release shows up after all: no second action.
        assertNull(p.up(KeyEvent.KEYCODE_HEADSETHOOK, 1700))
    }

    @Test
    fun `a release whose press we never saw is a press`() {
        assertEquals("next", ButtonPresses().up(next, 10))
    }

    @Test
    fun `other keys are not ours`() {
        val p = ButtonPresses()
        assertNull(p.down(KeyEvent.KEYCODE_VOLUME_UP, 0, false, 0))
        assertNull(p.up(KeyEvent.KEYCODE_VOLUME_UP, 50))
        assertEquals("previous", ButtonPresses.actionFor(KeyEvent.KEYCODE_MEDIA_PREVIOUS))
    }
}
