import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../../feel/feel.dart';
import '../../../state/hush_settings.dart';
import '../../../voice/voice_platform_events.dart';
import '../mention/mention_text_controller.dart';
import 'hush_voice_message.dart';
import 'voice_bridge.dart';
import 'voice_controller.dart';

enum HushPhase { idle, recording, refining }

/// Gesture target while holding the Hush mic trigger:
/// - [send]: release to flush and send directly as a Hush voice message.
/// - [keepInInput]: release to flush and keep clean transcript in the input field.
/// - [cancel]: release to discard and restore pre-hold draft.
enum HushGestureZone { send, keepInInput, cancel }

class HushAudioFrame {
  const HushAudioFrame({required this.bytes, required this.level});
  final Uint8List bytes;
  final double level;
}

/// Abstract audio stream source so unit tests can drive HushVoiceController deterministically.
abstract class HushAudioSource {
  Future<VoicePermission> requestPermission();
  Future<void> start({required double preampGain, int maxSeconds = 300});
  Future<void> stop();
  Future<void> cancel();
  Stream<HushAudioFrame> get frames;
  Stream<int> get errors;
}

/// Native `dsh/voice` `startHushStream` capture backed by VoiceChannel.swift.
class MethodChannelHushAudioSource implements HushAudioSource {
  static const _methods = MethodChannel('dsh/voice');
  static int _nextSession = 10000;

  final _frames = StreamController<HushAudioFrame>.broadcast();
  final _errors = StreamController<int>.broadcast();
  StreamSubscription<dynamic>? _sub;
  int _session = 0;

  @override
  Stream<HushAudioFrame> get frames => _frames.stream;

  @override
  Stream<int> get errors => _errors.stream;

  @override
  Future<VoicePermission> requestPermission() async {
    try {
      final result = await _methods.invokeMethod<String>('requestPermission');
      return switch (result) {
        'granted' => VoicePermission.granted,
        'blocked' => VoicePermission.blocked,
        _ => VoicePermission.denied,
      };
    } catch (_) {
      return VoicePermission.denied;
    }
  }

  @override
  Future<void> start({required double preampGain, int maxSeconds = 300}) async {
    await _sub?.cancel();
    final id = _session = ++_nextSession;
    _sub = voicePlatformEvents.listen((raw) {
      if (raw is! Map || raw['sessionId'] != id || _session != id) return;
      final type = raw['type'];
      if (type == 'hushChunk') {
        final bytes = raw['bytes'];
        if (bytes is Uint8List && bytes.isNotEmpty) {
          final level = ((raw['level'] as num?) ?? 0).toDouble().clamp(0.0, 1.0);
          _frames.add(HushAudioFrame(bytes: bytes, level: level));
        }
      } else if (type == 'error') {
        _errors.add(((raw['code'] as num?) ?? VoiceError.recorderFailed).toInt());
      }
    });
    try {
      await _methods.invokeMethod<void>('startHushStream', {
        'sessionId': id,
        'preampGain': preampGain,
        'maxSeconds': maxSeconds,
      });
    } catch (_) {
      await _sub?.cancel();
      _sub = null;
      _session = 0;
      rethrow;
    }
  }

  @override
  Future<void> stop() async {
    try {
      await _methods.invokeMethod<void>('stop');
    } catch (_) {
      // Already stopped.
    }
    await _sub?.cancel();
    _sub = null;
  }

  @override
  Future<void> cancel() async {
    _session = ++_nextSession;
    await _sub?.cancel();
    _sub = null;
    try {
      await _methods.invokeMethod<void>('cancel');
    } catch (_) {
      // Already stopped.
    }
  }

  Future<void> dispose() async {
    await cancel();
    await _frames.close();
    await _errors.close();
  }
}

/// Abstract WebSocket connection for testability (production uses dart:io WebSocket).
abstract class HushSocket {
  Stream<dynamic> get stream;
  void sendText(String text);
  void sendBytes(Uint8List bytes);
  Future<void> close();
}

class _IoHushSocket implements HushSocket {
  _IoHushSocket(this._ws);
  final WebSocket _ws;

  @override
  Stream<dynamic> get stream => _ws;

