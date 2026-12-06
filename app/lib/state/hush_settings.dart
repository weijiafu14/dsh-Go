import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

/// Persistent settings for Hush quiet streaming voice input and direct-send.
class HushSettings {
  const HushSettings({
    this.enabled = false,
    this.whisperMode = true,
    this.autoSendOnRelease = true,
    this.endpoints = const [],
    this.token = '',
    this.loaded = false,
  });

  final bool enabled;

  /// True for Hush mode (6x tanh preamp + high-band whisper VAD); false for normal mic.
  final bool whisperMode;

  /// True: releasing hold sends the Hush voice message immediately (slide up to keep in input).
  /// False: releasing hold places text in input without sending (slide up to send immediately).
  final bool autoSendOnRelease;

  /// Ordered WebSocket URLs to try (e.g. LAN IP first, mDNS or Tailscale fallback).
  final List<String> endpoints;

  /// Bearer token for non-loopback Mac hush-input server authentication.
  final String token;

  final bool loaded;

  bool get configured => endpoints.isNotEmpty;

  bool get usable => enabled && configured;

  double get preampGain => whisperMode ? 6.0 : 1.0;

  String get dspMode => whisperMode ? 'clean' : 'off';

  HushSettings copyWith({
    bool? enabled,
    bool? whisperMode,
    bool? autoSendOnRelease,
    List<String>? endpoints,
    String? token,
    bool? loaded,
  }) => HushSettings(
    enabled: enabled ?? this.enabled,
    whisperMode: whisperMode ?? this.whisperMode,
    autoSendOnRelease: autoSendOnRelease ?? this.autoSendOnRelease,
    endpoints: endpoints ?? this.endpoints,
    token: token ?? this.token,
    loaded: loaded ?? this.loaded,
  );
}

class HushProbeResult {
  const HushProbeResult({
    required this.ok,
    required this.ready,
    required this.endpoint,
    required this.message,
    this.model,
  });

  final bool ok;
  final bool ready;
  final String endpoint;
  final String message;
  final String? model;
}

class HushSettingsController extends Notifier<HushSettings> {
  static const _methods = MethodChannel('dsh/voice');
  static const keyEnabled = 'hush_voice_enabled';
  static const keyWhisper = 'hush_voice_whisper_mode';
  static const keyAutoSend = 'hush_voice_auto_send';
  static const keyEndpoints = 'hush_voice_endpoints';
  static const keyToken = 'hush_voice_token';

  late Future<void> _loaded;

  @override
  HushSettings build() {
    _loaded = _load();
    return const HushSettings();
  }

  Future<HushSettings> ready() async {
    await _loaded;
    return ref.mounted ? state : const HushSettings();
  }

  Future<void> _load() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final bundled = await _loadBundledDefaults();
      if (!ref.mounted) return;

      final storedEndpoints = prefs.getStringList(keyEndpoints);
      final endpoints = normalizeEndpoints(
        (storedEndpoints != null && storedEndpoints.isNotEmpty)
            ? storedEndpoints
            : (bundled?.endpoints ?? const []),
      );
      final storedToken = prefs.getString(keyToken)?.trim() ?? '';
      final token = storedToken.isNotEmpty ? storedToken : (bundled?.token ?? '');
      final enabled = prefs.getBool(keyEnabled) ?? (bundled?.enabled ?? endpoints.isNotEmpty);
      final whisperMode = prefs.getBool(keyWhisper) ?? (bundled?.whisperMode ?? true);
      final autoSendOnRelease = prefs.getBool(keyAutoSend) ?? (bundled?.autoSendOnRelease ?? true);

