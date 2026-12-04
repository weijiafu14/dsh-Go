import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../../feel/feel.dart';
import '../../../state/hush_settings.dart';
import '../../../voice/voice_platform_events.dart';
import '../mention/mention_text_controller.dart';
import 'voice_bridge.dart';
import 'voice_controller.dart';

enum HushPhase { idle, recording, refining }

enum HushVoiceMode { dictate, edit }

enum HushGestureZone { dictate, edit, cancel }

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

/// Mobile controller mirroring `hush-input/client.js` streaming dictation, live
/// shift/slide-to-edit, hands-free lock, undo snapshot, and offline fallback.
class HushVoiceController extends ChangeNotifier with WidgetsBindingObserver {
  HushVoiceController({
    required this.input,
    required this.settings,
    required this.sessionId,
    this.fallbackVoice,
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
    input.addListener(_onInputChanged);
  }

  final TextEditingController input;
  final HushSettings Function() settings;
  final String? Function() sessionId;
  final VoiceInputController? fallbackVoice;
  final HushAudioSource _audio;
  final bool _ownsAudio;
  final HushSocketConnector _connect;
  final bool _observing;

  void Function(VoiceMessage message)? onMessage;
  final VoidCallback? onRecognized;

  final ValueNotifier<double> level = ValueNotifier<double>(0);

  HushPhase _phase = HushPhase.idle;
  HushVoiceMode _voiceMode = HushVoiceMode.dictate;
  HushGestureZone _gestureZone = HushGestureZone.dictate;
  bool _lockedHandsFree = false;
  bool _editInFlight = false;
  String _editPreview = '';
  String? _undoDraft;
  String? _lastSummary;
  Timer? _undoTimer;
  Timer? _closeTimer;

  bool _disposed = false;
  bool _internalWrite = false;
  int _generation = 0;

  // Per-hold state
  HushSocket? _ws;
  StreamSubscription<dynamic>? _wsSub;
  StreamSubscription<HushAudioFrame>? _frameSub;
  StreamSubscription<int>? _errSub;
  String _baseSnapshot = '';
  int _anchorStart = 0;
  int _activeLen = 0;
  String _editTargetSnapshot = '';
  bool _stopping = false;
  bool _pendingRelease = false;
  bool _pendingLock = false;
  bool _pendingEdit = false;
  bool _connecting = false;

  HushPhase get phase => _phase;
  HushVoiceMode get voiceMode => _voiceMode;
  HushGestureZone get gestureZone => _gestureZone;
  bool get lockedHandsFree => _lockedHandsFree;
  bool get editInFlight => _editInFlight;
  String get editPreview => _editPreview;
  String? get undoDraft => _undoDraft;
  String? get lastSummary => _lastSummary;
  bool get active => _phase != HushPhase.idle;
  bool get available => settings().usable;
  bool get whisperMode => settings().whisperMode;

  void _onInputChanged() {
    if (_internalWrite) return;
    // Manual user typing clears stale Undo chip so undo never clobbers fresh edits.
    if (_undoDraft != null && !active) {
      clearUndo();
    }
  }

  void clearUndo() {
    _undoTimer?.cancel();
    _undoTimer = null;
    if (_undoDraft != null || _lastSummary != null) {
      _undoDraft = null;
      _lastSummary = null;
      _notify();
    }
  }

  void undoLastEdit() {
    final prev = _undoDraft;
    if (prev == null) return;
    clearUndo();
    _setDraftText(prev, caret: prev.length, provisionalStart: 0, provisionalEnd: 0);
    Feel.tick();
  }

  void setGestureZone(HushGestureZone zone) {
    if (_gestureZone == zone) return;
    _gestureZone = zone;
    _notify();
  }

  /// Begin a push-to-talk hold (also the entry point before a quick-tap promotes to hands-free lock).
  Future<void> beginHold({HushVoiceMode initialMode = HushVoiceMode.dictate}) async {
    if (_disposed || active || _connecting) return;
    final cfg = settings();
    if (!cfg.usable) {
      unawaited(fallbackVoice?.start());
      return;
    }

    final existing = input.text;
    final mode = initialMode == HushVoiceMode.edit && existing.trim().isNotEmpty
        ? HushVoiceMode.edit
        : HushVoiceMode.dictate;

    final gen = ++_generation;
    _connecting = true;
    _stopping = false;
    _pendingRelease = false;
    _pendingLock = false;
    _pendingEdit = false;
    _lockedHandsFree = false;
    _editInFlight = false;
    _editPreview = '';
    _voiceMode = mode;
    _gestureZone = mode == HushVoiceMode.edit ? HushGestureZone.edit : HushGestureZone.dictate;
    _phase = HushPhase.recording;
    _baseSnapshot = existing;
    final sel = input.selection;
    _anchorStart = sel.isValid && sel.start >= 0 ? sel.start.clamp(0, existing.length) : existing.length;
    _activeLen = 0;
    _editTargetSnapshot = existing;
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

    // 2. Connect to first reachable Mac hush-input endpoint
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
        _teardown(restoreDraft: false);
      },
    );