  @override
  void sendText(String text) {
    if (_ws.readyState == WebSocket.open) _ws.add(text);
  }

  @override
  void sendBytes(Uint8List bytes) {
    if (_ws.readyState == WebSocket.open) _ws.add(bytes);
  }

  @override
  Future<void> close() async {
    try {
      await _ws.close();
    } catch (_) {}
  }
}

typedef HushSocketConnector = Future<HushSocket> Function(String url, String token);

Future<HushSocket> defaultHushSocketConnector(String url, String token) async {
  final headers = <String, dynamic>{
    if (token.isNotEmpty) 'Authorization': 'Bearer $token',
  };
  final ws = await WebSocket.connect(url, headers: headers).timeout(const Duration(seconds: 3));
  return _IoHushSocket(ws);
}

/// Wrap raw 16 kHz mono PCM16 LE samples in a canonical 44-byte RIFF/WAVE header.
Uint8List wrapHushPcm16AsWav(Uint8List pcm) {
  final evenLen = pcm.length & ~1;
  final wav = Uint8List(44 + evenLen);
  final hdr = ByteData.sublistView(wav, 0, 44);
  wav.setRange(0, 4, const [0x52, 0x49, 0x46, 0x46]); // RIFF
  hdr.setUint32(4, 36 + evenLen, Endian.little);
  wav.setRange(8, 12, const [0x57, 0x41, 0x56, 0x45]); // WAVE
  wav.setRange(12, 16, const [0x66, 0x6d, 0x74, 0x20]); // fmt 
  hdr.setUint32(16, 16, Endian.little); // PCM fmt chunk size
  hdr.setUint16(20, 1, Endian.little); // PCM format
  hdr.setUint16(22, 1, Endian.little); // Mono
  hdr.setUint32(24, 16000, Endian.little); // 16 kHz sample rate
  hdr.setUint32(28, 32000, Endian.little); // Byte rate = 16000 * 1 * 2
  hdr.setUint16(32, 2, Endian.little); // Block align
  hdr.setUint16(34, 16, Endian.little); // Bits per sample
  wav.setRange(36, 40, const [0x64, 0x61, 0x74, 0x61]); // data
  hdr.setUint32(40, evenLen, Endian.little);
  wav.setRange(44, 44 + evenLen, pcm, 0);
  return wav;
}

/// Mobile quiet-voice controller:
/// - Hold & speak -> Release sends immediately with waveform + homophone tolerance
/// - Reuses the active DSH Remote encrypted connection (`speech/transcribe`) so 5G / Wi-Fi / anywhere
///   works with zero separate LAN IP or secondary connection; falls back to legacy WS only when needed.
/// - Slide up -> Release keeps clean transcript in input box without sending
/// - Slide left -> Cancel and restore pre-hold draft
/// - Quick tap -> Hands-free locked dictation with Cancel / Keep-in-Input / Send controls
class HushVoiceController extends ChangeNotifier with WidgetsBindingObserver {
  HushVoiceController({
    required this.input,
    required this.settings,
    required this.sessionId,
    this.client,
    this.fallbackVoice,
    this.onDirectSend,
    HushAudioSource? audio,
    HushSocketConnector? connect,
    this.onMessage,
    this.onRecognized,
    bool observeLifecycle = true,
  }) : _audio = audio ?? MethodChannelHushAudioSource(),
       _ownsAudio = audio == null,
       _connect = connect ?? defaultHushSocketConnector,
       _observing = observeLifecycle {
    if (_observing) WidgetsBinding.instance.addObserver(this);
  }

  final TextEditingController input;
  final HushSettings Function() settings;
  final String? Function() sessionId;
  final DshClient? Function()? client;
  final VoiceInputController? fallbackVoice;

  /// Called on release when direct-send is selected; receives formatted [HushVoiceMessage] text.
  final void Function(String wireText)? onDirectSend;
  final HushAudioSource _audio;
  final bool _ownsAudio;
  final HushSocketConnector _connect;
  final bool _observing;

  void Function(VoiceMessage message)? onMessage;
  final VoidCallback? onRecognized;

  final ValueNotifier<double> level = ValueNotifier<double>(0);

  HushPhase _phase = HushPhase.idle;
  HushGestureZone _gestureZone = HushGestureZone.send;
  bool _lockedHandsFree = false;
  Timer? _closeTimer;

