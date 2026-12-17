import 'package:flutter/material.dart';

import '../core/theme/soft_island_theme.dart';

/// 默契同频的光晕，铺在气泡下方。出现时呼吸三次后保持常亮，避免地图页持续重绘。
///
/// 系统开启「减少动效」时直接常亮。
class ResonanceGlow extends StatefulWidget {
  const ResonanceGlow({super.key});

  @override
  State<ResonanceGlow> createState() => ResonanceGlowState();
}

class ResonanceGlowState extends State<ResonanceGlow>
    with SingleTickerProviderStateMixin {
  late final _controller = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 5400),
  );

  late final _strength = TweenSequence<double>([
    for (final from in const [0.0, 0.35, 0.35]) ...[
      TweenSequenceItem(
          tween: Tween(begin: from, end: 1.0)
              .chain(CurveTween(curve: Curves.easeOut)),
          weight: 1),
      TweenSequenceItem(
          tween: Tween(begin: 1.0, end: 0.35)
              .chain(CurveTween(curve: Curves.easeInOut)),
          weight: 1),
    ],
    TweenSequenceItem(tween: Tween(begin: 0.35, end: 0.8), weight: 1),
  ]).animate(_controller);

  @visibleForTesting
  bool get isBreathing => _controller.isAnimating;

  @visibleForTesting
  double get strength => _strength.value;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (MediaQuery.disableAnimationsOf(context)) {
      _controller.value = 1;
    } else if (_controller.isDismissed) {
      _controller.forward();
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final t = SoftIsland.of(context);
    return IgnorePointer(
      child: CustomPaint(painter: _GlowPainter(_strength, t.berry, t.jade)),
    );
  }
}

/// 双方气泡用同一束光：莓红与青瓷交融。
class _GlowPainter extends CustomPainter {
  _GlowPainter(this.strength, this.berry, this.jade) : super(repaint: strength);

  final Animation<double> strength;
  final Color berry;
  final Color jade;

  @override
  void paint(Canvas canvas, Size size) {
    final value = strength.value;
    if (value == 0) return;
    final center = size.center(Offset.zero);
    final radius = size.shortestSide / 2 + 4 + 4 * value;
    final shader = SweepGradient(
      colors: [
        for (final color in [berry, jade, berry])
          color.withValues(alpha: value),
      ],
    ).createShader(Rect.fromCircle(center: center, radius: radius));
    canvas
      ..drawCircle(
        center,
        radius + 4,
        Paint()
          ..shader = shader
          ..maskFilter = MaskFilter.blur(BlurStyle.normal, 8 + 6 * value),
      )
      ..drawCircle(
        center,
        radius,
        Paint()
          ..shader = shader
          ..style = PaintingStyle.stroke
          ..strokeWidth = 2.5,
      );
  }

  @override
  bool shouldRepaint(_GlowPainter old) =>
      old.strength != strength || old.berry != berry || old.jade != jade;
}