    // 3. Send initial session & DSP config (matching hush-input/client.js protocol)
    final effectiveMode = _pendingEdit && existing.trim().isNotEmpty ? HushVoiceMode.edit : _voiceMode;
    _voiceMode = effectiveMode;
    ws.sendText(
      jsonEncode({
        'type': 'config',
        'session_id': sessionId() ?? '',
        'dsp_mode': cfg.dspMode,
        'mode': effectiveMode == HushVoiceMode.edit ? 'edit' : 'dictate',
        'edit_target_draft': existing,
        'confirmed_text': existing.length > 500 ? existing.substring(existing.length - 500) : existing,
        'silence_sec': 0.90,
        'first_draft_sec': 0.90,
      }),
    );

    // 4. Start native iOS measurement-mode 6x tanh streaming capture
    _frameSub = _audio.frames.listen((frame) {
      if (!_isGen(gen) || _stopping) return;
      level.value = frame.level;
      _ws?.sendBytes(frame.bytes);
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
      _pendingRelease = false;
      await finishHold();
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
      _gestureZone = HushGestureZone.dictate;
      Feel.tick();
      _notify();
    }
  }

  /// Enter Agentic Edit Mode (slide up into Indigo zone OR hold left-hand ✦ button).
  void enterEditMode() {
    if (!active || _stopping || _editInFlight || _voiceMode == HushVoiceMode.edit) return;
    final cleanDraft = _cleanDraftText();
    if (cleanDraft.trim().isEmpty) {
      onMessage?.call(const VoiceMessage('输入框为空，先轻声说几句再改稿'));
      return;
    }
    if (_connecting) {
      _pendingEdit = true;
      _voiceMode = HushVoiceMode.edit;
      _gestureZone = HushGestureZone.edit;
      Feel.tick();
      _notify();
      return;
    }

    // Clear any tentative uncommitted dictation span before capturing edit target
    if (_activeLen > 0) {
      _writeActiveSpan('', commit: false, lockedLen: 0);
    }
    _clearProvisional();
    _voiceMode = HushVoiceMode.edit;
    _gestureZone = HushGestureZone.edit;
    _editTargetSnapshot = _cleanDraftText();
    _editPreview = '';
    Feel.tick();
    _notify();

    _ws?.sendText(
      jsonEncode({
        'type': 'switch_mode',
        'mode': 'edit',
        'current_draft': _editTargetSnapshot,
      }),
    );
  }

  /// Apply the spoken edit instruction in-place and seamlessly resume dictation
  /// (slide thumb back down to bottom OR release left-hand ✦ button while still dictating).
  void commitEditAndContinue() {
    if (!active || _stopping || _voiceMode != HushVoiceMode.edit || _editInFlight) return;
    final target = input.text.isNotEmpty ? input.text : _editTargetSnapshot;
    _editInFlight = true;
    _gestureZone = HushGestureZone.dictate;
    Feel.tick();
    _notify();

    if (_ws != null) {
      _ws!.sendText(jsonEncode({'type': 'commit_edit', 'current_draft': target}));
    } else {
      _editInFlight = false;
      _voiceMode = HushVoiceMode.dictate;
      _notify();
    }
  }

