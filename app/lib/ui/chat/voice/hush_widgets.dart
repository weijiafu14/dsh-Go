import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';

import '../../../feel/feel.dart';
import '../../theme/app_icons.dart';
import '../../theme/theme.dart';
import 'hush_voice_controller.dart';

const kHushIndigo = Color(0xFF6366F1);
const kHushDanger = Color(0xFFEF4444);
const _pillRadius = BorderRadius.all(Radius.circular(999));

/// 36-bar scrolling waveform matching desktop `hush-input` aesthetic.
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
    final next = widget.level.value.clamp(0.0, 1.0);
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

/// Persistent mic trigger that tracks zero-latency hold, slide-up-to-edit,
/// slide-back-to-commit-and-continue, slide-left-to-cancel, and quick-tap hands-free lock.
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
  static const _editEnterDy = -44.0;
  static const _editExitDy = -22.0;
  static const _cancelEnterDx = -54.0;
  static const _cancelExitDx = -34.0;
  static const _quickTapMaxMs = 260;
  static const _quickTapMaxTravel = 16.0;

  int? _activePointer;
  Offset? _downPos;
  DateTime? _downTime;
  double _maxTravel = 0;
  bool _inEditViaSlide = false;

  void _onPointerDown(PointerDownEvent e) {
    if (_activePointer != null) return;
    if (widget.hush.phase == HushPhase.refining) return;
    if (widget.hush.lockedHandsFree) {
      // In hands-free locked mode, tapping the right button finalizes dictation.
      Feel.tick();
      unawaited(widget.hush.finishHold());
      return;
    }
    _activePointer = e.pointer;
    _downPos = e.position;
    _downTime = DateTime.now();
    _maxTravel = 0;
    _inEditViaSlide = false;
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

    // 1. Left slide -> Cancel zone
    if (delta.dx < _cancelEnterDx && delta.dy > -42) {
      if (zone != HushGestureZone.cancel) {
        _inEditViaSlide = false;
        widget.hush.setGestureZone(HushGestureZone.cancel);
        Feel.tick();
      }
      return;
    }
    if (zone == HushGestureZone.cancel && delta.dx > _cancelExitDx) {
      widget.hush.setGestureZone(HushGestureZone.dictate);
    }

    // 2. Up slide -> Agentic Edit zone (mirrors holding Shift on desktop)
    if (delta.dy < _editEnterDy) {
      if (zone != HushGestureZone.edit && !widget.hush.editInFlight) {
        _inEditViaSlide = true;
        widget.hush.enterEditMode();
      }
      return;
    }

    // 3. Slide back down while still holding -> Commit edit & seamlessly resume dictation!
    if (_inEditViaSlide && delta.dy > _editExitDy) {
      _inEditViaSlide = false;
      if (widget.hush.voiceMode == HushVoiceMode.edit && !widget.hush.editInFlight) {
        widget.hush.commitEditAndContinue();
      } else {
        widget.hush.setGestureZone(HushGestureZone.dictate);
      }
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
    _inEditViaSlide = false;

    if (!widget.hush.active) return;

    if (zone == HushGestureZone.cancel) {
      unawaited(widget.hush.cancel());
    } else if (wasQuickTap) {
      widget.hush.lockHandsFree();
    } else {
      unawaited(widget.hush.finishHold());
    }
  }

  void _onPointerCancel(PointerCancelEvent e) {
    if (e.pointer != _activePointer) return;
    _activePointer = null;
    _downPos = null;
    _downTime = null;
    _inEditViaSlide = false;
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
        final isEdit = hush.voiceMode == HushVoiceMode.edit || hush.editInFlight;
        final isCancel = hush.gestureZone == HushGestureZone.cancel;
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
          bg = isEdit ? kHushIndigo : scheme.primary;
          fg = Colors.white;
          icon = AppIcons.done;
        } else if (active) {
          bg = isEdit ? kHushIndigo : scheme.primary;
          fg = Colors.white;
          icon = isEdit ? AppIcons.askAi : AppIcons.voice;
        } else {
          bg = scheme.onSurface.withValues(alpha: 0.06);
          fg = hush.whisperMode ? scheme.onSurface : scheme.onSurfaceVariant;
          icon = AppIcons.voice;
        }

        return Semantics(
          button: true,
          label: isLocked ? '完成气声输入' : '按住轻声说话，上滑改稿，轻点锁定',
          child: Listener(
            behavior: HitTestBehavior.opaque,
            onPointerDown: _onPointerDown,
            onPointerMove: _onPointerMove,
            onPointerUp: _onPointerUp,
            onPointerCancel: _onPointerCancel,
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

/// Floating slide-target HUD rendered directly above the composer during hold gesture,
/// or live edit preview / status strip during hands-free & refining states.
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

        final isEdit = hush.voiceMode == HushVoiceMode.edit || hush.editInFlight;
        final isCancel = hush.gestureZone == HushGestureZone.cancel;
        final isRefining = hush.phase == HushPhase.refining;
        final locked = hush.lockedHandsFree;

        // While refining or AI editing in-flight, show clean single-line progress chip
        if (isRefining || hush.editInFlight) {
          final text = hush.editInFlight
              ? (hush.editPreview.isNotEmpty ? '正在修改：「${hush.editPreview}」' : '正在按上下文改稿…')
              : '正在定稿…';
          return Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                  decoration: BoxDecoration(
                    color: (isEdit ? kHushIndigo : scheme.primary).withValues(alpha: 0.12),
                    borderRadius: _pillRadius,
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      SizedBox(
                        width: 12,
                        height: 12,
                        child: CircularProgressIndicator(
                          strokeWidth: 1.8,
                          color: isEdit ? kHushIndigo : scheme.primary,
                        ),
                      ),
                      const SizedBox(width: 6),
                      Flexible(
                        child: Text(
                          text,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.labelMedium?.copyWith(
                            color: isEdit ? kHushIndigo : scheme.primary,
                            fontWeight: FontWeight.w500,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          );
        }

        // In hands-free locked mode, show a clean mode hint pill
        if (locked) {
          return Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: Row(
              children: [
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                  decoration: BoxDecoration(
                    color: (isEdit ? kHushIndigo : scheme.onSurface).withValues(alpha: isEdit ? 0.12 : 0.06),
                    borderRadius: _pillRadius,
                  ),
                  child: Text(
                    isEdit
                        ? '✦ 改稿中 · 松开「改稿」立刻生效并续说'
                        : (hush.whisperMode ? '轻声模式已锁定 · 点右侧 ✓ 定稿' : '正常麦已锁定 · 点右侧 ✓ 定稿'),
                    style: theme.textTheme.labelSmall?.copyWith(
                      color: isEdit ? kHushIndigo : scheme.onSurfaceVariant,
                      fontWeight: isEdit ? FontWeight.w600 : FontWeight.w500,
                    ),
                  ),
                ),
              ],
            ),
          );
        }

        // During hold gesture: show intuitive Left-Cancel & Up-Edit target pills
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
              if (hasDraft)
                AnimatedContainer(
                  duration: AppMotion.of(context, AppMotion.quick),
                  padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 5),
                  decoration: BoxDecoration(
                    color: isEdit ? kHushIndigo : kHushIndigo.withValues(alpha: 0.10),
                    borderRadius: _pillRadius,
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(AppIcons.askAi, size: 13, color: isEdit ? Colors.white : kHushIndigo),
                      const SizedBox(width: 4),
                      Text(
                        isEdit ? '改稿中 · 滑回续说 / 松手完成' : '上滑改稿',
                        style: theme.textTheme.labelSmall?.copyWith(
                          color: isEdit ? Colors.white : kHushIndigo,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ],
                  ),
                )
              else
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                  decoration: BoxDecoration(
                    color: scheme.onSurface.withValues(alpha: 0.06),
                    borderRadius: _pillRadius,
                  ),
                  child: Text(
                    hush.whisperMode ? '轻声听写中 · 松手定稿' : '听写中 · 松手定稿',
                    style: theme.textTheme.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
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
/// [✕ Cancel (locked)]  [✦ Hold-to-Edit (two-hand / locked)]  [Scrolling Waveform]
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
        final isEdit = hush.voiceMode == HushVoiceMode.edit || hush.editInFlight;
        final isCancel = hush.gestureZone == HushGestureZone.cancel;
        final waveColor = isCancel
            ? kHushDanger
            : isEdit
                ? kHushIndigo
                : scheme.primary;

        return Row(
          children: [
            if (hush.lockedHandsFree) ...[
              Semantics(
                button: true,
                label: '取消气声输入',
                child: InkResponse(
                  onTap: () => hush.cancel(),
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
            ],
            if (hasDraft && hush.phase == HushPhase.recording) ...[
              Listener(
                behavior: HitTestBehavior.opaque,
                onPointerDown: (_) => hush.enterEditMode(),
                onPointerUp: (_) {
                  if (hush.voiceMode == HushVoiceMode.edit && !hush.editInFlight) {
                    hush.commitEditAndContinue();
                  }
                },
                onPointerCancel: (_) {
                  if (hush.voiceMode == HushVoiceMode.edit && !hush.editInFlight) {
                    hush.commitEditAndContinue();
                  }
                },
                child: AnimatedContainer(
                  duration: AppMotion.of(context, AppMotion.quick),
                  height: 32,
                  padding: const EdgeInsets.symmetric(horizontal: 10),
                  decoration: BoxDecoration(
                    color: isEdit ? kHushIndigo : kHushIndigo.withValues(alpha: 0.12),
                    borderRadius: _pillRadius,
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(AppIcons.askAi, size: 14, color: isEdit ? Colors.white : kHushIndigo),
                      const SizedBox(width: 4),
                      Text(
                        isEdit ? '松开执行' : '按住改稿',
                        style: theme.textTheme.labelSmall?.copyWith(
                          color: isEdit ? Colors.white : kHushIndigo,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              const SizedBox(width: 8),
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

/// One-tap Undo chip shown above the composer right after an in-place AI edit lands.
class HushUndoBanner extends StatelessWidget {
  const HushUndoBanner({super.key, required this.hush});

  final HushVoiceController hush;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return ListenableBuilder(
      listenable: hush,
      builder: (context, _) {
        if (hush.active || hush.undoDraft == null) return const SizedBox.shrink();
        final summary = hush.lastSummary ?? '已按上下文改稿';
        return Padding(
          padding: const EdgeInsets.only(bottom: 6),
          child: Container(
            padding: const EdgeInsets.fromLTRB(10, 4, 6, 4),
            decoration: BoxDecoration(
              color: kHushIndigo.withValues(alpha: 0.10),
              borderRadius: _pillRadius,
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                const Icon(AppIcons.askAi, size: 13, color: kHushIndigo),
                const SizedBox(width: 5),
                Flexible(
                  child: Text(
                    summary,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.labelSmall?.copyWith(color: kHushIndigo, fontWeight: FontWeight.w500),
                  ),
                ),
                const SizedBox(width: 8),
                InkWell(
                  borderRadius: _pillRadius,
                  onTap: hush.undoLastEdit,
                  child: Container(
                    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                    decoration: BoxDecoration(
                      color: kHushIndigo.withValues(alpha: 0.16),
                      borderRadius: _pillRadius,
                    ),
                    child: Text(
                      '撤销',
                      style: theme.textTheme.labelSmall?.copyWith(
                        color: kHushIndigo,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }
}
