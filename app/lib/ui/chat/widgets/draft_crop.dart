// Cropping edits only a draft copy. The frame is in oriented image pixels,
// so changing the layout while editing doesn't change the selected region.
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';

import '../../../l10n/l10n.dart';
import '../../../state/attachments.dart';
import '../../theme/app_icons.dart';
import 'crop_frame.dart';

class DraftCrop extends StatefulWidget {
  const DraftCrop({super.key, required this.source, this.onRetake});
  final DraftAttachment source;

  /// Only a new camera capture can be retaken or accepted as-is.
  final VoidCallback? onRetake;

  @override
  State<DraftCrop> createState() => _DraftCropState();
}

class _DraftCropState extends State<DraftCrop> {
  ui.Image? _picture;
  bool _busy = false;
  bool _failed = false;
  bool _animated = false;
  bool _mark = false;
  int _turns = 0;
  CropRatio? _ratio;
  late Rect _frame;
  late Rect _start;
  late Offset _down;
  late int _x, _y;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    ui.Codec? codec;
    try {
      codec = await ui.instantiateImageCodecWithSize(
        await ui.ImmutableBuffer.fromUint8List(widget.source.bytes),
        getTargetSize: (w, h) {
          final scale = math.min(1.0, DeviceAttachmentPicker.maxSide / math.max(w, h));
          return ui.TargetImageSize(width: math.max(1, (w * scale).round()), height: math.max(1, (h * scale).round()));
        },
      );
      if (codec.frameCount > 1) {
        if (mounted) setState(() => _animated = true);
        return;
      }
      final picture = (await codec.getNextFrame()).image;
      if (!mounted) return picture.dispose();
      setState(() {
        _picture = picture;
        _frame = Rect.fromLTWH(0, 0, picture.width.toDouble(), picture.height.toDouble());
      });
    } catch (_) {
      if (mounted) setState(() => _failed = true);
    } finally {
      codec?.dispose();
    }
  }

  @override
  void dispose() {
    _picture?.dispose();
    super.dispose();
  }

  Size get _size {
    final size = Size(_picture!.width.toDouble(), _picture!.height.toDouble());
    return _turns.isOdd ? size.flipped : size;
  }

  bool get _untouched => !_mark && _turns == 0 && (_picture == null || _frame == (Offset.zero & _size));

  void _rotate() => setState(() {
    // Keep the same subject selected as the photo turns underneath the handles.
    _frame = Rect.fromLTWH(_size.height - _frame.bottom, _frame.left, _frame.height, _frame.width);
    _turns = (_turns + 1) % 4;
    if (_ratio != CropRatio.square) _ratio = null;
  });

  Future<void> _save() async {
    if (_untouched) {
      Navigator.pop(context, widget.onRetake != null ? widget.source : null);
      return;
    }
    final picture = _picture!;
    final full = Offset.zero & _size;
    setState(() => _busy = true);
    final recorder = ui.PictureRecorder();
    final output = _mark ? full : _frame;
    final canvas = Canvas(recorder)
      ..save()
      ..translate(full.center.dx - output.left, full.center.dy - output.top)
      ..rotate(_turns * math.pi / 2)
      ..drawImage(picture, Offset(-picture.width / 2, -picture.height / 2), Paint())
      ..restore();
    if (_mark) _paintMark(canvas, _frame, full.size);
    final drawing = recorder.endRecording();
    ui.Image? cropped;
    try {
      cropped = await drawing.toImage(output.width.toInt(), output.height.toInt());
      final png = await cropped.toByteData(format: ui.ImageByteFormat.png);
      if (!mounted || ModalRoute.isCurrentOf(context) != true) return;
      if (png == null) throw StateError('PNG');
      final name = widget.source.name;
      final dot = name.lastIndexOf('.');
      final base = dot > 0 ? name.substring(0, dot) : name;
      Navigator.pop(context, DraftAttachment.sniff('$base.png', png.buffer.asUint8List()));
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(context.l10n.commonSaveFailedRetry)));
      }
    } finally {
      cropped?.dispose();
      drawing.dispose();
      if (mounted) setState(() => _busy = false);
    }
  }

  Widget _editor(ui.Image image) => LayoutBuilder(
    builder: (context, constraints) {
      final size = _size;
      final fitted = applyBoxFit(BoxFit.contain, size, constraints.biggest).destination;
      final scale = fitted.width / size.width;
      int edge(double point, double low, double high) {
        final hit = math.min(22 / scale, (high - low) / 3);
        return point < low + hit
            ? -1
            : point > high - hit
            ? 1
            : 0;
      }

      return Center(
        child: GestureDetector(
          key: const ValueKey('draft-crop'),
          onPanDown: (d) {
            _down = d.localPosition / scale;
            _start = _frame;
            _x = edge(_down.dx, _start.left, _start.right);
            _y = edge(_down.dy, _start.top, _start.bottom);
          },
          onPanUpdate: (d) {
            final move = d.localPosition / scale - _down;
            setState(() => _frame = dragCropFrame(_start, size, _x, _y, move, _ratio));
          },
          child: CustomPaint(
            foregroundPainter: _Guides(Rect.fromPoints(_frame.topLeft * scale, _frame.bottomRight * scale), _mark),
            child: SizedBox.fromSize(
              size: fitted,
              child: RotatedBox(
                quarterTurns: _turns,
                child: RawImage(image: image, fit: BoxFit.contain),
              ),
            ),
          ),
        ),
      );
    },
  );

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final picture = _picture;
    return Scaffold(
      body: SafeArea(
        child: Column(
          children: [
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                TextButton(onPressed: () => Navigator.pop(context), child: Text(l.commonCancel)),
                if (widget.onRetake case final retake?)
                  Flexible(
                    child: TextButton(
                      onPressed: _busy
                          ? null
                          : () {
                              retake();
                              Navigator.pop(context);
                            },
                      child: Text(l.chatPhotoRetake, maxLines: 1, overflow: TextOverflow.ellipsis),
                    ),
                  )
                else
                  Flexible(child: Text(l.commonEdit, maxLines: 1, overflow: TextOverflow.ellipsis)),
                Flexible(
                  child: TextButton(
                    onPressed: _busy || (picture == null && widget.onRetake == null) ? null : _save,
                    child: Text(widget.onRetake != null && _untouched ? l.chatPhotoUseOriginal : l.commonDone),
                  ),
                ),
              ],
            ),
            Expanded(
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: picture == null
                    ? Center(
                        child: _failed || _animated
                            ? Text(_animated ? l.chatCropStaticOnly : l.chatReadImageFailed)
                            : const CircularProgressIndicator(),
                      )
                    : AbsorbPointer(absorbing: _busy, child: _editor(picture)),
              ),
            ),
            if (picture != null) ...[
              Wrap(
                spacing: 6,
                alignment: WrapAlignment.center,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  for (final mark in [false, true])
                    ChoiceChip(
                      label: Text(mark ? l.chatMarkRegion : l.chatCrop),
                      selected: _mark == mark,
                      onSelected: _busy ? null : (_) => setState(() => _mark = mark),
                    ),
                  IconButton(
                    tooltip: l.chatPhotoRotate,
                    onPressed: _busy ? null : _rotate,
                    icon: const Icon(AppIcons.rotatePhoto),
                  ),
                  for (final ratio in [null, ...CropRatio.values])
                    ChoiceChip(
                      label: Text(ratio?.label ?? l.chatCropFree),
                      selected: ratio == _ratio,
                      showCheckmark: false,
                      onSelected: _busy
                          ? null
                          : (_) => setState(() {
                              _ratio = ratio;
                              if (ratio != null) _frame = ratio.centered(_size);
                            }),
                    ),
                ],
              ),
              if (MediaQuery.sizeOf(context).height > 360)
                Padding(
                  padding: const EdgeInsets.all(12),
                  child: Text(_mark ? l.chatMarkRegionHint : l.chatCropHint, textAlign: TextAlign.center),
                ),
            ],
          ],
        ),
      ),
    );
  }
}