  bool _disposed = false;
  int _generation = 0;

  static const int _kBytesPerSec = 32000; // 16 kHz * 1 ch * 2 bytes
  static const int _kMinSpeechBytes = 3200; // 100 ms
  static const int _kFirstDraftBytes = 24000; // ~0.75 s for fast first live preview
  static const int _kDraftStepBytes = 32000; // ~1.0 s live preview refresh cadence
  static const int _kSoftMaxUttBytes = 10 * _kBytesPerSec; // 10 s soft split on micro-pause
  static const int _kHardMaxUttBytes = 13 * _kBytesPerSec; // 13 s hard split cap

  // Per-hold state
  HushSocket? _ws;
  StreamSubscription<dynamic>? _wsSub;
  StreamSubscription<HushAudioFrame>? _frameSub;
  StreamSubscription<int>? _errSub;
  bool _useRemoteTunnel = false;
  DshClient? _activeRemote;
  bool _activeWhisperMode = true;
  final BytesBuilder _pcmBuffer = BytesBuilder(copy: false);
  final List<Uint8List> _commitQueue = [];
  int _uttSeq = 0;
  int _uttVoiceMs = 0;
  int _uttSilenceMs = 0;
  int _lastDraftBytes = 0;
  double _levelFloor = 0.004;
  bool _rpcInFlight = false;
  bool _flushPending = false;
  Duration _flushElapsed = Duration.zero;
  List<double> _flushSamples = const [];
  String _baseSnapshot = '';
  int _anchorStart = 0;
  int _activeLen = 0;
  DateTime? _recordStart;
  final List<double> _waveSamples = [];
  final List<String> _pinyinParts = [];
  bool _stopping = false;
  bool _pendingRelease = false;
  bool _pendingDirectSend = false;
  bool _pendingLock = false;
  bool _connecting = false;

  DshClient? get _remoteClient {
    final c = client?.call();
    return (c != null && c.canTranscribe) ? c : null;
  }

  HushPhase get phase => _phase;
  HushGestureZone get gestureZone => _gestureZone;
  bool get lockedHandsFree => _lockedHandsFree;
  bool get active => _phase != HushPhase.idle;
  bool get available => settings().enabled && (_remoteClient != null || settings().configured);
  bool get whisperMode => settings().whisperMode;
  bool get autoSendOnRelease => settings().autoSendOnRelease && onDirectSend != null;

  HushGestureZone get defaultZone => autoSendOnRelease ? HushGestureZone.send : HushGestureZone.keepInInput;

  void setGestureZone(HushGestureZone zone) {
    if (_gestureZone == zone) return;
    _gestureZone = zone;
    _notify();
  }