      state = HushSettings(
        enabled: enabled,
        whisperMode: whisperMode,
        autoSendOnRelease: autoSendOnRelease,
        endpoints: endpoints,
        token: token,
        loaded: true,
      );
    } catch (_) {
      if (ref.mounted) state = state.copyWith(loaded: true);
    }
  }

  Future<HushSettings?> _loadBundledDefaults() async {
    try {
      final raw = await _methods.invokeMethod<String>('hushDefaultConfig');
      if (raw == null || raw.trim().isEmpty) return null;
      final map = jsonDecode(raw);
      if (map is! Map) return null;
      final rawEndpoints = map['endpoints'];
      final endpoints = <String>[
        if (rawEndpoints is List)
          for (final item in rawEndpoints)
            if (item is String) item,
      ];
      return HushSettings(
        enabled: map['enabled'] is bool ? map['enabled'] as bool : endpoints.isNotEmpty,
        whisperMode: map['whisperMode'] is bool ? map['whisperMode'] as bool : true,
        autoSendOnRelease: map['autoSendOnRelease'] is bool ? map['autoSendOnRelease'] as bool : true,
        endpoints: normalizeEndpoints(endpoints),
        token: map['token'] is String ? (map['token'] as String).trim() : '',
        loaded: true,
      );
    } catch (_) {
      return null;
    }
  }

  static List<String> normalizeEndpoints(Iterable<String> raw) {
    final seen = <String>{};
    final out = <String>[];
    for (final entry in raw) {
      var trimmed = entry.trim();
      if (trimmed.isEmpty) continue;
      if (!trimmed.contains('://')) {
        trimmed = 'ws://$trimmed';
      } else if (trimmed.startsWith('http://')) {
        trimmed = 'ws://${trimmed.substring(7)}';
      } else if (trimmed.startsWith('https://')) {
        trimmed = 'wss://${trimmed.substring(8)}';
      }
      final uri = Uri.tryParse(trimmed);
      if (uri == null || (uri.scheme != 'ws' && uri.scheme != 'wss') || uri.host.isEmpty) continue;
      final normalized = uri.path.isEmpty || uri.path == '/'
          ? uri.replace(path: '/ws/stream').toString()
          : uri.toString();
      if (seen.add(normalized)) out.add(normalized);
    }
    return out;
  }

  static Uri? statusUriFor(String wsEndpoint) {
    final uri = Uri.tryParse(wsEndpoint);
    if (uri == null || uri.host.isEmpty) return null;
    final scheme = uri.scheme == 'wss' ? 'https' : 'http';
    return uri.replace(scheme: scheme, path: '/api/status', queryParameters: const {});
  }

  Future<void> setEnabled(bool value) async {
    await _loaded;
    if (!ref.mounted) return;
    state = state.copyWith(enabled: value);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(keyEnabled, value);
  }

  Future<void> setWhisperMode(bool value) async {
    await _loaded;
    if (!ref.mounted) return;
    state = state.copyWith(whisperMode: value);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(keyWhisper, value);
  }

  Future<void> setAutoSendOnRelease(bool value) async {
    await _loaded;
    if (!ref.mounted) return;
    state = state.copyWith(autoSendOnRelease: value);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(keyAutoSend, value);
  }

  Future<void> setEndpoints(List<String> rawEndpoints) async {
    await _loaded;
    if (!ref.mounted) return;
    final normalized = normalizeEndpoints(rawEndpoints);
    state = state.copyWith(endpoints: normalized);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setStringList(keyEndpoints, normalized);
  }

  Future<void> setToken(String value) async {
    await _loaded;
    if (!ref.mounted) return;
    final trimmed = value.trim();
    state = state.copyWith(token: trimmed);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(keyToken, trimmed);
  }

  Future<HushProbeResult> testConnection() async {
    final current = await ready();
    if (current.endpoints.isEmpty) {
      return const HushProbeResult(ok: false, ready: false, endpoint: '', message: '未配置 Mac Hush 服务地址');
    }
    String lastError = '无法连接到 Mac Hush 服务';
    for (final ep in current.endpoints) {
      final statusUri = statusUriFor(ep);
      if (statusUri == null) continue;
      try {
        final headers = <String, String>{
          if (current.token.isNotEmpty) 'Authorization': 'Bearer ${current.token}',
        };
        final resp = await http.get(statusUri, headers: headers).timeout(const Duration(seconds: 3));
        if (resp.statusCode == 200) {
          final json = jsonDecode(utf8.decode(resp.bodyBytes));
          if (json is Map) {
            final asrReady = json['asr_ready'] == true;
            final model = json['model'] as String?;
            final statusText = (json['asr_status'] as String?)?.trim() ?? '';
            return HushProbeResult(
              ok: true,
              ready: asrReady,
              endpoint: ep,
              model: model,
              message: asrReady
                  ? '已连接 (${model ?? 'MLX ASR'} 就绪)'
                  : (statusText.isNotEmpty ? statusText : '已连接，模型加载中…'),
            );
          }
        } else if (resp.statusCode == 403) {
          lastError = '密钥校验失败 (HTTP 403)，请核对 Bearer Token';
        } else {
          lastError = 'HTTP ${resp.statusCode}';
        }
      } catch (err) {
        lastError = err.toString().split('\n').first;
      }
    }
    return HushProbeResult(ok: false, ready: false, endpoint: current.endpoints.first, message: lastError);
  }
}

final hushSettingsProvider = NotifierProvider<HushSettingsController, HushSettings>(HushSettingsController.new);
