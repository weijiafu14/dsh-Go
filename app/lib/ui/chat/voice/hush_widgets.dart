import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';

import '../../../feel/feel.dart';
import '../../theme/app_icons.dart';
import '../../theme/theme.dart';
import 'hush_voice_controller.dart';

const kHushIndigo = Color(0xFF6366F1);
const kHushDanger = Color(0xFFEF4444);
const _pillRadius = BorderRadius.all(Radius.circular(999));

/// 32-bar live scrolling waveform matching desktop `hush-input` aesthetic.
class HushScrollingWaveform extends StatefulWidget {
  const HushScrollingWaveform({
    super.key,
    required this.level,
    required this.color,
    this.active = true,
    this.barCount = 32,
    this.height = 24,
  });

  final ValueListenable<double> level;
  final Color color;
  final bool active;
  final int barCount;
  final double height;

  @override
  State<HushScrollingWaveform> createState() => _HushScrollingWaveformState();
}

class _HushScrollingWaveformState extends State<HushScrollingWaveform> with SingleTickerProviderStateMixin {
  late final List<double> _bars;
  late final Ticker _ticker;
  Duration _lastSample = Duration.zero;

  @override
  void initState() {
    super.initState();
    _bars = List<double>.filled(widget.barCount, 0.0, growable: true);
    _ticker = createTicker(_onTick);
    if (widget.active) _ticker.start();
  }

  @override
  void didUpdateWidget(HushScrollingWaveform oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.active && !_ticker.isActive) {
      _lastSample = Duration.zero;
      _ticker.start();
    } else if (!widget.active && _ticker.isActive) {
      _ticker.stop();
    }
  }

  void _onTick(Duration elapsed) {
    if (elapsed - _lastSample < const Duration(milliseconds: 50)) return;
    _lastSample = elapsed;
    final raw = widget.level.value.clamp(0.0, 1.0);
    final next = raw <= 0.0 ? 0.0 : math.pow(raw, 0.52).toDouble().clamp(0.0, 1.0);
    setState(() {
      _bars
        ..removeAt(0)
        ..add(next);
    });
  }

  @override
  void dispose() {
    _ticker.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      height: widget.height,
      child: CustomPaint(
        painter: _HushWavePainter(
          bars: _bars,
          color: widget.color,
          active: widget.active,
        ),
        size: Size.infinite,
      ),
    );
  }
}

class _HushWavePainter extends CustomPainter {
  const _HushWavePainter({required this.bars, required this.color, required this.active});

  final List<double> bars;
  final Color color;
  final bool active;

  @override
  void paint(Canvas canvas, Size size) {
    if (bars.isEmpty || size.width <= 0 || size.height <= 0) return;
    final count = bars.length;
    final step = size.width / count;
    final strokeWidth = math.min(2.6, math.max(1.6, step * 0.52));
    final midY = size.height / 2;
    final maxHalf = (size.height / 2) - 1.5;

    final paint = Paint()
      ..strokeCap = StrokeCap.round
      ..strokeWidth = strokeWidth;

    for (var i = 0; i < count; i++) {
      final x = (i + 0.5) * step;
      final fade = 0.24 + (i / math.max(1, count - 1)) * 0.72;
      paint.color = color.withValues(alpha: active ? fade : 0.28);
      final v = active ? bars[i] : 0.0;
      final half = 1.4 + v * math.max(0.0, maxHalf - 1.4);
      canvas.drawLine(Offset(x, midY - half), Offset(x, midY + half), paint);
    }
  }

  @override
  bool shouldRepaint(_HushWavePainter oldDelegate) => true;
}

/// Persistent mic trigger that tracks zero-latency hold:
/// - Release directly -> Send immediately (or keep in input if auto-send is disabled)
/// - Slide up -> Toggle to alternate action (keep in input by default)
/// - Slide left -> Cancel & restore draft
/// - Quick tap -> Lock hands-free recording
/// Must stay mounted across the idle -> recording transition so pointer events never drop.
class HushTriggerKey extends StatefulWidget {
  const HushTriggerKey({
    super.key,
    required this.hush,
    required this.hasDraft,
    this.compact = false,
  });

