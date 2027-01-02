import 'dart:math' as math;

import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';

part 'bot_shapes.g.dart';

/// DS Bot's still poses. Keep one path per character, independent of size,
/// bot ID or theme. The eyes are holes so they also work over a tinted row.
class _Character {
  _Character(this.contours, this.eyes, {this.marking});

  final List<List<double>> contours;
  final List<(double, double, double, double, double)> eyes;
  final List<double>? marking;

  static Path _polygon(List<double> xy) =>
      Path()..addPolygon([for (var i = 0; i < xy.length; i += 2) Offset(xy[i], xy[i + 1])], true);

  late final Path body = _body();
  late final Path? accent = marking == null ? null : _polygon(marking!);

  Path _body() {
    final outline = Path()..fillType = PathFillType.evenOdd;
    for (final polygon in contours) {
      outline.addPath(_polygon(polygon), Offset.zero);
    }
    final cutouts = Path();
    for (final (x, y, width, height, tilt) in eyes) {
      final box = Rect.fromCenter(center: Offset.zero, width: width, height: height);
      final eye = Path()..addRRect(RRect.fromRectAndRadius(box, Radius.circular(width / 2)));
      cutouts.addPath(eye, Offset(x, y), matrix4: Matrix4.rotationZ(tilt * math.pi / 180).storage);
    }
    return Path.combine(PathOperation.difference, outline, cutouts);
  }
}

class BotCharacter extends CustomPainter {
  BotCharacter(DsBot bot, this.color) : shape = _shapeOf(bot);

  final String shape;
  final Color color;

  static String _shapeOf(DsBot bot) {
    final id = _aliases[bot.shape] ?? bot.shape;
    if (id != null && _characters.containsKey(id)) return id;
    return dsBotDefaultShape(bot.id);
  }

  @override
  void paint(Canvas canvas, Size size) {
    final character = _characters[shape]!;
    canvas.save();
    canvas.scale(size.shortestSide / 100);
    canvas.drawPath(character.body, Paint()..color = color);
    if (character.accent case final accent?) canvas.drawPath(accent, Paint()..color = Colors.white);
    canvas.restore();
  }

  @override
  bool shouldRepaint(BotCharacter oldDelegate) => oldDelegate.shape != shape || oldDelegate.color != color;
}
