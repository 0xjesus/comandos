import 'dart:math' as math;
import 'dart:typed_data';

/// Emitted WAV chunk ready for `POST /stt`.
class AudioChunk {
  const AudioChunk({
    required this.wavBytes,
    required this.speechDur,
    required this.startMs,
    required this.endMs,
    required this.overlappedTts,
  });

  final Uint8List wavBytes;
  final Duration speechDur;
  final int startMs;
  final int endMs;
  final bool overlappedTts;
}

/// Continuous PCM16 16 kHz mono ring-buffer chunker with adaptive car noise
/// floor and software half-duplex echo gate.
///
/// The underlying microphone stream stays open for the entire call (zero SCO
/// start/stop flapping). During TTS playback plus a post-TTS tail (`350 ms` on
/// Bluetooth/earbuds, `200 ms` on speaker), frames are silently dropped so the
/// AI can never hear itself say "enviar" or "aprobar".
class PcmChunker {
  PcmChunker({
    this.sampleRate = 16000,
    this.silenceCutMs = 1100,
    this.preRollMs = 400,
    this.maxChunkMs = 25000,
    this.minSpeechMs = 220,
    this.speechMarginDb = 9.0,
    this.minSpeechDb = -56.0,
    required this.onChunk,
    this.onSpeechStart,
    this.onLevel,
  }) : _preRollCapSamples = (sampleRate * preRollMs) ~/ 1000 {
    _preRoll = Int16List(_preRollCapSamples);
  }

  final int sampleRate;
  final int silenceCutMs;
  final int preRollMs;
  final int maxChunkMs;
  final int minSpeechMs;
  final double speechMarginDb;
  final double minSpeechDb;

  final void Function(AudioChunk chunk) onChunk;
  final void Function(int atMs)? onSpeechStart;
  final void Function(double meter01)? onLevel;

  final int _preRollCapSamples;
  late final Int16List _preRoll;
  int _preRollWrite = 0;
  int _preRollCount = 0;

  final List<int> _active = <int>[];
  bool _inSpeech = false;
  int _speechStartMs = 0;
  int _lastLoudMs = 0;
  int _loudFramesMs = 0;
  bool _chunkOverlappedTts = false;

  double? _floorDb;
  int _streamTimeMs = 0;
  bool _gated = false;
  int _gateUntilMs = -1;

  bool get inSpeech => _inSpeech;
  bool get isGated => _gated || _streamTimeMs < _gateUntilMs;

  /// Immediately cuts and emits any speech buffered so far (manual flush tap).
  void forceCutNow() {
    if (_inSpeech && _active.isNotEmpty) {
      _emitChunk();
    }
  }

  /// Closes the software gate immediately (TTS started or call held).
  /// Drops any partial in-progress speech so TTS echo is never transcribed.
  void closeGate() {
    _gated = true;
    _resetActive();
  }

  /// Opens the software gate after a [tailMs] echo-clearance tail.
  void openGateAfterTail({int tailMs = 350}) {
    _gated = false;
    _gateUntilMs = _streamTimeMs + tailMs;
    _resetActive();
  }

  void reset() {
    _gated = false;
    _gateUntilMs = -1;
    _floorDb = null;
    _preRollWrite = 0;
    _preRollCount = 0;
    _resetActive();
  }

  void _resetActive() {
    _active.clear();
    _inSpeech = false;
    _loudFramesMs = 0;
    _chunkOverlappedTts = false;
  }

  /// Feeds raw little-endian PCM16 mono bytes from `record.startStream`.
  void addPcmBytes(Uint8List bytes) {
    final int sampleCount = bytes.lengthInBytes ~/ 2;
    if (sampleCount == 0) return;
    final ByteData view = ByteData.sublistView(bytes);
    // Process in 20 ms frames (320 samples at 16 kHz) for crisp VAD timing.
    const int frameSamples = 320;
    int offset = 0;
    while (offset < sampleCount) {
      final int n = math.min(frameSamples, sampleCount - offset);
      final Int16List frame = Int16List(n);
      double sumSq = 0;
      for (int i = 0; i < n; i++) {
        final int s = view.getInt16((offset + i) * 2, Endian.little);
        frame[i] = s;
        final double norm = s / 32768.0;
        sumSq += norm * norm;
      }
      final int frameMs = (n * 1000) ~/ sampleRate;
      _processFrame(frame, math.sqrt(sumSq / n), frameMs);
      offset += n;
    }
  }