// A white outline keeps the red box visible on a dark or red background.
void _paintMark(Canvas canvas, Rect frame, Size image) {
  final width = math.max(2.0, image.shortestSide / 150);
  final paint = Paint()..style = PaintingStyle.stroke;
  canvas.drawRect(
    frame,
    paint
      ..color = Colors.white
      ..strokeWidth = width * 1.7,
  );
  canvas.drawRect(
    frame,
    paint
      ..color = const Color(0xFFFF2424)
      ..strokeWidth = width,
  );
}

class _Guides extends CustomPainter {
  const _Guides(this.frame, this.mark);
  final Rect frame;
  final bool mark;

  @override
  void paint(Canvas canvas, Size size) {
    final border = Paint()..style = PaintingStyle.stroke;
    if (mark) {
      _paintMark(canvas, frame, size);
    } else {
      canvas.drawPath(
        Path()
          ..fillType = PathFillType.evenOdd
          ..addRect(Offset.zero & size)
          ..addRect(frame),
        Paint()..color = Colors.black54,
      );
      canvas.drawRect(
        frame,
        border
          ..color = Colors.black54
          ..strokeWidth = 3,
      );
      canvas.drawRect(
        frame,
        border
          ..color = Colors.white
          ..strokeWidth = 1,
      );
    }
    for (final point in [frame.topLeft, frame.topRight, frame.bottomLeft, frame.bottomRight]) {
      canvas.drawCircle(point, 5, Paint()..color = Colors.white);
      canvas.drawCircle(point, 5, border..color = Colors.black54);
    }
  }

  @override
  bool shouldRepaint(_Guides oldDelegate) => frame != oldDelegate.frame || mark != oldDelegate.mark;
}