  final HushVoiceController hush;
  final bool hasDraft;
  final bool compact;

  @override
  State<HushTriggerKey> createState() => _HushTriggerKeyState();
}

class _HushTriggerKeyState extends State<HushTriggerKey> {
  static const _upEnterDy = -44.0;
  static const _upExitDy = -22.0;
  static const _cancelEnterDx = -54.0;
  static const _cancelExitDx = -34.0;
  static const _quickTapMaxMs = 260;
  static const _quickTapMaxTravel = 16.0;

  int? _activePointer;
  Offset? _downPos;
  DateTime? _downTime;
  double _maxTravel = 0;

  void _onPointerDown(PointerDownEvent e) {
    if (_activePointer != null) return;
    if (widget.hush.phase == HushPhase.refining) return;
    if (widget.hush.lockedHandsFree) {
      // In hands-free locked mode, tapping the right key executes the default action (send or keep).
      Feel.tick();
      unawaited(widget.hush.finishHold(directSend: widget.hush.autoSendOnRelease));
      return;
    }
    _activePointer = e.pointer;
    _downPos = e.position;
    _downTime = DateTime.now();
    _maxTravel = 0;
    Feel.tick();
    unawaited(widget.hush.beginHold());
  }

  void _onPointerMove(PointerMoveEvent e) {
    if (e.pointer != _activePointer || _downPos == null) return;
    if (!widget.hush.active || widget.hush.lockedHandsFree || widget.hush.phase != HushPhase.recording) return;

    final delta = e.position - _downPos!;
    final travel = delta.distance;
    if (travel > _maxTravel) _maxTravel = travel;

    final zone = widget.hush.gestureZone;
    final defaultZone = widget.hush.defaultZone;
    final alternateZone = defaultZone == HushGestureZone.send
        ? HushGestureZone.keepInInput
        : HushGestureZone.send;

    // 1. Left slide -> Cancel zone
    if (delta.dx < _cancelEnterDx && delta.dy > -42) {
      if (zone != HushGestureZone.cancel) {
        widget.hush.setGestureZone(HushGestureZone.cancel);
        Feel.tick();
      }
      return;
    }
    if (zone == HushGestureZone.cancel && delta.dx > _cancelExitDx) {
      widget.hush.setGestureZone(defaultZone);
    }

    // 2. Up slide -> Alternate action (Keep in input by default; Direct-send if autoSend is off)
    if (delta.dy < _upEnterDy) {
      if (zone != alternateZone) {
        widget.hush.setGestureZone(alternateZone);
        Feel.tick();
      }
      return;
    }

    // 3. Slide back down -> Return to default action
    if (zone == alternateZone && delta.dy > _upExitDy) {
      widget.hush.setGestureZone(defaultZone);
      Feel.tick();
    }
  }

  void _onPointerUp(PointerUpEvent e) {
    if (e.pointer != _activePointer) return;
    final elapsedMs = _downTime == null ? 999 : DateTime.now().difference(_downTime!).inMilliseconds;
    final wasQuickTap = elapsedMs <= _quickTapMaxMs && _maxTravel <= _quickTapMaxTravel;
    final zone = widget.hush.gestureZone;

    _activePointer = null;
    _downPos = null;
    _downTime = null;

    if (!widget.hush.active) return;

    if (zone == HushGestureZone.cancel) {
      unawaited(widget.hush.cancel());
    } else if (wasQuickTap) {
      widget.hush.lockHandsFree();
    } else {
      unawaited(widget.hush.finishHold(directSend: zone == HushGestureZone.send));
    }
  }

