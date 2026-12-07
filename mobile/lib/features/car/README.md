# car

"Modo auto": a hands-free **call** with one Claude Code session, the
orchestrator (`dash/native/auto.rs` on the desktop), which reads and drives the
other sessions and asks for a «sí» before it sends or answers anything. In
Android Auto, sessions are conversations instead
(`features/notifications/car_text.dart`). Open it with `CarMode.open(context)`
from the sessions app bar, the chat menu or settings; it is always the
orchestrator call.

## The call

1. Opening it connects to the orchestrator (`POST /auto/session`), says «Listo.
   Di OK ComandOS cuando me necesites.» and sleeps. Nothing is heard or sent
   until «OK ComandOS», «Hablar» or the steering wheel.
2. The person's turn starts the moment the phrase is heard, without letting go
   of the microphone (see «One microphone» below): «OK ComandOS, qué hay de
   nuevo» in one breath is kept whole, and «OK ComandOS» followed by a pause to
   think waits for the words. An earcon plays meanwhile. The turn ends when no
   new words were heard for the silence set in Ajustes › Voz (3 s by default,
   1–6 s), or empty after 8 s without words; 10 minutes at most. Pauses
   shorter than the silence never cut it.
3. The recording is transcribed like the chat's dictation (Whisper on the
   desktop, free, or OpenAI when chosen; same retries) and the wake phrase is
   taken off the text. When nothing can transcribe, or it fails or hears
   nothing, what the phone heard offline is the text: a turn in which words were heard is never dropped.
   A turn without words (silence, road noise) is dropped without transcribing.
4. The text goes to the orchestrator through the outbox; its answer is read
   aloud WHOLE (not the chat's read mode), in chunks, with Edge (free; the next
   chunk renders while one plays) and shown small on screen («Tú» /
   «ComandOS»). «Hablar» or the steering wheel cut the reading and listen.
5. After an answer it listens for a follow-up (the orchestrator often asks
   «Sí?»); 10 s without words and it sleeps again.
6. On the phone, as the whole utterance: «cuelga» hangs up, «repite» reads the
   last answer again, «espera» sleeps now. When the orchestrator itself asks a
   question (a permission), its options are read and a number is heard with the
   phone's recognizer (Modo auto's microphone is let go first), confirmed, and
   answered.
7. `CarService` (Android, microphone + media playback) keeps the call going
   with the screen off or Maps in front; its media session gets the steering
   wheel / headset buttons: ⏯ / ⏭ talk, end the turn or cut the reading;
   hang-up hangs up.

## Announcements, barge-in, permissions, sounds

- **Reply feed** (`voice/reply_feed.dart`): `GET /replies?after=&wait=25`, a
  long-poll loop held while Modo auto or a chat with «Leer nuevas» is open.
  Cursor persisted per desktop (`reply_feed.json`), events deduped by turn,
  backoff 1 s → 30 s, first run starts at the present (no replay). 404 (older
  desktop): `availability = unsupported`, probes every 5 min; callers keep
  their transcript path (`ReplyWatcher`).
- **Announcements** (`announcements.dart`): what other sessions finish or ask
  goes into ONE serial queue (each turn once, «ask_cleared» removes its ask,
  events older than 10 min dropped). Said only while the call sleeps or waits,
  never during the person's turn: earcon, «sesión. one or two sentences»
  (deterministic, `text_prep.dart`), and «Quieres la respuesta completa?» when
  there is more; «sí» / «léela» reads it all, «no» / silence goes on. An ask
  from another session opens the person's turn (the orchestrator answers it).
- **Barge-in** (`barge_in.dart`): while it talks, «para»/«ya» stop and listen,
  «siguiente» skips, «repite» repeats, «cancela» drops the queue. Hearing the
  person over the car's speakers needs echo cancellation, so the native side
  feeds it: `CarVoice.instance.heardWhileTalking(text)` (recognizer text while
  `CarVoice.instance.talkingChanged` is true), or `interrupt()`, `next()`,
  `repeat()`, `cancel()`, `pushToTalk()` from buttons. Steering wheel ⏭ / ⏮
  skip / repeat an announcement.
- **Permissions**: a message the outbox holds behind an open question
  (`SendKind.waitingPrompt`) offers that question, then reads the answer to
  the message. After each answer a new question is offered too. A miss plays
  the error sound and asks again (3 tries), «repite» rereads, «cancela» leaves
  it open (and «repite» on a later turn offers it). What is said with a
  question open may be its answer («sí», «no», «la dos»). Options that approve
  more than once or touch deletes / pushes / production need a spoken «sí»
  (`needsConfirmation`); a plain «Yes» to something harmless is answered.
- **Earcons** (`voice/earcons.dart`): listening, sent, reply, approval, error,
  synthesised as tiny WAVs in the cache; «Sonidos del Modo auto» in Ajustes ›
  Voz turns them off.

## One microphone: «OK ComandOS» and the turn

`CarListener.kt` holds the microphone (AudioRecord, VOICE_RECOGNITION, 16 kHz)
and runs Vosk's small Spanish model offline (the model is fetched and checked
at build time, never committed).

- Asleep, every new piece of text goes to Dart, which matches the phrase
  (`wake_phrase.dart`, `isWakePhrase`); the last 3 s of audio stay in a ring.
  Nothing it hears while asleep leaves the phone.
- On a match the call asks for the take (`CarPorts.takeAfterWake`): the same
  recording turns into a 16 kHz WAV that starts 2.5 s back (the phrase and
  what followed it), in the dictation's takes folder. A follow-up opens a
  take directly.
- The end of the turn is decided by words, not by level
  (`TakeEndpointer.kt`, JVM unit tests in `android/app/src/test`): in a
  moving car the voice is often not much louder than the road, but the road
  does not become words. The wake phrase does not count as words of the
  turn; an utterance whose every word Vosk is unsure of (< 0.5) is noise.
- Dart gets `{path, text, words}` (`car_mic.dart`), can end a take now
  («Hablar», the wheel) or cancel it (hang up), and frees the microphone
  before the phone's recognizer listens. After a take the microphone is
  free while the reply is read.
- If Modo auto's microphone cannot record (no model, microphone busy), the
  chat's dictation records the turn instead.

## Cost

Speaking is free: an Edge neural voice by default (`edge_voice.dart`: the
desktop renders it with `edge-tts` at `POST /tts`; the text goes to
Microsoft) or the phone's voice. When Edge fails or is slow the phone's voice
speaks at once. Listening after the wake phrase is an OpenAI transcription
(like the chat's dictation; the WAV is ≈ 1 MB per 30 s); turns without words
are dropped without transcribing.

## Files

- `orchestrator_call.dart`: the call as a pure state machine over
  `CarPorts` and an `OrchestratorLink` (tested with fakes).
- `orchestrator_screen.dart`: wiring (link, ports, wake, Android service).
- `orchestrator_view.dart`: the call screen, pure (state in, callbacks out).
- `car_ports.dart`: `CarPorts` and its live version (Modo auto's microphone,
  transcription, Edge/phone voice, outbox, chat).
- `car_mic.dart`: `CarMic`, Modo auto's microphone (`CarListener.kt`).
- `car_commands.dart`, `option_parser.dart`: spoken commands and options.
- `on_device.dart`, `edge_voice.dart`, `wake_phrase.dart`: voices and the wake phrase.

Sends go only through `sl.get<Outbox>().enqueue(...)`. Dictated text that was
not sent goes to the session's draft, never lost.