  /// Finalize current dictation or edit and return to idle.
  Future<void> finishHold() async {
    if (!active || _stopping) return;
    if (_connecting) {
      _pendingRelease = true;
      return;
    }
    _stopping = true;
    _lockedHandsFree = false;
    await _stopMicOnly();
    _clearProvisional();

    final waitingEdit = _voiceMode == HushVoiceMode.edit || _editInFlight;
    final target = waitingEdit ? (input.text.isNotEmpty ? input.text : _editTargetSnapshot) : null;
    _phase = HushPhase.refining;
    _notify();

    if (_ws != null) {
      _ws!.sendText(
        jsonEncode({
          'type': 'flush',
          if (target != null) 'current_draft': target,
        }),
      );
      _closeTimer?.cancel();
      _closeTimer = Timer(Duration(seconds: waitingEdit ? 35 : 8), () {
        if (!_disposed && active) _teardown(restoreDraft: false);
      });
    } else {
      _teardown(restoreDraft: false);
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
        if (msg['mode'] == 'edit') return;
        final text = (msg['text'] as String?) ?? '';
        final lockedLen = ((msg['locked_len'] as num?) ?? 0).toInt().clamp(0, text.length);
        if (text.isNotEmpty) {
          _writeActiveSpan(text, commit: false, lockedLen: lockedLen);
        }

      case 'agent_start':
        if (msg['mode'] == 'edit') {
          _editInFlight = true;
          _editPreview = (msg['draft'] as String?) ?? '';
          _clearProvisional();
          _notify();
        }

      case 'agent_result':
        final result = msg['result'];
        final text = (result is Map ? (result['text'] as String?) : null) ?? '';
        if (text.isNotEmpty && _voiceMode != HushVoiceMode.edit && !_editInFlight) {
          _writeActiveSpan(text, commit: true, lockedLen: text.length);
          onRecognized?.call();
        } else if (_activeLen > 0) {
          _writeActiveSpan('', commit: false, lockedLen: 0);
        }

      case 'edit_result':
        final prevDraft = input.text;
        final nextDraft = (msg['text'] as String?) ?? prevDraft;
        final changed = msg['changed'] == true && nextDraft != prevDraft;
        final summary = (msg['summary'] as String?)?.trim();
        _editInFlight = false;
        _editPreview = '';
        if (changed) {
          _saveUndo(prevDraft, summary: summary ?? '已按上下文改稿');
          _setDraftText(nextDraft, caret: nextDraft.length, provisionalStart: 0, provisionalEnd: 0);
          _anchorStart = nextDraft.length;
          _activeLen = 0;
          _editTargetSnapshot = nextDraft;
          Feel.tick();
          onRecognized?.call();
        } else if (summary != null && summary.isNotEmpty) {
          onMessage?.call(VoiceMessage(summary));
        }
        _notify();

      case 'mode_switched':
        final modeStr = msg['mode'] as String?;
        if (modeStr == 'edit') {
          _voiceMode = HushVoiceMode.edit;
        } else {
          _voiceMode = HushVoiceMode.dictate;
          _editInFlight = false;
          _editPreview = '';
        }
        _notify();

      case 'flush_done':
        _teardown(restoreDraft: false);

      case 'error':
        final errText = (msg['message'] as String?)?.trim() ?? '语音识别失败';
        onMessage?.call(VoiceMessage(errText));
        if (_stopping) _teardown(restoreDraft: false);
    }
  }

  String _cleanDraftText() {
    final text = input.text;
    if (_activeLen > 0 && _anchorStart >= 0 && _anchorStart + _activeLen <= text.length) {
      return text.substring(0, _anchorStart) + text.substring(_anchorStart + _activeLen);
    }
    return text;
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
    _internalWrite = true;
    try {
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
    } finally {
      _internalWrite = false;
    }
  }

  void _clearProvisional() {
    final mentions = input;
    if (mentions is MentionTextController) {
      mentions.provisional = TextRange.empty;
    }
  }

  void _saveUndo(String previousDraft, {required String summary}) {
    _undoTimer?.cancel();
    _undoDraft = previousDraft;
    _lastSummary = summary;
    _undoTimer = Timer(const Duration(seconds: 7), clearUndo);
  }

  Future<void> _stopMicOnly() async {
    await _frameSub?.cancel();
    _frameSub = null;
    await _errSub?.cancel();
    _errSub = null;
    level.value = 0;
    await _audio.stop();
  }

  void _teardown({required bool restoreDraft}) {
    _generation++;
    _connecting = false;
    _stopping = false;
    _pendingRelease = false;
    _pendingLock = false;
    _pendingEdit = false;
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
    _editInFlight = false;
    _editPreview = '';
    _voiceMode = HushVoiceMode.dictate;
    _gestureZone = HushGestureZone.dictate;
    _phase = HushPhase.idle;
    _activeLen = 0;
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
    input.removeListener(_onInputChanged);
    _undoTimer?.cancel();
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