  /// Begin a push-to-talk hold (also the entry point before a quick-tap promotes to hands-free lock).
  Future<void> beginHold() async {
    if (_disposed || active || _connecting) return;
    final cfg = settings();
    final remote = _remoteClient;
    if (!cfg.enabled || (remote == null && !cfg.configured)) {
      unawaited(fallbackVoice?.start());
      return;
    }

    final existing = input.text;
    final gen = ++_generation;
    _connecting = true;
    _stopping = false;
    _pendingRelease = false;
    _pendingDirectSend = false;
    _pendingLock = false;
    _lockedHandsFree = false;
    _useRemoteTunnel = false;
    _activeRemote = null;
    _activeWhisperMode = cfg.whisperMode;
    _pcmBuffer.clear();
    _commitQueue.clear();
    _uttSeq = 0;
    _uttVoiceMs = 0;
    _uttSilenceMs = 0;
    _lastDraftBytes = 0;
    _levelFloor = 0.004;
    _rpcInFlight = false;
    _flushPending = false;
    _flushElapsed = Duration.zero;
    _flushSamples = const [];
    _gestureZone = defaultZone;
    _phase = HushPhase.recording;
    _baseSnapshot = existing;
    final sel = input.selection;
    _anchorStart = sel.isValid && sel.start >= 0 ? sel.start.clamp(0, existing.length) : existing.length;
    _activeLen = 0;
    _recordStart = DateTime.now();
    _waveSamples.clear();
    _pinyinParts.clear();
    _notify();

    // 1. Ensure mic permission
    final perm = await _audio.requestPermission();
    if (!_isGen(gen)) return;
    if (perm != VoicePermission.granted) {
      _resetIdle();
      onMessage?.call(
        VoiceMessage(
          perm == VoicePermission.blocked ? '请在系统设置中开启麦克风权限' : '需要麦克风权限才能气声输入',
          openSettings: perm == VoicePermission.blocked,
        ),
      );
      return;
    }

    // 2. Prefer unified DSH Remote encrypted tunnel (`speech/transcribe`) so 5G / Wi-Fi / anywhere
    //    works over the single active connection with zero separate LAN WebSocket!
    if (remote != null) {
      _useRemoteTunnel = true;
      _activeRemote = remote;
    } else {
      // Legacy fallback: direct Mac LAN WebSocket when no Remote speech tunnel is available
      HushSocket? ws;
      for (final ep in cfg.endpoints) {
        if (!_isGen(gen)) return;
        try {
          ws = await _connect(ep, cfg.token);
          break;
        } catch (_) {
          // Try next configured endpoint
        }
      }
      if (!_isGen(gen)) {
        await ws?.close();
        return;
      }
      if (ws == null) {
        _resetIdle();
        if (fallbackVoice != null && fallbackVoice!.available) {
          onMessage?.call(const VoiceMessage('Mac Hush 离线，已切换手机本机语音'));
          unawaited(fallbackVoice!.start());
        } else {
          onMessage?.call(const VoiceMessage('无法连接 Mac Hush 服务，请检查 Wi-Fi 或设置', change: true));
        }
        return;
      }

      _ws = ws;
      _wsSub = ws.stream.listen(
        (raw) => _onWsMessage(gen, raw),
        onError: (_) {
          if (!_isGen(gen)) return;
          _teardown(restoreDraft: false);
          onMessage?.call(const VoiceMessage('Hush 语音连接中断'));
        },
        onDone: () {
          if (!_isGen(gen)) return;
          _finalizeAfterFlush();
        },
      );

      // 3. Send initial session & DSP config (fast 0.55s first draft for snappy feedback)
      ws.sendText(
        jsonEncode({
          'type': 'config',
          'session_id': sessionId() ?? '',
          'dsp_mode': cfg.dspMode,
          'mode': 'dictate',
          'edit_target_draft': existing,
          'confirmed_text': existing.length > 500 ? existing.substring(existing.length - 500) : existing,
          'silence_sec': 0.85,
          'first_draft_sec': 0.55,
        }),
      );
    }

    // 4. Start native iOS measurement-mode 6x tanh streaming capture
    _frameSub = _audio.frames.listen((frame) {
      if (!_isGen(gen)) return;
      if (!_stopping) {
        level.value = frame.level;
        if (_waveSamples.length < 4096) {
          _waveSamples.add(frame.level);
        }
      }
      if (_useRemoteTunnel) {
        if (_stopping) {
          // Keep the final <64 ms tail flushed by VoiceChannel.swift.finish() so the last syllable is never clipped.
          _pcmBuffer.add(frame.bytes);
        } else {
          _onRemoteAudioFrame(gen, frame);
        }
      } else if (!_stopping) {
        _ws?.sendBytes(frame.bytes);
      }
    });
    _errSub = _audio.errors.listen((code) {
      if (!_isGen(gen)) return;
      _teardown(restoreDraft: false);
      onMessage?.call(VoiceMessage(voiceErrorText(code)));
    });

    try {
      await _audio.start(preampGain: cfg.preampGain, maxSeconds: 300);
    } on MissingPluginException {
      if (!_isGen(gen)) return;
      _teardown(restoreDraft: false);
      if (fallbackVoice != null && fallbackVoice!.available) {
        unawaited(fallbackVoice!.start());
      }
      return;
    } catch (_) {
      if (!_isGen(gen)) return;
      _teardown(restoreDraft: false);
      onMessage?.call(const VoiceMessage('无法启动麦克风采集'));
      return;
    }

    if (!_isGen(gen)) {
      await _audio.cancel();
      return;
    }

    _connecting = false;
    if (_pendingLock) {
      _lockedHandsFree = true;
      _pendingLock = false;
      _notify();
    }
    if (_pendingRelease) {
      final send = _pendingDirectSend;
      _pendingRelease = false;
      await finishHold(directSend: send);
    }
  }

