// The same oriented pixel coordinates drive both the preview and the export.
import 'dart:math' as math;
import 'dart:ui';

enum CropRatio {
  square(1, 1),
  fourThree(4, 3),
  widescreen(16, 9);

  const CropRatio(this.w, this.h);
  final int w;
  final int h;

  String get label => '$w:$h';

  Rect centered(Size image) => _fit(image, image.center(Offset.zero), 0, 0, double.infinity);

  // Keep the opposite corner fixed. A side handle instead keeps the midpoint
  // of the opposite edge fixed, expanding in both perpendicular directions.
  Rect resize(Rect start, Size image, int x, int y, Offset change) {
    final anchor = start.center - Offset(x * start.width / 2, y * start.height / 2);
    final delta = (x * change.dx * w + y * change.dy * h) / (x.abs() * w * w + y.abs() * h * h);
    return _fit(image, anchor, x, y, start.width / w + delta);
  }

  Rect _fit(Size image, Offset anchor, int x, int y, double units) {
    double span(double a, double length, int side) => switch (side) {
      -1 => a,
      1 => length - a,
      _ => 2 * math.min(a, length - a),
    };
    final max = math.min(span(anchor.dx, image.width, x) / w, span(anchor.dy, image.height, y) / h);
    // Whole multiples keep the ratio exact. Tiny sources may not fit even one.
    final scale = max < 1 ? max : units.clamp(1.0, max.floorToDouble()).roundToDouble();
    final width = math.max(1.0, (w * scale).roundToDouble());
    final height = math.max(1.0, (h * scale).roundToDouble());
    return Rect.fromLTWH(
      (anchor.dx - width * (1 - x) / 2).roundToDouble(),
      (anchor.dy - height * (1 - y) / 2).roundToDouble(),
      width,
      height,
    );
  }
}

Rect dragCropFrame(Rect start, Size image, int x, int y, Offset change, CropRatio? ratio) {
  final dx = change.dx.roundToDouble();
  final dy = change.dy.roundToDouble();
  if (x == 0 && y == 0) {
    return start.shift(
      Offset(dx.clamp(-start.left, image.width - start.right), dy.clamp(-start.top, image.height - start.bottom)),
    );
  }
  if (ratio != null) return ratio.resize(start, image, x, y, change);
  return Rect.fromLTRB(
    x < 0 ? (start.left + dx).clamp(0.0, start.right - 1) : start.left,
    y < 0 ? (start.top + dy).clamp(0.0, start.bottom - 1) : start.top,
    x > 0 ? (start.right + dx).clamp(start.left + 1, image.width) : start.right,
    y > 0 ? (start.bottom + dy).clamp(start.top + 1, image.height) : start.bottom,
  );
}
