import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:dsh_app/state/hush_settings.dart';
import 'package:dsh_app/ui/chat/mention/mention_text_controller.dart';
import 'package:dsh_app/ui/chat/voice/hush_voice_controller.dart';
import 'package:dsh_app/ui/chat/voice/hush_voice_message.dart';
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

  test('HushVoiceMessage format and parse round-trip strips markers cleanly', () {
    final wire = HushVoiceMessage.format(
      transcript: '感觉挺忙的',
      duration: const Duration(milliseconds: 2400),
      waveSamples: const [0.1, 0.5, 0.9, 0.3],
      pinyin: 'gan jue ting mang de',
    );
    expect(wire, contains('[hush-voice dur=2.4s wave='));
    expect(wire, contains('<hush-note>'));
    expect(wire, contains('gan jue ting mang de'));

    final parsed = HushVoiceMessage.parse(wire);
    expect(parsed, isNotNull);
    expect(parsed!.transcript, '感觉挺忙的');
    expect(parsed.durationSec, closeTo(2.4, 0.01));
    expect(parsed.waveLevels.length, 24);
    expect(parsed.formattedDuration, '2.4"');
  });

  test('default hold -> release direct-sends waveform + transcript + pinyin', () async {
    final input = MentionTextController();
    final audio = _FakeAudioSource();
    final socket = _FakeSocket();
    final sentMessages = <String>[];

    final controller = HushVoiceController(
      input: input,
      settings: () => const HushSettings(
        enabled: true,
        whisperMode: true,
        autoSendOnRelease: true,
        endpoints: ['ws://192.168.1.86:8765/ws/stream'],
        token: 'secret-token',
        loaded: true,
      ),
      sessionId: () => 'sess-123',
      onDirectSend: sentMessages.add,
      audio: audio,
      connect: (url, token) async => socket,
      observeLifecycle: false,
    );

    await controller.beginHold();
    expect(controller.phase, HushPhase.recording);
    expect(controller.gestureZone, HushGestureZone.send);
    expect(audio.started, isTrue);
    expect(audio.lastGain, 6.0);
    expect(socket.sentJson.first['type'], 'config');
    expect(socket.sentJson.first['first_draft_sec'], 0.55);

    audio.emitFrame(0.65);
    audio.emitFrame(0.85);
    await Future<void>.delayed(Duration.zero);
    expect(socket.sentByteFrames, 2);

    socket.receive({'type': 'draft', 'mode': 'dictate', 'text': '感觉挺忙的', 'locked_len': 2});
    await Future<void>.delayed(Duration.zero);
    expect(input.text, '感觉挺忙的');
    expect(input.provisional, const TextRange(start: 2, end: 5));

    socket.receive({
      'type': 'agent_result',
      'result': {'action': 'append', 'text': '感觉挺忙的'},
      'pinyin': 'gan jue ting mang de',
    });
    await Future<void>.delayed(Duration.zero);
    expect(input.text, '感觉挺忙的');
    expect(input.provisional, TextRange.empty);

    // Release -> flush -> flush_done -> invokes onDirectSend with structured HushVoiceMessage
    await controller.finishHold(directSend: true);
    expect(controller.phase, HushPhase.refining);
    expect(socket.sentJson.last['type'], 'flush');

    socket.receive({'type': 'flush_done'});
    await Future<void>.delayed(Duration.zero);
    expect(controller.phase, HushPhase.idle);
    expect(sentMessages.length, 1);

    final parsed = HushVoiceMessage.parse(sentMessages.single);
    expect(parsed, isNotNull);
    expect(parsed!.transcript, '感觉挺忙的');
    expect(sentMessages.single, contains('gan jue ting mang de'));

    controller.dispose();
    input.dispose();
    await audio.close();
  });

  test('slide-up release keeps clean transcript in input without sending', () async {
    final input = MentionTextController();
    final audio = _FakeAudioSource();
    final socket = _FakeSocket();
    final sentMessages = <String>[];

    final controller = HushVoiceController(
      input: input,
      settings: () => const HushSettings(
        enabled: true,
        autoSendOnRelease: true,
        endpoints: ['ws://127.0.0.1:8765/ws/stream'],
        loaded: true,
      ),
      sessionId: () => 'sess-2',
      onDirectSend: sentMessages.add,
      audio: audio,
      connect: (url, token) async => socket,
      observeLifecycle: false,
    );

    await controller.beginHold();
    socket.receive({
      'type': 'agent_result',
      'result': {'action': 'append', 'text': '先落框改一下'},
      'pinyin': 'xian luo kuang gai yi xia',
    });
    await Future<void>.delayed(Duration.zero);

    await controller.finishHold(directSend: false);
    socket.receive({'type': 'flush_done'});
    await Future<void>.delayed(Duration.zero);

    expect(controller.phase, HushPhase.idle);
    expect(input.text, '先落框改一下');
    expect(sentMessages, isEmpty);

    controller.dispose();
    input.dispose();
    await audio.close();
  });

  test('cancel restores draft snapshot prior to hold without sending', () async {
    final input = MentionTextController(text: '原始草稿');
    final audio = _FakeAudioSource();
    final socket = _FakeSocket();
    final sentMessages = <String>[];

    final controller = HushVoiceController(
      input: input,
      settings: () => const HushSettings(
        enabled: true,
        autoSendOnRelease: true,
        endpoints: ['ws://127.0.0.1:8765/ws/stream'],
        loaded: true,
      ),
      sessionId: () => 'sess-1',
      onDirectSend: sentMessages.add,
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
    expect(sentMessages, isEmpty);

    controller.dispose();
    input.dispose();
    await audio.close();
  });
}
