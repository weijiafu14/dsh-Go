import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:dsh_app/state/hush_settings.dart';
import 'package:dsh_app/ui/chat/mention/mention_text_controller.dart';
import 'package:dsh_app/ui/chat/voice/hush_voice_controller.dart';
import 'package:dsh_app/ui/chat/voice/hush_voice_message.dart';
import 'package:dsh_app/ui/chat/voice/hush_widgets.dart';
import 'package:dsh_app/ui/chat/voice/voice_bridge.dart';
import 'package:dsh_app/ui/chat/voice/voice_controller.dart' show VoiceMessage;
import 'package:dsh_app/ui/shell/drawer_drag.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:dsh_remote/dsh_remote.dart' show harnessRemoteAllowlist;
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/composer_fakes.dart';

class _FakeAudioSource implements HushAudioSource {
  final _frames = StreamController<HushAudioFrame>.broadcast();
  final _errors = StreamController<int>.broadcast();
  VoicePermission permissionResult = VoicePermission.granted;
  bool started = false;
  bool cancelled = false;
  double? lastGain;

  @override
  Stream<HushAudioFrame> get frames => _frames.stream;

  @override
  Stream<int> get errors => _errors.stream;

  @override
  Future<VoicePermission> requestPermission() async => permissionResult;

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

  void emitPcm(Uint8List bytes, double level) {
    _frames.add(HushAudioFrame(bytes: bytes, level: level));
  }

  Future<void> close() async {
    await _frames.close();
    await _errors.close();
  }
}

class _AsyncRpcCarrier extends DshCarrier {
  _AsyncRpcCarrier(this.onCall);

  final Future<Object?> Function(String endpoint, Map<String, Object?> args) onCall;
  final calls = <(String, Map<String, Object?>)>[];

  @override
  String get kind => 'fake-async';

  @override
  DshTracer? get tracer => null;

  @override
  Future<RpcResult> call(String endpoint, Map<String, Object?> args, {Duration? timeout}) async {
    calls.add((endpoint, args));
    return RpcOk(await onCall(endpoint, args));
  }

  @override
  Future<DshMuxLink> openLink(MuxOptions options) => Future.error(const DshTransportException('no mux in tests'));

  @override
  Future<void> close() async {}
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