  void _processFrame(Int16List frame, double rms, int frameMs) {
    _streamTimeMs += frameMs;
    final double db = rms <= 1e-6 ? -120.0 : (20.0 * math.log(rms) / math.ln10).clamp(-120.0, 0.0);

    if (_gated || _streamTimeMs < _gateUntilMs) {
      onLevel?.call(0.0);
      return;
    }

    onLevel?.call(((db + 60.0) / 60.0).clamp(0.0, 1.0));

    // Cap initial floor at -32 dBFS so an initial Bluetooth SCO pop or loud
    // truck idle rumble can never trap the VAD floor too high and deafen the mic.
    final double floor = _floorDb ?? math.min(db, -32.0);
    final bool speech = db >= minSpeechDb && db >= floor + speechMarginDb;
    // Follow quiet at once, adapt slowly to steady road noise, freeze during speech.
    _floorDb = db < floor ? db : math.min(-24.0, floor + (db - floor) * (speech ? 0.0005 : 0.015));

    if (!_inSpeech) {
      _pushPreRoll(frame);
      if (speech) {
        _inSpeech = true;
        _speechStartMs = _streamTimeMs - frameMs;
        _lastLoudMs = _streamTimeMs;
        _loudFramesMs = frameMs;
        _chunkOverlappedTts = false;
        _active.clear();
        _drainPreRollInto(_active);
        onSpeechStart?.call(_speechStartMs);
      }
      return;
    }

    for (int i = 0; i < frame.length; i++) {
      _active.add(frame[i]);
    }
    if (speech) {
      _lastLoudMs = _streamTimeMs;
      _loudFramesMs += frameMs;
    }

    final int silentFor = _streamTimeMs - _lastLoudMs;
    final int totalDur = _streamTimeMs - _speechStartMs;
    if (silentFor >= silenceCutMs || totalDur >= maxChunkMs) {
      _emitChunk();
    }
  }

  void _emitChunk() {
    final int speechMs = math.max(_loudFramesMs, _lastLoudMs - _speechStartMs);
    if (speechMs < minSpeechMs || _active.isEmpty) {
      _resetActive();
      return;
    }
    final Uint8List wav = encodePcm16Wav(_active, sampleRate: sampleRate);
    final AudioChunk chunk = AudioChunk(
      wavBytes: wav,
      speechDur: Duration(milliseconds: speechMs),
      startMs: _speechStartMs,
      endMs: _streamTimeMs,
      overlappedTts: _chunkOverlappedTts,
    );
    _resetActive();
    onChunk(chunk);
  }

  void _pushPreRoll(Int16List frame) {
    for (int i = 0; i < frame.length; i++) {
      _preRoll[_preRollWrite] = frame[i];
      _preRollWrite = (_preRollWrite + 1) % _preRollCapSamples;
      if (_preRollCount < _preRollCapSamples) _preRollCount++;
    }
  }

  void _drainPreRollInto(List<int> target) {
    if (_preRollCount == 0) return;
    final int start = (_preRollWrite - _preRollCount + _preRollCapSamples) % _preRollCapSamples;
    for (int i = 0; i < _preRollCount; i++) {
      target.add(_preRoll[(start + i) % _preRollCapSamples]);
    }
    _preRollWrite = 0;
    _preRollCount = 0;
  }
}

/// Encodes mono 16-bit signed PCM samples into a standard 44-byte RIFF WAV.
Uint8List encodePcm16Wav(List<int> samples, {int sampleRate = 16000}) {
  final int dataBytes = samples.length * 2;
  final ByteData b = ByteData(44 + dataBytes);
  void ascii(int offset, String s) {
    for (int i = 0; i < s.length; i++) {
      b.setUint8(offset + i, s.codeUnitAt(i));
    }
  }

  ascii(0, 'RIFF');
  b.setUint32(4, 36 + dataBytes, Endian.little);
  ascii(8, 'WAVE');
  ascii(12, 'fmt ');
  b.setUint32(16, 16, Endian.little);
  b.setUint16(20, 1, Endian.little); // PCM
  b.setUint16(22, 1, Endian.little); // mono
  b.setUint32(24, sampleRate, Endian.little);
  b.setUint32(28, sampleRate * 2, Endian.little);
  b.setUint16(32, 2, Endian.little);
  b.setUint16(34, 16, Endian.little);
  ascii(36, 'data');
  b.setUint32(40, dataBytes, Endian.little);
  for (int i = 0; i < samples.length; i++) {
    b.setInt16(44 + i * 2, samples[i].clamp(-32768, 32767), Endian.little);
  }
  return b.buffer.asUint8List();
}