  void _onPointerCancel(PointerCancelEvent e) {
    if (e.pointer != _activePointer) return;
    _activePointer = null;
    _downPos = null;
    _downTime = null;
    if (widget.hush.active && !widget.hush.lockedHandsFree) {
      unawaited(widget.hush.cancel());
    }
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final hush = widget.hush;

    return ListenableBuilder(
      listenable: hush,
      builder: (context, _) {
        final active = hush.active;
        final zone = hush.gestureZone;
        final isCancel = zone == HushGestureZone.cancel;
        final isKeep = zone == HushGestureZone.keepInInput;
        final isRefining = hush.phase == HushPhase.refining;
        final isLocked = hush.lockedHandsFree;

        final size = widget.compact && !active ? 34.0 : 36.0;
        final Color bg;
        final Color fg;
        final IconData icon;

        if (isCancel) {
          bg = kHushDanger;
          fg = Colors.white;
          icon = AppIcons.close;
        } else if (isLocked) {
          bg = hush.autoSendOnRelease ? scheme.primary : kHushIndigo;
          fg = Colors.white;
          icon = hush.autoSendOnRelease ? AppIcons.send : AppIcons.done;
        } else if (active) {
          bg = isKeep ? kHushIndigo : scheme.primary;
          fg = Colors.white;
          icon = isKeep ? AppIcons.edit : AppIcons.send;
        } else {
          bg = scheme.onSurface.withValues(alpha: 0.06);
          fg = hush.whisperMode ? scheme.onSurface : scheme.onSurfaceVariant;
          icon = AppIcons.voice;
        }

        return Semantics(
          button: true,
          label: isLocked
              ? (hush.autoSendOnRelease ? '发送气声语音' : '完成气声输入')
              : '按住轻声说话松手发送，上滑落输入框，左滑取消',
          child: RawGestureDetector(
            behavior: HitTestBehavior.opaque,
            gestures: {
              _HushHoldGestureRecognizer: GestureRecognizerFactoryWithHandlers<_HushHoldGestureRecognizer>(
                () => _HushHoldGestureRecognizer(
                  onDown: _onPointerDown,
                  onMove: _onPointerMove,
                  onUp: _onPointerUp,
                  onCancel: _onPointerCancel,
                  debugOwner: this,
                ),
                (instance) {
                  instance
                    ..onDown = _onPointerDown
                    ..onMove = _onPointerMove
                    ..onUp = _onPointerUp
                    ..onCancel = _onPointerCancel;
                },
              ),
            },
            child: AnimatedScale(
              scale: active && !isLocked ? 1.1 : 1.0,
              duration: AppMotion.of(context, AppMotion.quick),
              curve: AppMotion.std,
              child: AnimatedContainer(
                duration: AppMotion.of(context, AppMotion.quick),
                width: size,
                height: size,
                decoration: BoxDecoration(
                  color: bg,
                  shape: BoxShape.circle,
                ),
                child: Center(
                  child: isRefining
                      ? SizedBox(
                          width: 16,
                          height: 16,
                          child: CircularProgressIndicator(
                            strokeWidth: 2,
                            color: fg,
                          ),
                        )
                      : Icon(icon, size: widget.compact && !active ? 18 : 20, color: fg),
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}

/// Claims the GestureArena on pointer-down so holding the Hush mic trigger and
/// sliding left/up/right never opens outer shell drawers or scrolls the chat.
class _HushHoldGestureRecognizer extends OneSequenceGestureRecognizer {
  _HushHoldGestureRecognizer({
    required this.onDown,
    required this.onMove,
    required this.onUp,
    required this.onCancel,
    super.debugOwner,
  });

  ValueChanged<PointerDownEvent> onDown;
  ValueChanged<PointerMoveEvent> onMove;
  ValueChanged<PointerUpEvent> onUp;
  ValueChanged<PointerCancelEvent> onCancel;

  int? _pointer;

  @override
  String get debugDescription => 'hush hold';

  @override
  void addAllowedPointer(PointerDownEvent event) {
    if (_pointer != null) return;
    _pointer = event.pointer;
    startTrackingPointer(event.pointer, event.transform);
    resolve(GestureDisposition.accepted);
    onDown(event);
  }

  @override
  void handleEvent(PointerEvent event) {
    if (event.pointer != _pointer) return;
    if (event is PointerMoveEvent) {
      onMove(event);
    } else if (event is PointerUpEvent) {
      _pointer = null;
      stopTrackingPointer(event.pointer);
      onUp(event);
    } else if (event is PointerCancelEvent) {
      _pointer = null;
      stopTrackingPointer(event.pointer);
      onCancel(event);
    }
  }

  @override
  void acceptGesture(int pointer) {}

  @override
  void rejectGesture(int pointer) {
    if (_pointer == pointer) {
      _pointer = null;
      stopTrackingPointer(pointer);
    }
  }

  @override
  void didStopTrackingLastPointer(int pointer) {}
}

/// Floating gesture-target HUD rendered directly above the composer during hold / locked / refining states.
class HushStatusStrip extends StatelessWidget {
  const HushStatusStrip({
    super.key,
    required this.hush,
    required this.hasDraft,
  });

  final HushVoiceController hush;
  final bool hasDraft;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;

    return ListenableBuilder(
      listenable: hush,
      builder: (context, _) {
        if (!hush.active) return const SizedBox.shrink();

        final zone = hush.gestureZone;
        final isCancel = zone == HushGestureZone.cancel;
        final isKeep = zone == HushGestureZone.keepInInput;
        final isRefining = hush.phase == HushPhase.refining;
        final locked = hush.lockedHandsFree;
        final autoSend = hush.autoSendOnRelease;

        if (isRefining) {
          final label = zone == HushGestureZone.send ? '正在发送…' : '正在整理文字…';
          return Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                  decoration: BoxDecoration(
                    color: scheme.primary.withValues(alpha: 0.12),
                    borderRadius: _pillRadius,
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      SizedBox(
                        width: 12,
                        height: 12,
                        child: CircularProgressIndicator(strokeWidth: 1.8, color: scheme.primary),
                      ),
                      const SizedBox(width: 6),
                      Text(
                        label,
                        style: theme.textTheme.labelMedium?.copyWith(
                          color: scheme.primary,
                          fontWeight: FontWeight.w500,
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          );
        }

        if (locked) {
          return Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: Row(
              children: [
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                  decoration: BoxDecoration(
                    color: scheme.onSurface.withValues(alpha: 0.06),
                    borderRadius: _pillRadius,
                  ),
                  child: Text(
                    autoSend ? '轻声已锁定 · 点右侧 ↑ 直发，或点「落框」修改' : '轻声已锁定 · 点右侧 ✓ 落框',
                    style: theme.textTheme.labelSmall?.copyWith(
                      color: scheme.onSurfaceVariant,
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                ),
              ],
            ),
          );
        }

        // Hold gesture HUD: Left = Cancel, Center = Default action, Right = Slide-up alternate
        final upHighlighted = autoSend ? isKeep : zone == HushGestureZone.send;
        final upLabel = autoSend
            ? (upHighlighted ? '松手落入输入框' : '上滑落输入框')
            : (upHighlighted ? '松手直接发送' : '上滑直接发送');
        final centerLabel = isCancel
            ? '松手取消'
            : upHighlighted
                ? upLabel
                : (autoSend ? '松手直接发送' : '松手落入输入框');

        return Padding(
          padding: const EdgeInsets.only(bottom: 8),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              AnimatedContainer(
                duration: AppMotion.of(context, AppMotion.quick),
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                decoration: BoxDecoration(
                  color: isCancel ? kHushDanger : scheme.onSurface.withValues(alpha: 0.06),
                  borderRadius: _pillRadius,
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(AppIcons.close, size: 13, color: isCancel ? Colors.white : scheme.onSurfaceVariant),
                    const SizedBox(width: 4),
                    Text(
                      isCancel ? '松手取消' : '左滑取消',
                      style: theme.textTheme.labelSmall?.copyWith(
                        color: isCancel ? Colors.white : scheme.onSurfaceVariant,
                        fontWeight: isCancel ? FontWeight.w600 : FontWeight.w500,
                      ),
                    ),
                  ],
                ),
              ),
              if (!isCancel && !upHighlighted)
                Flexible(
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 6),
                    child: Text(
                      centerLabel,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.labelSmall?.copyWith(
                        color: scheme.primary,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                ),
              AnimatedContainer(
                duration: AppMotion.of(context, AppMotion.quick),
                padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 5),
                decoration: BoxDecoration(
                  color: upHighlighted ? kHushIndigo : kHushIndigo.withValues(alpha: 0.10),
                  borderRadius: _pillRadius,
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(
                      autoSend ? AppIcons.edit : AppIcons.send,
                      size: 13,
                      color: upHighlighted ? Colors.white : kHushIndigo,
                    ),
                    const SizedBox(width: 4),
                    Text(
                      upLabel,
                      style: theme.textTheme.labelSmall?.copyWith(
                        color: upHighlighted ? Colors.white : kHushIndigo,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}

/// Active inline toolbar inside the composer capsule:
/// [✕ Cancel (locked)]  [落框 Keep-in-Input (locked)]  [32-bar Scrolling Waveform]
class HushActiveControls extends StatelessWidget {
  const HushActiveControls({
    super.key,
    required this.hush,
    required this.hasDraft,
  });

  final HushVoiceController hush;
  final bool hasDraft;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final theme = Theme.of(context);

    return ListenableBuilder(
      listenable: hush,
      builder: (context, _) {
        final isCancel = hush.gestureZone == HushGestureZone.cancel;
        final isKeep = hush.gestureZone == HushGestureZone.keepInInput;
        final waveColor = isCancel
            ? kHushDanger
            : isKeep
                ? kHushIndigo
                : scheme.primary;

        return Row(
          children: [
            if (hush.lockedHandsFree) ...[
              Semantics(
                button: true,
                label: '取消气声输入',
                child: InkResponse(
                  onTap: () => unawaited(hush.cancel()),
                  radius: 20,
                  child: Container(
                    width: 34,
                    height: 34,
                    decoration: BoxDecoration(
                      color: scheme.onSurface.withValues(alpha: 0.06),
                      shape: BoxShape.circle,
                    ),
                    child: Icon(AppIcons.close, size: 18, color: scheme.onSurface),
                  ),
                ),
              ),
              const SizedBox(width: 6),
              if (hush.phase == HushPhase.recording) ...[
                InkWell(
                  borderRadius: _pillRadius,
                  onTap: () {
                    Feel.tick();
                    unawaited(hush.finishHold(directSend: !hush.autoSendOnRelease));
                  },
                  child: Container(
                    height: 32,
                    padding: const EdgeInsets.symmetric(horizontal: 10),
                    decoration: BoxDecoration(
                      color: kHushIndigo.withValues(alpha: 0.12),
                      borderRadius: _pillRadius,
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          hush.autoSendOnRelease ? AppIcons.edit : AppIcons.send,
                          size: 14,
                          color: kHushIndigo,
                        ),
                        const SizedBox(width: 4),
                        Text(
                          hush.autoSendOnRelease ? '落框' : '直发',
                          style: theme.textTheme.labelSmall?.copyWith(
                            color: kHushIndigo,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
                const SizedBox(width: 8),
              ],
            ],
            Expanded(
              child: HushScrollingWaveform(
                level: hush.level,
                color: waveColor,
                active: hush.phase == HushPhase.recording,
              ),
            ),
            const SizedBox(width: 8),
          ],
        );
      },
    );
  }
}