  /// Quick tap promotes an active press into hands-free locked dictation.
  void lockHandsFree() {
    if (!active || _stopping) return;
    if (_connecting) {
      _pendingLock = true;
      return;
    }
    if (!_lockedHandsFree) {
      _lockedHandsFree = true;
      _gestureZone = defaultZone;
      Feel.tick();
      _notify();
    }
  }

  /// Finalize current dictation:
  /// - [directSend] = true: flush ASR, wrap as [HushVoiceMessage], and invoke [onDirectSend].
  /// - [directSend] = false: flush ASR and leave clean transcript in [input].
  Future<void> finishHold({bool? directSend}) async {
    if (!active || _stopping) return;
    final wantSend = (directSend ?? autoSendOnRelease) && onDirectSend != null;
    if (_connecting) {
      _pendingRelease = true;
      _pendingDirectSend = wantSend;
      return;
    }
    _stopping = true;
    _pendingDirectSend = wantSend;
    _gestureZone = wantSend ? HushGestureZone.send : HushGestureZone.keepInInput;
    _lockedHandsFree = false;
    final gen = _generation;
    await _stopMicOnly();
    if (!_isGen(gen)) return;
    _clearProvisional();

    _phase = HushPhase.refining;
    _notify();

    if (_useRemoteTunnel) {
      final pcm = _pcmBuffer.takeBytes();
      _uttSeq++;
      _uttVoiceMs = 0;
      _uttSilenceMs = 0;
      _lastDraftBytes = 0;
      final elapsed = _recordStart == null ? Duration.zero : DateTime.now().difference(_recordStart!);
      final samples = List<double>.of(_waveSamples);
      final remote = _activeRemote;
      if (remote == null) {
        _finalizeAfterFlush(overrideElapsed: elapsed, overrideSamples: samples);
        return;
      }
      if (pcm.length >= _kMinSpeechBytes) {
        const maxChunkBytes = 40 * _kBytesPerSec;
        for (var offset = 0; offset < pcm.length; offset += maxChunkBytes) {
          final end = (offset + maxChunkBytes < pcm.length) ? offset + maxChunkBytes : pcm.length;
          final slice = Uint8List.sublistView(pcm, offset, end);
          if (slice.length >= _kMinSpeechBytes) {
            _commitQueue.add(slice);
          }
        }
      }
      _flushPending = true;
      _flushElapsed = elapsed;
      _flushSamples = samples;
      _pumpRemoteQueue(gen);
      return;
    }

    if (_ws != null) {
      _ws!.sendText(jsonEncode({'type': 'flush'}));
      _closeTimer?.cancel();
      _closeTimer = Timer(const Duration(seconds: 8), () {
        if (!_disposed && active) _finalizeAfterFlush();
      });
    } else {
      _finalizeAfterFlush();
    }
  }

