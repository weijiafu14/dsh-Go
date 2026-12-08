import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:dsh_app/state/hush_settings.dart';
import 'package:dsh_app/ui/chat/mention/mention_text_controller.dart';
import 'package:dsh_app/ui/chat/voice/hush_voice_controller.dart';
import 'package:dsh_app/ui/chat/voice/hush_voice_message.dart';
import 'package:dsh_app/ui/chat/voice/hush_widgets.dart';
import 'package:dsh_app/ui/chat/voice/voice_bridge.dart';
import 'package:dsh_app/ui/shell/drawer_drag.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:dsh_remote/dsh_remote.dart' show harnessRemoteAllowlist;
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/composer_fakes.dart';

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

  test('encodeWave normalizes quiet whisper peaks visibly', () {
    final wave = HushVoiceMessage.encodeWave(const [0.0, 0.01, 0.04, 0.08, 0.02, 0.0]);
    final levels = HushVoiceMessage.decodeWave(wave);
    expect(levels.length, 24);
    expect(levels.reduce((a, b) => a > b ? a : b), greaterThan(0.8));
    expect(levels.first, lessThan(0.1));
  });

  testWidgets('holding HushTriggerKey and sliding left cancels without opening outer drawers', (tester) async {
    final input = MentionTextController(text: '原始');
    final audio = _FakeAudioSource();
    final socket = _FakeSocket();
    var quickPanelStarted = false;
    var drawerStarted = false;

    final controller = HushVoiceController(
      input: input,
      settings: () => const HushSettings(
        enabled: true,
        autoSendOnRelease: true,
        endpoints: ['ws://127.0.0.1:8765/ws/stream'],
        loaded: true,
      ),
      sessionId: () => 'sess-drawer',
      onDirectSend: (_) {},
      audio: audio,
      connect: (url, token) async => socket,
      observeLifecycle: false,
    );

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: RawGestureDetector(
            gestures: {
              DrawerDragRecognizer: GestureRecognizerFactoryWithHandlers<DrawerDragRecognizer>(
                () => DrawerDragRecognizer(
                  isOpen: () => false,
                  onStart: () => drawerStarted = true,
                  onDelta: (_) {},
                  onEnd: (_) {},
                ),
                (_) {},
              ),
              QuickPanelDragRecognizer: GestureRecognizerFactoryWithHandlers<QuickPanelDragRecognizer>(
                () => QuickPanelDragRecognizer(
                  isOpen: () => false,
                  onStart: () => quickPanelStarted = true,
                  onDelta: (_) {},
                  onEnd: (_) {},
                ),
                (_) {},
              ),
            },
            child: Center(
              child: HushTriggerKey(hush: controller, hasDraft: true),
            ),
          ),
        ),
      ),
    );

    final center = tester.getCenter(find.byType(HushTriggerKey));
    final gesture = await tester.startGesture(center);
    await tester.pump(const Duration(milliseconds: 50));
    expect(controller.phase, HushPhase.recording);

    // Move left in small realistic steps past both QuickPanel slop (18px) and cancel threshold (-54px).
    for (var i = 0; i < 10; i++) {
      await gesture.moveBy(const Offset(-8, 0));
      await tester.pump(const Duration(milliseconds: 16));
    }

    expect(quickPanelStarted, isFalse);
    expect(drawerStarted, isFalse);
    expect(controller.gestureZone, HushGestureZone.cancel);

    await gesture.up();
    await tester.pump();
    expect(controller.phase, HushPhase.idle);
    expect(audio.cancelled, isTrue);

    controller.dispose();
    input.dispose();
    await audio.close();
  });

  test('harnessRemoteAllowlist allows official speech/* endpoints over DSH Remote tunnel', () {
    expect(harnessRemoteAllowlist, contains('speech/catalog'));
    expect(harnessRemoteAllowlist, contains('speech/transcribe'));
  });

  test('unified DSH Remote tunnel transcribes via speech/transcribe without any separate WS endpoint', () async {
    final input = MentionTextController();
    final audio = _FakeAudioSource();
    final sentMessages = <String>[];
    var wsConnectCalled = false;
    final carrier = FakeRpcCarrier({
      'speech/transcribe': (_) => {
        'text': '出门5G也能直接气声发消息',
        'audioSeconds': 1.2,
        'inferenceSeconds': 0.2,
      },
    });
    final client = DshClient.withCarrier(carrier);

    final controller = HushVoiceController(
      input: input,
      settings: () => const HushSettings(
        enabled: true,
        whisperMode: true,
        autoSendOnRelease: true,
        endpoints: [],
        loaded: true,
      ),
      sessionId: () => 'sess-remote-5g',
      client: () => client,
      onDirectSend: sentMessages.add,
      audio: audio,
      connect: (url, token) async {
        wsConnectCalled = true;
        throw StateError('Should not open secondary WS when DSH Remote speech is available');
      },
      observeLifecycle: false,
    );

    expect(controller.available, isTrue);
    await controller.beginHold();
    expect(controller.phase, HushPhase.recording);
    expect(wsConnectCalled, isFalse);

    // Emit >= 3200 bytes of PCM16 (2 frames x 2048 bytes = 4096 bytes)
    audio.emitFrame(0.45);
    audio.emitFrame(0.80);
    await Future<void>.delayed(Duration.zero);

    await controller.finishHold(directSend: true);
    await Future<void>.delayed(const Duration(milliseconds: 20));

    expect(controller.phase, HushPhase.idle);
    expect(wsConnectCalled, isFalse);
    final req = carrier.argsOf('speech/transcribe').single['request'] as Map<String, Object?>;
    expect(req['providerId'], 'hush-whisper');
    final wavBytes = base64Decode(req['audioBase64'] as String);
    expect(ascii.decode(wavBytes.sublist(0, 4)), 'RIFF');
    expect(ascii.decode(wavBytes.sublist(8, 12)), 'WAVE');
    expect(wavBytes.length, 44 + 4096);

    expect(sentMessages, hasLength(1));
    final parsed = HushVoiceMessage.parse(sentMessages.single);
    expect(parsed, isNotNull);
    expect(parsed!.transcript, '出门5G也能直接气声发消息');

    controller.dispose();
    input.dispose();
    await audio.close();
  });
}