  test('unified DSH Remote tunnel streams live draft into input box while recording and auto-commits on pause', () async {
    final input = MentionTextController();
    final audio = _FakeAudioSource();
    final sentMessages = <String>[];
    var rpcCalls = 0;
    final carrier = FakeRpcCarrier({
      'speech/transcribe': (_) {
        rpcCalls++;
        final text = switch (rpcCalls) {
          1 => '正在说话实时预览',
          2 => '第一句话自动上屏。',
          3 => '第二句实时预览',
          _ => '第二句话完整定稿。',
        };
        return {'text': text, 'audioSeconds': 1.0, 'inferenceSeconds': 0.1};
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
      sessionId: () => 'sess-remote-live',
      client: () => client,
      onDirectSend: sentMessages.add,
      audio: audio,
      observeLifecycle: false,
    );

    await controller.beginHold();
    expect(controller.phase, HushPhase.recording);

    // 1. Speak ~0.85s (13 frames x 2048 bytes = 26624 bytes >= 24000 bytes) -> live draft appears WHILE STILL RECORDING!
    for (var i = 0; i < 13; i++) {
      audio.emitFrame(0.65);
    }
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(controller.phase, HushPhase.recording);
    expect(input.text, '正在说话实时预览');
    expect(sentMessages, isEmpty);

    // 2. Pause ~0.95s (15 quiet frames x 64ms = 960ms >= 850ms) -> sentence 1 auto-commits WHILE STILL RECORDING!
    for (var i = 0; i < 15; i++) {
      audio.emitFrame(0.01);
    }
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(controller.phase, HushPhase.recording);
    expect(input.text, '第一句话自动上屏。');

    // 3. Speak sentence 2 (~0.85s) -> streams live right after sentence 1!
    for (var i = 0; i < 13; i++) {
      audio.emitFrame(0.70);
    }
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(input.text, '第一句话自动上屏。第二句实时预览');

    // 4. Release finger -> commits sentence 2 cleanly and sends ONE complete Hush voice message!
    await controller.finishHold(directSend: true);
    await Future<void>.delayed(const Duration(milliseconds: 30));

    expect(controller.phase, HushPhase.idle);
    expect(sentMessages, hasLength(1));
    final parsed = HushVoiceMessage.parse(sentMessages.single);
    expect(parsed, isNotNull);
    expect(parsed!.transcript, '第一句话自动上屏。第二句话完整定稿。');

    controller.dispose();
    input.dispose();
    await audio.close();
  });

  test('in-flight live draft race on release: stale draft is dropped and final commit sends once cleanly', () async {
    final input = MentionTextController();
    final audio = _FakeAudioSource();
    final sentMessages = <String>[];
    final draftGate = Completer<Object?>();
    var callIdx = 0;
    final carrier = _AsyncRpcCarrier((endpoint, args) async {
      callIdx++;
      if (callIdx == 1) return draftGate.future;
      return {'text': '最终完整版内容', 'audioSeconds': 1.2, 'inferenceSeconds': 0.1};
    });
    final client = DshClient.withCarrier(carrier);

    final controller = HushVoiceController(
      input: input,
      settings: () => const HushSettings(enabled: true, whisperMode: true, autoSendOnRelease: true, loaded: true),
      sessionId: () => 'sess-race-release',
      client: () => client,
      onDirectSend: sentMessages.add,
      audio: audio,
      observeLifecycle: false,
    );

    await controller.beginHold();
    for (var i = 0; i < 13; i++) {
      audio.emitFrame(0.65);
    }
    await Future<void>.delayed(Duration.zero);
    expect(callIdx, 1);

    // Release finger BEFORE live draft RPC returns!
    await controller.finishHold(directSend: true);
    expect(controller.phase, HushPhase.refining);

    // Now stale draft resolves late -> MUST be ignored, followed by final commit!
    draftGate.complete({'text': '过时半截草稿', 'audioSeconds': 0.8, 'inferenceSeconds': 0.1});
    await Future<void>.delayed(const Duration(milliseconds: 30));

    expect(controller.phase, HushPhase.idle);
    expect(callIdx, 2);
    expect(sentMessages, hasLength(1));
    expect(HushVoiceMessage.parse(sentMessages.single)!.transcript, '最终完整版内容');

    controller.dispose();
    input.dispose();
    await audio.close();
  });

  test('in-flight live draft race on cancel: restores pre-hold draft and ignores late RPC', () async {
    final input = MentionTextController(text: '原有草稿');
    final audio = _FakeAudioSource();
    final sentMessages = <String>[];
    final draftGate = Completer<Object?>();
    final carrier = _AsyncRpcCarrier((_, _) => draftGate.future);
    final client = DshClient.withCarrier(carrier);

    final controller = HushVoiceController(
      input: input,
      settings: () => const HushSettings(enabled: true, whisperMode: true, autoSendOnRelease: true, loaded: true),
      sessionId: () => 'sess-race-cancel',
      client: () => client,
      onDirectSend: sentMessages.add,
      audio: audio,
      observeLifecycle: false,
    );

    await controller.beginHold();
    for (var i = 0; i < 13; i++) {
      audio.emitFrame(0.65);
    }
    await Future<void>.delayed(Duration.zero);

    await controller.cancel();
    expect(controller.phase, HushPhase.idle);
    expect(input.text, '原有草稿');

    // Late RPC resolves after cancel -> MUST NOT touch input or send!
    draftGate.complete({'text': '迟到脏字', 'audioSeconds': 0.8, 'inferenceSeconds': 0.1});
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(input.text, '原有草稿');
    expect(sentMessages, isEmpty);

    controller.dispose();
    input.dispose();
    await audio.close();
  });

  test('live draft error is non-fatal; commit RPC error recovers cleanly to idle for next hold', () async {
    final input = MentionTextController();
    final audio = _FakeAudioSource();
    final sentMessages = <String>[];
    final notices = <String>[];
    var callIdx = 0;
    final carrier = _AsyncRpcCarrier((_, _) async {
      callIdx++;
      if (callIdx == 1) throw const DshTransportException('transient draft timeout');
      if (callIdx == 2) return {'text': '草稿挂了定稿照常发', 'audioSeconds': 1.0, 'inferenceSeconds': 0.1};
      if (callIdx == 3) throw const DshTransportException('commit offline');
      return {'text': '恢复后下一次正常', 'audioSeconds': 1.0, 'inferenceSeconds': 0.1};
    });
    final client = DshClient.withCarrier(carrier);

    final controller = HushVoiceController(
      input: input,
      settings: () => const HushSettings(enabled: true, whisperMode: true, autoSendOnRelease: true, loaded: true),
      sessionId: () => 'sess-error-recovery',
      client: () => client,
      onDirectSend: sentMessages.add,
      onMessage: (m) => notices.add(m.text),
      audio: audio,
      observeLifecycle: false,
    );

    // 1. Live draft fails -> final commit on release STILL succeeds!
    await controller.beginHold();
    for (var i = 0; i < 13; i++) {
      audio.emitFrame(0.65);
    }
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(controller.phase, HushPhase.recording);
    await controller.finishHold(directSend: true);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(sentMessages, hasLength(1));
    expect(HushVoiceMessage.parse(sentMessages.single)!.transcript, '草稿挂了定稿照常发');

    // 2. Commit fails -> surfaces error toast and resets to idle (never permanently stuck)
    input.clear();
    await controller.beginHold();
    audio.emitFrame(0.5);
    audio.emitFrame(0.5);
    await Future<void>.delayed(Duration.zero);
    await controller.finishHold(directSend: true);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(controller.phase, HushPhase.idle);
    expect(notices.last, contains('识别失败'));

    // 3. Subsequent hold works cleanly after recovery
    await controller.beginHold();
    audio.emitFrame(0.5);
    audio.emitFrame(0.5);
    await Future<void>.delayed(Duration.zero);
    await controller.finishHold(directSend: true);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(controller.phase, HushPhase.idle);
    expect(sentMessages, hasLength(2));
    expect(HushVoiceMessage.parse(sentMessages.last)!.transcript, '恢复后下一次正常');

    controller.dispose();
    input.dispose();
    await audio.close();
  });

  test('boundaries: ultra-quiet whisper, 2s leading silence trim, 13s continuous hard-cap quiet-cut, hands-free keepInInput, lifecycle pause cancel, mic denied', () async {
    final input = MentionTextController(text: '底稿');
    final audio = _FakeAudioSource();
    final sentMessages = <String>[];
    final notices = <VoiceMessage>[];
    final wavSizes = <int>[];
    var callIdx = 0;
    final carrier = FakeRpcCarrier({
      'speech/transcribe': (args) {
        final req = args['request'] as Map<String, Object?>;
        wavSizes.add(base64Decode(req['audioBase64'] as String).length);
        callIdx++;
        return {'text': '段$callIdx', 'audioSeconds': 1.0, 'inferenceSeconds': 0.1};
      },
    });
    final client = DshClient.withCarrier(carrier);

    final controller = HushVoiceController(
      input: input,
      settings: () => const HushSettings(enabled: true, whisperMode: true, autoSendOnRelease: true, loaded: true),
      sessionId: () => 'sess-boundaries',
      client: () => client,
      onDirectSend: sentMessages.add,
      onMessage: notices.add,
      audio: audio,
      observeLifecycle: false,
    );

    // 1. Mic permission blocked -> surfaces openSettings toast and stays idle
    audio.permissionResult = VoicePermission.blocked;
    await controller.beginHold();
    expect(controller.phase, HushPhase.idle);
    expect(notices.last.openSettings, isTrue);
    audio.permissionResult = VoicePermission.granted;

    // 2. Real -43 dB quiet whisper (VoiceChannel.swift level ~0.025) MUST trigger live streaming draft while recording!
    input.clear();
    await controller.beginHold();
    for (var i = 0; i < 13; i++) {
      audio.emitFrame(0.025);
    }
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(callIdx, 1);
    expect(input.text, '段1');
    await controller.finishHold(directSend: true);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(sentMessages, hasLength(1));

    // 2b. Ultra-faint whisper below live threshold (level 0.005) -> release STILL transcribes cleanly!
    input.clear();
    final callsBeforeFaint = callIdx;
    await controller.beginHold();
    for (var i = 0; i < 6; i++) {
      audio.emitFrame(0.005);
    }
    await Future<void>.delayed(const Duration(milliseconds: 10));
    expect(callIdx, callsBeforeFaint);
    await controller.finishHold(directSend: true);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(callIdx, callsBeforeFaint + 1);
    expect(sentMessages, hasLength(2));

    // 3. 2s leading silence before speaking -> trimmed to ~320ms pre-roll before first live draft
    input.clear();
    wavSizes.clear();
    await controller.beginHold();
    for (var i = 0; i < 32; i++) {
      audio.emitFrame(0.005); // ~2.0s silence
    }
    for (var i = 0; i < 8; i++) {
      audio.emitFrame(0.60); // ~0.51s speech -> triggers first draft with trimmed pre-roll
    }
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(wavSizes, isNotEmpty);
    expect(wavSizes.first, lessThan(44 + 40000)); // nowhere near 2.5s (80000 bytes)!
    await controller.cancel();

    // 4. 13s non-stop speech -> hardCap cuts at quietest boundary in [10s..13s] & preserves tail!
    input.clear();
    wavSizes.clear();
    await controller.beginHold();
    final loudChunk = Uint8List(32000); // 1s loud PCM16
    final bd = ByteData.sublistView(loudChunk);
    for (var i = 0; i < loudChunk.length; i += 2) {
      bd.setInt16(i, 6000, Endian.little);
    }
    final quietChunk = Uint8List(32000); // 1s quiet valley at 11s..12s
    for (var s = 0; s < 13; s++) {
      audio.emitPcm(s == 11 ? quietChunk : loudChunk, 0.65);
    }
    await Future<void>.delayed(const Duration(milliseconds: 30));
    expect(controller.phase, HushPhase.recording);
    // Commit occurred while still recording, AND tail bytes after quiet valley remain for final release!
    await controller.finishHold(directSend: false); // keepInInput
    await Future<void>.delayed(const Duration(milliseconds: 30));
    expect(controller.phase, HushPhase.idle);
    expect(input.text, contains('段'));

    // 5. Hands-free lock + keepInInput sets refining HUD zone accurately; lifecycle pause cancels and restores draft
    input.text = '锁定前草稿';
    await controller.beginHold();
    controller.lockHandsFree();
    expect(controller.lockedHandsFree, isTrue);
    controller.didChangeAppLifecycleState(AppLifecycleState.paused);
    await Future<void>.delayed(const Duration(milliseconds: 10));
    expect(controller.phase, HushPhase.idle);
    expect(input.text, '锁定前草稿');

    // 5b. Hands-free tap "落框" (directSend: false) flips gestureZone to keepInInput during refining
    final holdGate = Completer<Object?>();
    final asyncClient = DshClient.withCarrier(_AsyncRpcCarrier((_, _) => holdGate.future));
    final c2 = HushVoiceController(
      input: input,
      settings: () => const HushSettings(enabled: true, whisperMode: true, autoSendOnRelease: true, loaded: true),
      sessionId: () => 'sess-hud-zone',
      client: () => asyncClient,
      onDirectSend: sentMessages.add,
      audio: audio,
      observeLifecycle: false,
    );
    await c2.beginHold();
    c2.lockHandsFree();
    expect(c2.gestureZone, HushGestureZone.send);
    audio.emitFrame(0.5);
    audio.emitFrame(0.5);
    await Future<void>.delayed(Duration.zero);
    await c2.finishHold(directSend: false);
    expect(c2.phase, HushPhase.refining);
    expect(c2.gestureZone, HushGestureZone.keepInInput);
    holdGate.complete({'text': '落框文字', 'audioSeconds': 0.5, 'inferenceSeconds': 0.1});
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(c2.phase, HushPhase.idle);
    c2.dispose();

    controller.dispose();
    input.dispose();
    await audio.close();
  });
}
