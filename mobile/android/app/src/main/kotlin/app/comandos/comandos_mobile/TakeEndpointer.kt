package app.comandos.comandos_mobile

/**
 * Decides when the person's turn in Modo auto is over, from the words the
 * offline recognizer (Vosk) hears, never from the input level: in a moving
 * car the voice is often not much louder than the road, but road noise does
 * not turn into words.
 *
 * - The turn ends after a silence since the last new word ([silenceFor]):
 *   [silenceMs] (the setting), adapted to how long this person pauses
 *   mid-turn ([pastGapsMs], [adaptedSilence]); longer when the words so far
 *   trail off mid-sentence («…y», «…para el»), shorter after a whole short
 *   answer («sí», «la dos», «siguiente»). Never under [MIN_SILENCE_MS] nor
 *   over twice the setting.
 * - With no word at all within [noWordsMs] it ends empty ([End.NO_WORDS]).
 * - [maxMs] is a hard cap.
 *
 * A take that starts right after «OK ComandOS» is seeded with what the
 * recognizer had for that utterance ([seed]); the wake phrase itself (up to
 * «comandos») is not a word of the turn, so «OK ComandOS» followed by a pause
 * to think waits for words instead of ending, while «OK ComandOS, qué hay de
 * nuevo» said in one breath already counts.
 *
 * Pure (time comes in as arguments) so it is unit tested
 * (`src/test/.../TakeEndpointerTest.kt`).
 */
