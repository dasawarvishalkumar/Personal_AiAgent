import 'dart:math' as math;

import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/material.dart';

/// vyuan's visual language: deep midnight background with soft aurora glows,
/// frosted "glass" surfaces and a violet → cyan accent.
class Palette {
  static const bg = Color(0xFF090912);
  static const violet = Color(0xFF7C6CFF);
  static const indigo = Color(0xFF5B6CFF);
  static const cyan = Color(0xFF22D3EE);
  static const pink = Color(0xFFF472B6);
  static const text = Color(0xFFEEEEF6);
  static const muted = Color(0xFF9B9BB4);

  static const accent = [violet, cyan];
  static const accentWarm = [pink, violet];
}

/// Midnight canvas with blurred-looking colour glows behind the content.
class AuroraBackground extends StatelessWidget {
  const AuroraBackground({super.key, required this.child});
  final Widget child;

  Widget _glow(Color c, double size, double alpha) => Container(
        width: size,
        height: size,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          gradient: RadialGradient(
            colors: [c.withValues(alpha: alpha), c.withValues(alpha: 0)],
          ),
        ),
      );

  @override
  Widget build(BuildContext context) {
    return Stack(
      fit: StackFit.expand,
      children: [
        const ColoredBox(color: Palette.bg),
        Positioned(top: -140, left: -120, child: _glow(Palette.violet, 460, 0.38)),
        Positioned(top: 260, right: -200, child: _glow(Palette.pink, 420, 0.12)),
        Positioned(bottom: -180, right: -120, child: _glow(Palette.cyan, 460, 0.22)),
        child,
      ],
    );
  }
}

/// Frosted surface.
class Glass extends StatelessWidget {
  const Glass({
    super.key,
    required this.child,
    this.padding = const EdgeInsets.all(14),
    this.radius = 22,
    this.alpha = 0.06,
    this.borderAlpha = 0.10,
    this.margin,
  });

  final Widget child;
  final EdgeInsetsGeometry padding;
  final EdgeInsetsGeometry? margin;
  final double radius;
  final double alpha;
  final double borderAlpha;

  @override
  Widget build(BuildContext context) {
    return Container(
      margin: margin,
      padding: padding,
      decoration: BoxDecoration(
        color: Colors.white.withValues(alpha: alpha),
        borderRadius: BorderRadius.circular(radius),
        border: Border.all(color: Colors.white.withValues(alpha: borderAlpha)),
      ),
      child: child,
    );
  }
}

/// Live audio bars. [level] is 0..1 from the microphone; [phase] 0..1 loops.
class WaveBars extends StatelessWidget {
  const WaveBars({
    super.key,
    required this.level,
    required this.phase,
    this.color = Palette.cyan,
    this.bars = 5,
    this.maxHeight = 30,
  });

  final ValueListenable<double> level;
  final Animation<double> phase;
  final Color color;
  final int bars;
  final double maxHeight;

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: Listenable.merge([level, phase]),
      builder: (_, _) {
        final l = level.value.clamp(0.0, 1.0);
        return Row(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.center,
          children: [
            for (var i = 0; i < bars; i++)
              Container(
                width: 4,
                height: 6 +
                    (maxHeight - 6) *
                        (0.18 + 0.82 * l) *
                        (0.5 + 0.5 * math.sin(2 * math.pi * (phase.value + i * 0.19))),
                margin: const EdgeInsets.symmetric(horizontal: 2),
                decoration: BoxDecoration(
                  color: color,
                  borderRadius: BorderRadius.circular(3),
                ),
              ),
          ],
        );
      },
    );
  }
}

/// The glowing vyuan orb. [active] adds a breathing ring.
class VyuanOrb extends StatelessWidget {
  const VyuanOrb({
    super.key,
    this.size = 40,
    this.active = false,
    this.pulse,
    this.child,
  });

  final double size;
  final bool active;
  final Animation<double>? pulse;
  final Widget? child;

  @override
  Widget build(BuildContext context) {
    final orb = Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        gradient: const LinearGradient(
          colors: Palette.accent,
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
        ),
        boxShadow: [
          BoxShadow(
            color: Palette.violet.withValues(alpha: 0.45),
            blurRadius: size * 0.5,
            spreadRadius: 1,
          ),
        ],
      ),
      child: Center(
        child: child ??
            Icon(Icons.auto_awesome, color: Colors.white, size: size * 0.5),
      ),
    );
    if (!active || pulse == null) return SizedBox(width: size, height: size, child: orb);
    return SizedBox(
      width: size,
      height: size,
      child: AnimatedBuilder(
        animation: pulse!,
        builder: (_, _) => Stack(
          clipBehavior: Clip.none,
          alignment: Alignment.center,
          children: [
            Container(
              width: size + 14 * pulse!.value,
              height: size + 14 * pulse!.value,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                border: Border.all(
                  color: Palette.cyan.withValues(alpha: 0.55 * (1 - pulse!.value)),
                  width: 2,
                ),
              ),
            ),
            orb,
          ],
        ),
      ),
    );
  }
}
