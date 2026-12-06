import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../theme/app_icons.dart';

/// Structured wrapper for direct-sent Hush quiet voice messages.
///
/// Format sent to the host/LLM:
/// ```text
/// [hush-voice dur=3.2s wave=1479a8642158963210457863]
/// 帮我把超时改成一秒
/// <hush-note>以上为气声语音ASR转写，可能有同音误识；请结合上下文和拼音直接理解执行，仅在关键参数或意图确有歧义时再反问确认。拼音：bang wo ba chao shi gai cheng yi miao</hush-note>
/// ```
///
/// In [UserBubble], the header/note markers are stripped from display/copy/quote
/// and rendered as a clean static waveform header above the transcript.
class HushVoiceMessage {
  const HushVoiceMessage({
    required this.transcript,
    required this.durationSec,
    required this.waveLevels,
  });

  final String transcript;
  final double durationSec;
  final List<double> waveLevels;

  static final _headerRe = RegExp(r'^\[hush-voice\s+dur=([0-9]+(?:\.[0-9]+)?)s\s+wave=([0-9a-fA-F]+)\]\n');
  static final _noteRe = RegExp(r'\n?<hush-note>[\s\S]*?</hush-note>\s*$');

  /// Downsample arbitrary level history into [barCount] compact hex nibbles (`0`..`f`).
  static String encodeWave(List<double> samples, {int barCount = 24}) {
    if (samples.isEmpty) {
      return List.filled(barCount, '2').join();
    }
    final peaks = List<double>.filled(barCount, 0.0);
    var maxPeak = 0.0;
    for (var i = 0; i < barCount; i++) {
      final start = (i * samples.length) ~/ barCount;
      final end = math.max(start + 1, ((i + 1) * samples.length) ~/ barCount);
      var peak = 0.0;
      for (var j = start; j < end && j < samples.length; j++) {
        if (samples[j] > peak) peak = samples[j];
      }
      peaks[i] = peak.clamp(0.0, 1.0);
      if (peaks[i] > maxPeak) maxPeak = peaks[i];
    }
    // Normalize quiet whispers relative to the clip's own peak (with a floor so silence stays low).
    final norm = math.max(maxPeak, 0.08);
    final buf = StringBuffer();
    for (final p in peaks) {
      final scaled = math.sqrt((p / norm).clamp(0.0, 1.0));
      final nibble = (scaled * 15).round().clamp(0, 15);
      buf.write(nibble.toRadixString(16));
    }
    return buf.toString();
  }

  static List<double> decodeWave(String hex) {
    final out = <double>[];
    for (var i = 0; i < hex.length; i++) {
      final v = int.tryParse(hex[i], radix: 16) ?? 0;
      out.add(v / 15.0);
    }
    return out;
  }

  /// Build the wire text sent to the LLM with waveform header, clean transcript,
  /// and implicit homophone-tolerance note + toneless pinyin clue.
  static String format({
    required String transcript,
    required Duration duration,
    required List<double> waveSamples,
    String? pinyin,
  }) {
    final clean = transcript.trim();
    if (clean.isEmpty) return '';
    final sec = math.max(0.3, duration.inMilliseconds / 1000.0);
    final durStr = sec.toStringAsFixed(1);
    final wave = encodeWave(waveSamples);
    final py = (pinyin ?? '').trim();
    final pyClause = py.isNotEmpty ? ' 拼音：$py' : '';
    return '[hush-voice dur=${durStr}s wave=$wave]\n'
        '$clean\n'
        '<hush-note>以上为气声语音ASR转写，可能有同音误识；请结合上下文直接理解并执行，仅在关键参数或意图确有歧义时再反问确认。$pyClause</hush-note>';
  }

  /// Parse a raw message body (after quote stripping). Returns null for normal text messages.
  static HushVoiceMessage? parse(String raw) {
    final match = _headerRe.firstMatch(raw);
    if (match == null) return null;
    final dur = double.tryParse(match.group(1) ?? '') ?? 0.0;
    final waveHex = match.group(2) ?? '';
    var rest = raw.substring(match.end);
    rest = rest.replaceFirst(_noteRe, '').trim();
    return HushVoiceMessage(
      transcript: rest,
      durationSec: dur,
      waveLevels: decodeWave(waveHex),
    );
  }

  String get formattedDuration {
    final rounded = durationSec < 10 ? durationSec.toStringAsFixed(1) : durationSec.round().toString();
    return '$rounded"';
  }
}

/// Compact voice waveform + duration header rendered inside [UserBubble].
class HushVoiceBubbleHeader extends StatelessWidget {
  const HushVoiceBubbleHeader({
    super.key,
    required this.message,
    required this.color,
  });

  final HushVoiceMessage message;
  final Color color;

  @override
  Widget build(BuildContext context) {
    final muted = color.withValues(alpha: 0.78);
    final barColor = color.withValues(alpha: 0.72);
    return Padding(
      padding: const EdgeInsets.only(bottom: 6),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(AppIcons.voice, size: 14, color: muted),
          const SizedBox(width: 6),
          SizedBox(
            width: 112,
            height: 16,
            child: CustomPaint(
              painter: _StaticWavePainter(levels: message.waveLevels, color: barColor),
            ),
          ),
          const SizedBox(width: 7),
          Text(
            message.formattedDuration,
            style: Theme.of(context).textTheme.labelSmall?.copyWith(
              color: muted,
              fontFeatures: const [FontFeature.tabularFigures()],
            ),
          ),
        ],
      ),
    );
  }
}

class _StaticWavePainter extends CustomPainter {
  const _StaticWavePainter({required this.levels, required this.color});

  final List<double> levels;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    if (levels.isEmpty || size.width <= 0 || size.height <= 0) return;
    final count = levels.length;
    final step = size.width / count;
    final paint = Paint()
      ..color = color
      ..strokeCap = StrokeCap.round
      ..strokeWidth = math.min(2.2, math.max(1.4, step * 0.52));
    final midY = size.height / 2;
    final maxHalf = (size.height / 2) - 1.0;

    for (var i = 0; i < count; i++) {
      final x = (i + 0.5) * step;
      final v = levels[i].clamp(0.0, 1.0);
      final half = 1.4 + v * math.max(0.0, maxHalf - 1.4);
      canvas.drawLine(Offset(x, midY - half), Offset(x, midY + half), paint);
    }
  }

  @override
  bool shouldRepaint(_StaticWavePainter oldDelegate) =>
      oldDelegate.color != color || oldDelegate.levels != levels;
}