class TakeEndpointer(
    private val startMs: Long,
    private val silenceMs: Long,
    private val noWordsMs: Long,
    private val maxMs: Long,
    seed: String = "",
    seedOpen: Boolean = false,
    skipHint: Int = 0,
    pastGapsMs: List<Long> = emptyList(),
) {
    /** The silence that ends a complete-sounding turn, after learning from [pastGapsMs]. */
    val baseSilenceMs: Long = adaptedSilence(silenceMs, pastGapsMs)

    /** Pauses in this turn after which the person went on talking (fed back as [pastGapsMs]). */
    val gapsMs: List<Long> get() = gaps

    private val gaps = mutableListOf<Long>()

    enum class End { SILENCE, NO_WORDS, MAX }

    /** Words of finished utterances that belong to the turn. */
    private val finals = mutableListOf<String>()

    /** The utterance in progress (if the take started inside it) still starts with the wake phrase. */
    private var firstOpen = seedOpen

    /** Words of the first utterance that are the wake phrase. */
    private val skip: Int

    /** Last new word of a finished utterance. */
    private var confirmedAt: Long? = null

    /** Last change of the utterance in progress (provisional: it may turn out to be noise). */
    private var pendingAt: Long? = null
    private var pendingWords = emptyList<String>()

    init {
        val seedWords = words(seed)
        skip = if (seedWords.isEmpty()) 0 else wakeEnd(seedWords) ?: skipHint.coerceIn(0, seedWords.size)
        if (seedOpen) {
            firstOpen = true
            partial(seed, startMs)
        } else if (seedWords.isNotEmpty()) {
            firstOpen = true
            final(seed, null, startMs)
        }
    }

    /** A partial result of the utterance in progress. */
    fun partial(text: String, nowMs: Long) {
        val beyond = beyond(words(text))
        if (beyond == pendingWords) return
        val last = listOfNotNull(confirmedAt, pendingAt).maxOrNull()
        if (beyond.isNotEmpty() && last != null && nowMs - last >= MIN_GAP_MS) gaps.add(nowMs - last)
        pendingWords = beyond
        pendingAt = if (beyond.isEmpty()) null else nowMs
    }

    /**
     * The utterance ended with [text]; [confs] are the recognizer's per-word
     * confidences when it gave them. An utterance whose every word is unsure
     * is taken for noise: it neither extends the turn nor enters its text.
     */
    fun final(text: String, confs: List<Double>?, nowMs: Long) {
        val all = words(text)
        val cut = cutFor(all)
        val beyond = all.drop(cut)
        val sure = confs?.takeIf { it.size == all.size }?.drop(cut)
        val noise = sure != null && sure.isNotEmpty() && sure.all { it < NOISE_CONF }
        if (beyond.isNotEmpty() && !noise) {
            finals.add(beyond.joinToString(" "))
            confirmedAt = pendingAt ?: nowMs
        }
        firstOpen = false
        pendingWords = emptyList()
        pendingAt = null
    }

    /** Whether the turn is over at [nowMs], and why. */
    fun tick(nowMs: Long): End? {
        if (nowMs - startMs >= maxMs) return End.MAX
        val last = listOfNotNull(confirmedAt, pendingAt).maxOrNull()
            ?: return if (nowMs - startMs >= noWordsMs) End.NO_WORDS else null
        return if (nowMs - last >= silenceFor(text, baseSilenceMs, silenceMs)) End.SILENCE else null
    }

    /** Some word of the turn was heard (the wake phrase does not count). */
    val heardWords: Boolean get() = finals.isNotEmpty() || pendingWords.isNotEmpty()

    /** What the recognizer heard in the turn, without the wake phrase. */
    val text: String get() = (finals + pendingWords.joinToString(" ")).filter { it.isNotBlank() }.joinToString(" ")

    private fun beyond(all: List<String>): List<String> = all.drop(cutFor(all))

    /**
     * Wake-phrase words at the start of [all]: only in the first utterance.
     * Found again in every revision («okay comandos» may become «okay y
     * comandos»), else what the seed said.
     */
    private fun cutFor(all: List<String>): Int = if (!firstOpen) 0 else (wakeEnd(all) ?: skip).coerceAtMost(all.size)

    companion object {
        /** Vosk gives real words 0.3–1.0 even in road noise; an utterance of only lower ones is noise. */
        const val NOISE_CONF = 0.5

        /** Shortest silence that ends a turn, whatever the setting or the words. */
        const val MIN_SILENCE_MS = 1000L

        /** A pause shorter than this is just the rhythm of speech: not learned. */
        const val MIN_GAP_MS = 400L

        /** Pauses needed before the silence adapts to the person. */
        const val MIN_GAPS = 8

        /** Last words that leave a sentence open: the person is still building it. */
        private val OPEN_ENDS = setOf(
            "y", "e", "o", "u", "ni", "pero", "que", "porque", "pues", "entonces", "si", "como", "cuando",
            "donde", "mientras", "aunque", "sino", "para", "por", "con", "sin", "de", "del", "a", "al", "en",
            "sobre", "entre", "hacia", "hasta", "desde", "contra", "según", "el", "la", "los", "las", "un",
            "una", "unos", "unas", "lo", "le", "les", "se", "me", "te", "nos", "mi", "mis", "tu", "tus", "su",
            "sus", "este", "esta", "ese", "esa", "aquel", "es", "son", "está", "están", "hay", "va", "vas",
            "voy", "quiero", "puedes", "dile", "más", "muy", "eh", "em", "mm", "mmm", "ehm", "este", "osea",
            "o sea", "bueno", "digamos", "tipo", "también", "además", "luego", "después", "qué", "cuál",
        )

        /** Whole short answers: nothing more is coming. */
        private val CLOSED = setOf(
            "sí", "si", "no", "ok", "okay", "vale", "va", "listo", "dale", "claro", "correcto", "exacto",
            "gracias", "siguiente", "repite", "cuelga", "espera", "para", "cancela", "envíalo", "mándalo",
            "uno", "dos", "tres", "cuatro", "cinco", "la uno", "la dos", "la tres", "la cuatro", "la cinco",
            "opción uno", "opción dos", "opción tres", "sí envíalo", "sí mándalo", "no gracias", "sí gracias",
        )

        /**
         * The silence that ends the turn after [text]: [base] for a sentence
         * that sounds complete; more when it trails off on a connector or an
         * article; less after a whole short answer. [setting] bounds it (at
         * most twice the setting).
         */
        fun silenceFor(text: String, base: Long, setting: Long = base): Long {
            val w = words(text).map { it.lowercase().trim('.', ',', '?', '!', '¿', '¡') }.filter { it.isNotEmpty() }
            val hi = maxOf(setting * 2, MIN_SILENCE_MS)
            if (w.isEmpty()) return base.coerceIn(MIN_SILENCE_MS, hi)
            val t = when {
                w.size <= 3 && w.joinToString(" ") in CLOSED -> minOf(base, maxOf(base / 2, 1200L))
                w.last() in OPEN_ENDS || w.takeLast(2).joinToString(" ") in OPEN_ENDS ->
                    base + (base * 6 / 10).coerceIn(1000L, 3000L)
                else -> base
            }
            return t.coerceIn(MIN_SILENCE_MS, hi)
        }

        /**
         * The setting adapted to the person: just above the 90th percentile of
         * the pauses after which they went on talking (+600 ms), within 0.75×
         * and 1.5× the setting. Fewer than [MIN_GAPS] pauses: the setting.
         */
        fun adaptedSilence(setting: Long, gaps: List<Long>): Long {
            if (gaps.size < MIN_GAPS) return setting
            val sorted = gaps.sorted()
            val p90 = sorted[((sorted.size - 1) * 9 + 5) / 10]
            val lo = maxOf(MIN_SILENCE_MS, setting * 3 / 4)
            val hi = maxOf(lo, setting * 3 / 2)
            return (p90 + 600).coerceIn(lo, hi)
        }

        fun words(text: String): List<String> = text.trim().split(Regex("\\s+")).filter { it.isNotEmpty() }

        /** Words up to and including «comandos» (the end of the wake phrase), or null. */
        fun wakeEnd(words: List<String>): Int? {
            val i = words.indexOfFirst { it.lowercase().startsWith("comando") }
            return if (i < 0) null else i + 1
        }
    }
}
