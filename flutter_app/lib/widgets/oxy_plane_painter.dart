import 'dart:math' as math;
import 'package:flutter/material.dart';

class OxyPlanePainter extends CustomPainter {
  final double xMeters;
  final double yMeters;

  const OxyPlanePainter({
    required this.xMeters,
    required this.yMeters,
  });

  @override
  void paint(Canvas canvas, Size size) {
    final bgPaint = Paint()..color = const Color(0xFF0F172A);
    canvas.drawRRect(
      RRect.fromRectAndRadius(Offset.zero & size, const Radius.circular(12)),
      bgPaint,
    );

    final cx = size.width / 2;
    final cy = size.height / 2;
    final padding = 24.0;
    final halfSpanPx = math.min(size.width, size.height) / 2 - padding;

    final maxCoord = math.max(xMeters.abs(), yMeters.abs());
    final scaleMeters = maxCoord < 1e-3 ? 10.0 : maxCoord * 1.3;
    final pxPerMeter = halfSpanPx / scaleMeters;

    // Subtle grid lines
    final gridPaint = Paint()
      ..color = Colors.white.withOpacity(0.08)
      ..strokeWidth = 1;
    const divisions = 4;
    for (var i = -divisions; i <= divisions; i++) {
      final d = (i / divisions) * halfSpanPx;
      canvas.drawLine(Offset(cx + d, cy - halfSpanPx), Offset(cx + d, cy + halfSpanPx), gridPaint);
      canvas.drawLine(Offset(cx - halfSpanPx, cy + d), Offset(cx + halfSpanPx, cy + d), gridPaint);
    }

    // Main axes: +X East, +Y North
    final axisPaint = Paint()
      ..color = Colors.white.withOpacity(0.38)
      ..strokeWidth = 1.4;
    canvas.drawLine(Offset(cx - halfSpanPx, cy), Offset(cx + halfSpanPx, cy), axisPaint);
    canvas.drawLine(Offset(cx, cy - halfSpanPx), Offset(cx, cy + halfSpanPx), axisPaint);

    // Axis labels
    _drawLabel(canvas, '+X (E)', Offset(cx + halfSpanPx - 36, cy + 4), Colors.white70);
    _drawLabel(canvas, '+Y (N)', Offset(cx + 6, cy - halfSpanPx), Colors.white70);

    // Target P in canvas coords (note screen Y is inverted relative to +Y North)
    final px = cx + xMeters * pxPerMeter;
    final py = cy - yMeters * pxPerMeter;

    // Projection dashed lines (x, y)
    final projPaint = Paint()
      ..color = const Color(0xFF38BDF8).withOpacity(0.6)
      ..strokeWidth = 1.2;
    _drawDashedLine(canvas, Offset(px, py), Offset(px, cy), projPaint);
    _drawDashedLine(canvas, Offset(px, py), Offset(cx, py), projPaint);

    // Vector OP
    final vectorPaint = Paint()
      ..color = const Color(0xFF22D3EE)
      ..strokeWidth = 2.4
      ..strokeCap = StrokeCap.round;
    canvas.drawLine(Offset(cx, cy), Offset(px, py), vectorPaint);

    // Origin O(0,0)
    canvas.drawCircle(Offset(cx, cy), 5.5, Paint()..color = const Color(0xFF10B981));
    _drawLabel(canvas, 'O(0,0)', Offset(cx + 6, cy + 6), const Color(0xFF6EE7B7));

    // Target P(x,y)
    canvas.drawCircle(Offset(px, py), 6.0, Paint()..color = const Color(0xFFF43F5E));
    final pLabel = 'P(${xMeters.toStringAsFixed(1)}, ${yMeters.toStringAsFixed(1)})';
    final labelOffset = Offset(
      (px + 8).clamp(8.0, size.width - 105),
      (py - 18).clamp(8.0, size.height - 20),
    );
    _drawLabel(canvas, pLabel, labelOffset, const Color(0xFFFDA4AF));
  }

  void _drawDashedLine(Canvas canvas, Offset p1, Offset p2, Paint paint) {
    final totalLen = (p2 - p1).distance;
    if (totalLen < 1) return;
    const dash = 4.0;
    const gap = 4.0;
    final dir = (p2 - p1) / totalLen;
    var dist = 0.0;
    while (dist < totalLen) {
      final start = p1 + dir * dist;
      final end = p1 + dir * math.min(dist + dash, totalLen);
      canvas.drawLine(start, end, paint);
      dist += dash + gap;
    }
  }

  void _drawLabel(Canvas canvas, String text, Offset offset, Color color) {
    final tp = TextPainter(
      text: TextSpan(
        text: text,
        style: TextStyle(color: color, fontSize: 10.5, fontWeight: FontWeight.w600),
      ),
      textDirection: TextDirection.ltr,
    )..layout();
    tp.paint(canvas, offset);
  }

  @override
  bool shouldRepaint(covariant OxyPlanePainter oldDelegate) {
    return oldDelegate.xMeters != xMeters || oldDelegate.yMeters != yMeters;
  }
}
