import 'package:flutter/material.dart';

import '../theme/signer_theme.dart';

enum VaultIllustrationKind { airGap, paper, lock, seal }

class VaultIllustration extends StatelessWidget {
  const VaultIllustration(
    this.kind, {
    super.key,
    this.width = 200,
    this.height = 120,
  });

  final VaultIllustrationKind kind;
  final double width, height;

  @override
  Widget build(BuildContext context) => ExcludeSemantics(
    child: SizedBox(
      height: height,
      child: Center(
        child: CustomPaint(
          size: Size(width, height),
          painter: _InkDrawing(kind, Theme.of(context).colorScheme.onSurface),
        ),
      ),
    ),
  );
}

class _InkDrawing extends CustomPainter {
  const _InkDrawing(this.kind, this.ink);

  final VaultIllustrationKind kind;
  final Color ink;

  @override
  void paint(Canvas canvas, Size size) {
    canvas.save();
    if (kind == VaultIllustrationKind.seal) {
      canvas.scale(size.height / 120);
      canvas.translate(size.width * 60 / size.height - 100, 0);
    } else {
      canvas.scale(size.width / 200, size.height / 120);
    }
    final pen = Paint()
      ..color = ink
      ..strokeWidth = 2
      ..style = PaintingStyle.stroke;
    final fill = Paint()..color = ink;
    switch (kind) {
      case VaultIllustrationKind.airGap:
        final phone = Rect.fromLTWH(18, 15, 45, 85);
        final screen = Rect.fromLTWH(110, 32, 72, 49);
        _shade(canvas, RRect.fromRectXY(phone, 5, 5), fill);
        _shade(canvas, RRect.fromRectXY(screen, 4, 4), fill);
        canvas.drawRRect(RRect.fromRectXY(phone, 5, 5), pen);
        canvas.drawRRect(RRect.fromRectXY(screen, 4, 4), pen);
        canvas.drawLine(const Offset(134, 88), const Offset(158, 88), pen);
        canvas.drawLine(const Offset(35, 92), const Offset(46, 92), pen);
        for (var x = 75; x < 105; x += 8) {
          canvas.drawCircle(Offset(x.toDouble(), 57), 1.5, fill);
        }
      case VaultIllustrationKind.paper:
        final paper = RRect.fromRectXY(
          const Rect.fromLTWH(57, 14, 86, 92),
          2,
          2,
        );
        _shade(canvas, paper, fill);
        canvas.drawRRect(paper, pen);
        for (var y = 37; y < 95; y += 13) {
          canvas.drawLine(
            Offset(70, y.toDouble()),
            Offset(76, y.toDouble()),
            pen,
          );
          canvas.drawLine(
            Offset(84, y.toDouble()),
            Offset(121, y.toDouble()),
            pen,
          );
        }
      case VaultIllustrationKind.lock:
        final body = RRect.fromRectXY(
          const Rect.fromLTWH(63, 50, 74, 52),
          4,
          4,
        );
        _shade(canvas, body, fill);
        canvas.drawRRect(body, pen);
        canvas.drawPath(
          Path()
            ..moveTo(77, 50)
            ..lineTo(77, 38)
            ..cubicTo(77, 10, 123, 10, 123, 38)
            ..lineTo(123, 50),
          pen,
        );
        canvas.drawCircle(const Offset(100, 73), 5, fill);
        canvas.drawLine(const Offset(100, 75), const Offset(100, 85), pen);
      case VaultIllustrationKind.seal:
        const center = Offset(100, 60);
        final gold = Paint()..color = SignerColors.gold;
        canvas.drawCircle(center, 47, Paint()..color = const Color(0xFFFFE2A0));
        _shade(
          canvas,
          RRect.fromRectXY(const Rect.fromLTWH(53, 13, 94, 94), 47, 47),
          gold,
        );
        canvas.drawCircle(center, 47, pen..color = SignerColors.ink);
        canvas.drawCircle(center, 33, Paint()..color = Colors.white);
        canvas.drawCircle(center, 33, pen);
        canvas.drawPath(
          Path()
            ..moveTo(81, 60)
            ..lineTo(94, 73)
            ..lineTo(119, 47),
          pen..strokeWidth = 6,
        );
    }
    canvas.restore();
  }

  void _shade(Canvas canvas, RRect shape, Paint ink) {
    final rect = shape.outerRect;
    canvas.save();
    canvas.clipRRect(shape);
    for (var y = rect.top; y < rect.bottom; y += 3) {
      for (var x = rect.left; x < rect.right; x += 3) {
        final threshold = ((x.toInt() % 7) * 3 + y.toInt()) % 8;
        if (threshold < (y - rect.top) / rect.height * 5) {
          canvas.drawRect(Rect.fromLTWH(x, y, 1, 1), ink);
        }
      }
    }
    canvas.restore();
  }

  @override
  bool shouldRepaint(_InkDrawing oldDelegate) =>
      oldDelegate.kind != kind || oldDelegate.ink != ink;
}
