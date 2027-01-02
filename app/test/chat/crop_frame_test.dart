import 'dart:ui';

import 'package:dsh_app/ui/chat/widgets/crop_frame.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  for (final ratio in CropRatio.values) {
    test('${ratio.label} remains locked at every handle and image edge', () {
      const size = Size(773, 1225);
      final initial = ratio.centered(size);
      for (final x in [-1, 0, 1]) {
        for (final y in [-1, 0, 1]) {
          for (final move in const [Offset(-167.1, 91.7), Offset(2000, 2000), Offset(-2000, -2000)]) {
            final r = dragCropFrame(initial, size, x, y, move, ratio);
            expect(r.width * ratio.h, r.height * ratio.w);
            expect(r.width, isPositive);
            expect(r.height, isPositive);
            expect(r.intersect(Offset.zero & size), r);
            if (x != 0) expect(x < 0 ? r.right : r.left, x < 0 ? initial.right : initial.left);
            if (y != 0) expect(y < 0 ? r.bottom : r.top, y < 0 ? initial.bottom : initial.top);
          }
        }
      }
    });
    test('${ratio.label} never makes a very small capture empty', () {
      const size = Size(4, 2);
      final initial = ratio.centered(size);
      final result = dragCropFrame(initial, size, -1, -1, const Offset(4, 2), ratio);
      expect(result.isEmpty, isFalse);
      expect(result.intersect(Offset.zero & size), result);
    });
  }
}