  void _onRemoteAudioFrame(int gen, HushAudioFrame frame) {
    final frameMs = (frame.bytes.length * 1000) ~/ _kBytesPerSec;
    _pcmBuffer.add(frame.bytes);

    // VoiceChannel.swift computes level = rms_raw * 22.0: a real -43 dB quiet whisper has level ~0.025,
    // while a quiet night room floor (-78 dB) has level ~0.0005. Keep lower bound at 0.012 so soft whispers
    // always trigger live streaming text in the input box!
    final voiceThreshold = (_levelFloor * 1.8).clamp(0.012, 0.25);
    final isVoice = frame.level >= voiceThreshold;
    if (!isVoice) {
      _levelFloor = _levelFloor * 0.92 + frame.level * 0.08;
    }
    if (isVoice) {
      _uttVoiceMs += frameMs;
      _uttSilenceMs = 0;
    } else if (_uttVoiceMs > 0) {
      _uttSilenceMs += frameMs;
    } else if (frame.level < 0.008 && _pcmBuffer.length > 16000) {
      // Trim only true pre-speech silence (level < 0.008) so quiet whisper onsets are never trimmed.
      final raw = _pcmBuffer.takeBytes();
      final keepStart = raw.length - 10240;
      _pcmBuffer.add(Uint8List.sublistView(raw, keepStart));
    }

    // 1. Auto-commit completed sentence on natural pause (~0.85s) or long continuous monologue cap
    final naturalPause = _uttVoiceMs >= 450 && _uttSilenceMs >= 850 && _pcmBuffer.length >= 16000;
    final softCap = _pcmBuffer.length >= _kSoftMaxUttBytes && _uttSilenceMs >= 200;
    final hardCap = _pcmBuffer.length >= _kHardMaxUttBytes;
    if (naturalPause || softCap || hardCap) {
      final raw = _pcmBuffer.takeBytes();
      Uint8List slice = raw;
      if (hardCap && !naturalPause && raw.length >= _kSoftMaxUttBytes + _kMinSpeechBytes) {
        final cut = _cutAtQuietestPcmBoundary(raw, _kSoftMaxUttBytes, raw.length);
        slice = Uint8List.sublistView(raw, 0, cut);
        if (raw.length - cut > 0) {
          _pcmBuffer.add(Uint8List.sublistView(raw, cut));
        }
      }
      _uttSeq++;
      _uttVoiceMs = _pcmBuffer.length > 0 ? (_pcmBuffer.length * 1000) ~/ _kBytesPerSec : 0;
      _uttSilenceMs = 0;
      _lastDraftBytes = 0;
      _commitQueue.add(slice);
      _pumpRemoteQueue(gen);
      return;
    }

    // 2. Live streaming draft preview while speaking (~0.75s first draft, ~1.0s cadence thereafter)
    if (_rpcInFlight || _commitQueue.isNotEmpty) return;
    final bufLen = _pcmBuffer.length;
    final wantFirstDraft = _lastDraftBytes == 0 && _uttVoiceMs >= 400 && bufLen >= _kFirstDraftBytes;
    final wantNextDraft = _lastDraftBytes > 0 && _uttVoiceMs >= 400 && (bufLen - _lastDraftBytes) >= _kDraftStepBytes;
    if (wantFirstDraft || wantNextDraft) {
      final snap = _pcmBuffer.toBytes();
      _lastDraftBytes = snap.length;
      unawaited(_runLiveDraftRpc(gen, _uttSeq, snap));
    }
  }

  int _cutAtQuietestPcmBoundary(Uint8List pcm, int minByte, int maxByte) {
    const winBytes = 2560; // 80 ms at 16 kHz PCM16
    const stepBytes = 640; // 20 ms
    final lo = (minByte & ~1).clamp(0, pcm.length);
    final hi = ((maxByte - winBytes) & ~1).clamp(lo, pcm.length);
    if (hi <= lo) return pcm.length & ~1;
    final data = ByteData.sublistView(pcm);
    var bestCut = pcm.length & ~1;
    var bestEnergy = double.infinity;
    for (var pos = lo; pos <= hi; pos += stepBytes) {
      var energy = 0.0;
      for (var i = pos; i < pos + winBytes; i += 2) {
        final s = data.getInt16(i, Endian.little).toDouble();
        energy += s * s;
      }
      if (energy < bestEnergy) {
        bestEnergy = energy;
        bestCut = (pos + (winBytes ~/ 2)) & ~1;
      }
    }
    return bestCut;
  }

  Future<void> _runLiveDraftRpc(int gen, int seq, Uint8List pcm) async {
    final remote = _activeRemote;
    if (remote == null || _rpcInFlight || !_isGen(gen)) return;
    _rpcInFlight = true;
    final providerId = _activeWhisperMode ? 'hush-whisper' : 'hush-normal';
    try {
      final wav = wrapHushPcm16AsWav(pcm);
      final res = await remote.transcribe(
        wav,
        providerId: providerId,
        language: 'auto',
        timeout: const Duration(seconds: 12),
      );
      if (!_isGen(gen) || _stopping || _uttSeq != seq) return;
      final text = res.text.trim();
      if (text.isNotEmpty) {
        _writeActiveSpan(text, commit: false, lockedLen: 0);
      }
    } catch (_) {
      // Live preview is best-effort; final commit on pause/release will still transcribe cleanly.
    } finally {
      if (_isGen(gen)) {
        _rpcInFlight = false;
        _pumpRemoteQueue(gen);
      }
    }
  }

