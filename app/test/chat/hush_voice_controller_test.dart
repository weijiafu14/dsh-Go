import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:dsh_app/state/hush_settings.dart';
import 'package:dsh_app/ui/chat/mention/mention_text_controller.dart';
import 'package:dsh_app/ui/chat/voice/hush_voice_controller.dart';
import 'package:dsh_app/ui/chat/voice/voice_bridge.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

class _FakeAudioSource implements HushAudioSource {
  final _frames = StreamController<HushAudioFrame>.broadcast();
  final _errors = StreamController<int>.broadcast();
  bool started = false;
  bool cancelled = false;
  double? lastGain;

  @override
  Stream<HushAudioFrame> get frames => _frames.stream;

  @override
  Stream<int> get errors => _errors.stream;

  @override
  Future<VoicePermission> requestPermission() async => VoicePermission.granted;

  @override
  Future<void> start({required double preampGain, int maxSeconds = 300}) async {
    started = true;
    lastGain = preampGain;
  }

  @override
  Future<void> stop() async {
    started = false;
  }

  @override
  Future<void> cancel() async {
    started = false;
    cancelled = true;
  }

  void emitFrame(double level) {
    _frames.add(HushAudioFrame(bytes: Uint8List(2048), level: level));
  }

  Future<void> close() async {
    await _frames.close();
    await _errors.close();
  }
}

class _FakeSocket implements HushSocket {
  final _incoming = StreamController<dynamic>.broadcast();
  final List<Map<String, dynamic>> sentJson = [];
  int sentByteFrames = 0;
  bool closed = false;

  @override
  Stream<dynamic> get stream => _incoming.stream;

  @override
  void sendText(String text) {
    sentJson.add(jsonDecode(text) as Map<String, dynamic>);
  }

  @override
  void sendBytes(Uint8List bytes) {
    sentByteFrames++;
  }

  void receive(Map<String, dynamic> msg) {
    _incoming.add(jsonEncode(msg));
  }

  @override
  Future<void> close() async {
    closed = true;
    await _incoming.close();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('dictate streaming -> slide up edit -> slide back commit & continue -> undo', () async {
    final input = MentionTextController();
    final audio = _FakeAudioSource();
    final socket = _FakeSocket();

    final controller = HushVoiceController(
      input: input,
      settings: () => const HushSettings(
        enabled: true,
        whisperMode: true,
        endpoints: ['ws://192.168.1.86:8765/ws/stream'],
        token: 'secret-token',
        loaded: true,
      ),
      sessionId: () => 'sess-123',
      audio: audio,
      connect: (url, token) async => socket,
      observeLifecycle: false,
    );

    await controller.beginHold();
    expect(controller.phase, HushPhase.recording);
    expect(audio.started, isTrue);
    expect(audio.lastGain, 6.0);
    expect(socket.sentJson.first['type'], 'config');
    expect(socket.sentJson.first['session_id'], 'sess-123');

    // Emit audio frame and check streaming draft provisional range
    audio.emitFrame(0.65);
    await Future<void>.delayed(Duration.zero);
    expect(socket.sentByteFrames, 1);

    socket.receive({'type': 'draft', 'mode': 'dictate', 'text': '把超时改成1秒', 'locked_len': 4});
    await Future<void>.delayed(Duration.zero);
    expect(input.text, '把超时改成1秒');
    expect(input.provisional, const TextRange(start: 4, end: 7));

    // Commit dictation utterance
    socket.receive({
      'type': 'agent_result',
      'result': {'action': 'append', 'text': '把超时改成1秒'},
    });
    await Future<void>.delayed(Duration.zero);
    expect(input.text, '把超时改成1秒');
    expect(input.provisional, TextRange.empty);

    // Slide up into Agentic Edit Mode (mirrors holding Shift)
    controller.enterEditMode();
    expect(controller.voiceMode, HushVoiceMode.edit);
    expect(socket.sentJson.last['type'], 'switch_mode');
    expect(socket.sentJson.last['current_draft'], '把超时改成1秒');

    // Slide back down to commit edit & continue dictation (mirrors releasing Shift)
    controller.commitEditAndContinue();
    expect(controller.editInFlight, isTrue);
    expect(socket.sentJson.last['type'], 'commit_edit');

    socket.receive({
      'type': 'edit_result',
      'changed': true,
      'text': '把超时改成11秒',
      'summary': '已将 1 秒修改为 11 秒',
    });
    socket.receive({'type': 'mode_switched', 'mode': 'dictate'});
    await Future<void>.delayed(Duration.zero);

    expect(input.text, '把超时改成11秒');
    expect(controller.voiceMode, HushVoiceMode.dictate);
    expect(controller.editInFlight, isFalse);
    expect(controller.undoDraft, '把超时改成1秒');

    // Release hold -> flush -> flush_done
    await controller.finishHold();
    expect(controller.phase, HushPhase.refining);
    expect(socket.sentJson.last['type'], 'flush');

    socket.receive({'type': 'flush_done'});
    await Future<void>.delayed(Duration.zero);
    expect(controller.phase, HushPhase.idle);

    // One-tap Undo restores pre-edit draft
    controller.undoLastEdit();
    expect(input.text, '把超时改成1秒');
    expect(controller.undoDraft, isNull);

    controller.dispose();
    input.dispose();
    await audio.close();
  });

  test('cancel restores draft snapshot prior to hold', () async {
    final input = MentionTextController(text: '原始草稿');
    final audio = _FakeAudioSource();
    final socket = _FakeSocket();

    final controller = HushVoiceController(
      input: input,
      settings: () => const HushSettings(
        enabled: true,
        endpoints: ['ws://127.0.0.1:8765/ws/stream'],
        loaded: true,
      ),
      sessionId: () => 'sess-1',
      audio: audio,
      connect: (url, token) async => socket,
      observeLifecycle: false,
    );

    await controller.beginHold();
    socket.receive({'type': 'draft', 'mode': 'dictate', 'text': '说错的话', 'locked_len': 0});
    await Future<void>.delayed(Duration.zero);
    expect(input.text, '原始草稿说错的话');

    await controller.cancel();
    expect(controller.phase, HushPhase.idle);
    expect(input.text, '原始草稿');
    expect(audio.cancelled, isTrue);

    controller.dispose();
    input.dispose();
    await audio.close();
  });
}