  void _pumpRemoteQueue(int gen) {
    if (!_isGen(gen) || _rpcInFlight) return;
    final remote = _activeRemote;
    if (remote == null) {
      if (_flushPending) {
        _flushPending = false;
        _finalizeAfterFlush(overrideElapsed: _flushElapsed, overrideSamples: _flushSamples);
      }
      return;
    }
    if (_commitQueue.isNotEmpty) {
      final slice = _commitQueue.removeAt(0);
      unawaited(_runCommitRpc(gen, remote, slice));
      return;
    }
    if (_flushPending) {
      _flushPending = false;
      _finalizeAfterFlush(overrideElapsed: _flushElapsed, overrideSamples: _flushSamples);
    }
  }

  Future<void> _runCommitRpc(int gen, DshClient remote, Uint8List pcm) async {
    _rpcInFlight = true;
    final providerId = _activeWhisperMode ? 'hush-whisper' : 'hush-normal';
    try {
      final wav = wrapHushPcm16AsWav(pcm);
      final res = await remote.transcribe(
        wav,
        providerId: providerId,
        language: 'auto',
        timeout: const Duration(seconds: 30),
      );
      if (!_isGen(gen)) return;
      final piece = res.text.trim();
      if (piece.isNotEmpty) {
        _writeActiveSpan(piece, commit: true, lockedLen: piece.length);
        onRecognized?.call();
      } else if (_activeLen > 0) {
        _writeActiveSpan('', commit: false, lockedLen: 0);
      }
    } catch (err) {
      if (!_isGen(gen)) return;
      _commitQueue.clear();
      _flushPending = false;
      _teardown(restoreDraft: false);
      final detail = err.toString().split('\n').first;
      onMessage?.call(VoiceMessage('Hush 识别失败：$detail'));
      return;
    } finally {
      if (_isGen(gen)) {
        _rpcInFlight = false;
        _pumpRemoteQueue(gen);
      }
    }
  }

  /// Cancel immediately and restore draft to pre-hold snapshot.
  Future<void> cancel() async {
    if (!active && !_connecting) return;
    Feel.tick();
    _teardown(restoreDraft: true);
  }

  void _onWsMessage(int gen, dynamic raw) {
    if (!_isGen(gen) || raw is! String) return;
    final Map<String, dynamic> msg;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map<String, dynamic>) return;
      msg = decoded;
    } catch (_) {
      return;
    }

    switch (msg['type']) {
      case 'draft':
        final text = (msg['text'] as String?) ?? '';
        final lockedLen = ((msg['locked_len'] as num?) ?? 0).toInt().clamp(0, text.length);
        if (text.isNotEmpty) {
          _writeActiveSpan(text, commit: false, lockedLen: lockedLen);
        }

      case 'agent_result':
        final result = msg['result'];
        final text = (result is Map ? (result['text'] as String?) : null) ?? '';
        final pinyin = (msg['pinyin'] as String?)?.trim() ?? '';
        if (text.isNotEmpty) {
          _writeActiveSpan(text, commit: true, lockedLen: text.length);
          if (pinyin.isNotEmpty) _pinyinParts.add(pinyin);
          onRecognized?.call();
        } else if (_activeLen > 0) {
          _writeActiveSpan('', commit: false, lockedLen: 0);
        }

      case 'flush_done':
        _finalizeAfterFlush();

      case 'error':
        final errText = (msg['message'] as String?)?.trim() ?? '语音识别失败';
        onMessage?.call(VoiceMessage(errText));
        if (_stopping) _teardown(restoreDraft: false);
    }
  }

  void _finalizeAfterFlush({Duration? overrideElapsed, List<double>? overrideSamples}) {
    final shouldSend = _pendingDirectSend && onDirectSend != null;
    final transcript = input.text.trim();
    final elapsed = overrideElapsed ?? (_recordStart == null ? Duration.zero : DateTime.now().difference(_recordStart!));
    final samples = overrideSamples ?? List<double>.of(_waveSamples);
    final pinyin = _pinyinParts.join(' ').trim();

    _teardown(restoreDraft: false);

    if (shouldSend && transcript.isNotEmpty) {
      final wireText = HushVoiceMessage.format(
        transcript: transcript,
        duration: elapsed,
        waveSamples: samples,
        pinyin: pinyin,
      );
      if (wireText.isNotEmpty) {
        onDirectSend!(wireText);
      }
    }
  }

  void _writeActiveSpan(String newText, {required bool commit, required int lockedLen}) {
    final cur = input.text;
    final start = _anchorStart.clamp(0, cur.length);
    final end = (start + _activeLen).clamp(start, cur.length);
    final next = cur.replaceRange(start, end, newText);
    final nextCaret = start + newText.length;

    if (commit) {
      _setDraftText(next, caret: nextCaret, provisionalStart: 0, provisionalEnd: 0);
      _anchorStart = nextCaret;
      _activeLen = 0;
    } else {
      final pStart = start + lockedLen.clamp(0, newText.length);
      final pEnd = nextCaret;
      _setDraftText(next, caret: nextCaret, provisionalStart: pStart, provisionalEnd: pEnd);
      _anchorStart = start;
      _activeLen = newText.length;
    }
  }

  void _setDraftText(
    String text, {
    required int caret,
    required int provisionalStart,
    required int provisionalEnd,
  }) {
    final mentions = input;
    if (mentions is MentionTextController) {
      mentions.provisional = TextRange.empty;
    }
    input.value = TextEditingValue(
      text: text,
      selection: TextSelection.collapsed(offset: caret.clamp(0, text.length)),
    );
    if (mentions is MentionTextController && provisionalEnd > provisionalStart) {
      mentions.provisional = TextRange(
        start: provisionalStart.clamp(0, text.length),
        end: provisionalEnd.clamp(0, text.length),
      );
    }
  }

  void _clearProvisional() {
    final mentions = input;
    if (mentions is MentionTextController) {
      mentions.provisional = TextRange.empty;
    }
  }

  Future<void> _stopMicOnly() async {
    await _audio.stop();
    await _frameSub?.cancel();
    _frameSub = null;
    await _errSub?.cancel();
    _errSub = null;
    level.value = 0;
  }

  void _teardown({required bool restoreDraft}) {
    _generation++;
    _connecting = false;
    _stopping = false;
    _pendingRelease = false;
    _pendingDirectSend = false;
    _pendingLock = false;
    _useRemoteTunnel = false;
    _activeRemote = null;
    _pcmBuffer.clear();
    _commitQueue.clear();
    _uttSeq = 0;
    _uttVoiceMs = 0;
    _uttSilenceMs = 0;
    _lastDraftBytes = 0;
    _rpcInFlight = false;
    _flushPending = false;
    _closeTimer?.cancel();
    _closeTimer = null;

    final ws = _ws;
    _ws = null;
    unawaited(_wsSub?.cancel());
    _wsSub = null;
    unawaited(_frameSub?.cancel());
    _frameSub = null;
    unawaited(_errSub?.cancel());
    _errSub = null;
    unawaited(restoreDraft ? _audio.cancel() : _audio.stop());
    unawaited(ws?.close());

    _clearProvisional();
    if (restoreDraft) {
      _setDraftText(_baseSnapshot, caret: _baseSnapshot.length, provisionalStart: 0, provisionalEnd: 0);
    }
    _resetIdle();
  }

  void _resetIdle() {
    _connecting = false;
    _stopping = false;
    _lockedHandsFree = false;
    _gestureZone = defaultZone;
    _phase = HushPhase.idle;
    _activeLen = 0;
    _recordStart = null;
    _waveSamples.clear();
    _pinyinParts.clear();
    level.value = 0;
    _notify();
  }

  bool _isGen(int gen) => !_disposed && _generation == gen;

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused || state == AppLifecycleState.hidden) {
      if (active || _connecting) {
        unawaited(cancel());
      }
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _closeTimer?.cancel();
    _teardown(restoreDraft: false);
    if (_ownsAudio && _audio is MethodChannelHushAudioSource) {
      unawaited(_audio.dispose());
    }
    if (_observing) WidgetsBinding.instance.removeObserver(this);
    level.dispose();
    super.dispose();
  }
}
