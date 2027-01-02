import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../l10n/l10n.dart';
import '../../performance/performance_state.dart';
import '../../state/phone_state.dart';
import '../common/app_sheet.dart';
import '../common/list_page_row.dart';
import '../theme/theme.dart';

/// Task-specific, opt-in previews shared by phone control and the channel settings.
class PhoneBackgroundPreviewRows extends ConsumerStatefulWidget {
  const PhoneBackgroundPreviewRows({super.key, this.allowLegacy = false});

  // Only the channel settings offer the old module's single selected-task entry.
  final bool allowLegacy;

  @override
  ConsumerState<PhoneBackgroundPreviewRows> createState() => _PhoneBackgroundPreviewRowsState();
}

class _PhoneBackgroundPreviewRowsState extends ConsumerState<PhoneBackgroundPreviewRows> {
  bool _previewOpen = false;

  bool _hasSlots(PhoneStatus status) =>
      status.background.parallelism != null ||
      status.task.backgroundSlot != null ||
      status.tasks.any((task) => task.backgroundSlot != null);

  Iterable<PhoneTaskStatus> _tasks(PhoneStatus status, bool legacy) => (legacy ? [status.task] : status.tasks).where(
    (task) => task.active && task.id != null && task.id! > 0 && (legacy || task.backgroundSlot == true),
  );

  bool _enabled(PhoneBackgroundStatus bg) =>
      bg.previewVersion == 1 && bg.previewEnabled && bg.effectiveMode != PhonePrivilegedMode.off;

  bool _active(PhoneStatus status, int taskId, bool legacy) {
    if (!status.ready || !_enabled(status.background)) return false;
    // Legacy selection can move while its stream is live. A modern holder, however,
    // must never regain visibility just because the next snapshot has no slot data.
    if (!_hasSlots(status)) return legacy;
    return _tasks(status, false).any((task) => task.id == taskId);
  }

  Future<void> _open(int taskId, bool legacy) async {
    if (!mounted || _previewOpen) return;
    final current = ref.read(phoneProvider).status;
    if (!_active(current, taskId, legacy)) return;
    if (legacy && (!current.task.active || current.task.id != taskId)) return;
    _previewOpen = true;
    try {
      await showAppSheet<void>(
        context,
        isScrollControlled: true,
        builder: (_) => Consumer(
          builder: (_, ref, _) => PhoneBackgroundPreviewDialog(
            channel: ref.read(phoneChannelProvider),
            taskId: taskId,
            enabled: ref.watch(phoneProvider.select((s) => _active(s.status, taskId, legacy))),
          ),
        ),
      );
    } finally {
      _previewOpen = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    final status = ref.watch(phoneProvider.select((s) => s.status));
    final legacy = !_hasSlots(status);
    if (!_enabled(status.background) || (legacy && !widget.allowLegacy)) return const SizedBox.shrink();
    final l10n = context.l10n;
    return Column(
      children: [
        for (final task in _tasks(status, legacy))
          ListPageRow(
            key: ValueKey('phone-preview-task-${task.id}'),
            leading: const SizedBox(),
            title: legacy ? l10n.phonePreviewOpen : l10n.phonePreviewTask(task.id!.toString()),
            subtitle: task.app,
            onTap: status.ready ? () => unawaited(_open(task.id!, legacy)) : null,
          ),
      ],
    );
  }
}

/// A fixed, visible dialog surface. It owns decoded images, bypassing ImageCache.
class PhoneBackgroundPreviewDialog extends ConsumerStatefulWidget {
  const PhoneBackgroundPreviewDialog({required this.channel, required this.taskId, this.enabled = true, super.key});

  final PhoneChannel channel;
  final int taskId;
  final bool enabled;

  @override
  ConsumerState<PhoneBackgroundPreviewDialog> createState() => _PhoneBackgroundPreviewDialogState();
}

class _PhoneBackgroundPreviewDialogState extends ConsumerState<PhoneBackgroundPreviewDialog> {
  late final AppLifecycleListener _lifecycle;
  StreamSubscription<PhonePreviewFrame?>? _subscription;
  Future<void> _transition = Future.value();
  bool _resumed = false;
  bool _routeCurrent = false;
  bool _visible = false;
  int _epoch = 0;
  int _imageRevision = 0;
  int _nativeGeneration = -1;
  int _nativeSequence = -1;
  String _state = 'waiting';
  ui.Image? _image;
  PhonePreviewFrame? _pending;
  bool _decoding = false;

  @override
  void initState() {
    super.initState();
    _resumed = WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed;
    _lifecycle = AppLifecycleListener(onStateChange: (state) {
      _resumed = state == AppLifecycleState.resumed;
      _syncVisibility();
    });
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // ModalRoute.of establishes a dependency on isCurrent; a covering route stops capture.
    _routeCurrent = ModalRoute.of(context)?.isCurrent == true;
    _syncVisibility();
  }

  @override
  void didUpdateWidget(PhoneBackgroundPreviewDialog oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.enabled != widget.enabled) _syncVisibility();
  }

  void _clearImage() {
    _imageRevision++;
    _pending = null;
    final old = _image;
    _image = null;
    old?.dispose();
  }

  Future<void> _cancelSubscription() async {
    final old = _subscription;
    _subscription = null;
    try {
      await old?.cancel();
    } on MissingPluginException {
      // A detached native engine has no remaining consumer to remove.
    } on PlatformException {
      // Native task/engine retirement also clears its preview consumer.
    }
  }

  void _syncVisibility() {
    final visible = widget.enabled && _resumed && _routeCurrent;
    if (_visible == visible) return;
    _visible = visible;
    final epoch = ++_epoch;
    _clearImage();
    _nativeGeneration = -1;
    _nativeSequence = -1;
    setState(() => _state = 'waiting');
    // Wait for the old EventChannel cancel before listening again on the same channel.
    _transition = _transition.then((_) async {
      await _cancelSubscription();
      if (!mounted || !_visible || _epoch != epoch) return;
      void clear(String state) {
        if (!mounted || !_visible || _epoch != epoch) return;
        _clearImage();
        setState(() => _state = state);
      }

      _subscription = widget.channel
          .previewFrames(widget.taskId)
          .listen(
            (frame) {
              if (mounted && _visible && _epoch == epoch) _receive(frame);
            },
            onError: (Object _) => clear('unavailable'),
            onDone: () => clear('off'),
          );
    });
  }

  void _receive(PhonePreviewFrame? frame) {
    if (frame == null) {
      _clearImage();
      setState(() => _state = 'unavailable');
      return;
    }
    if (frame.taskId != widget.taskId || frame.generation < _nativeGeneration ||
        frame.generation == _nativeGeneration && frame.sequence <= _nativeSequence) {
      return;
    }
    if (frame.generation != _nativeGeneration) {
      _clearImage();
      setState(() => _state = 'waiting');
    }
    _nativeGeneration = frame.generation;
    _nativeSequence = frame.sequence;
    if (frame.state != 'frame') {
      _clearImage();
      setState(() {
        _state = switch (frame.reason) {
          'blackFrame' || 'frameTooLarge' || 'captureFailed' => frame.reason!,
          _ => frame.state,
        };
      });
      return;
    }
    _pending = frame; // one latest pending frame; a slow decoder never accumulates a queue
    unawaited(_decodeLatest());
  }

  Future<void> _decodeLatest() async {
    if (_decoding) return;
    _decoding = true;
    try {
      while (_pending != null) {
        final frame = _pending!;
        _pending = null;
        final epoch = _epoch;
        final revision = _imageRevision;
        ui.Codec? codec;
        ui.Image? decoded;
        try {
          codec = await ui.instantiateImageCodec(frame.imageBytes!, targetWidth: frame.width,
              targetHeight: frame.height, allowUpscaling: false);
          decoded = (await codec.getNextFrame()).image;
        } catch (_) {
          // No exception details or image bytes enter logs or diagnostics.
          if (mounted && _visible && _epoch == epoch && _imageRevision == revision && _pending == null) {
            _clearImage();
            setState(() => _state = 'unavailable');
          }
        } finally {
          codec?.dispose();
        }
        if (decoded == null) continue;
        if (!mounted || !_visible || _epoch != epoch || _imageRevision != revision) {
          decoded.dispose();
          continue;
        }
        final old = _image;
        setState(() { _image = decoded; _state = 'frame'; });
        old?.dispose();
      }
    } finally {
      _decoding = false;
    }
  }

  @override
  void dispose() {
    _visible = false;
    _epoch++;
    _clearImage();
    _lifecycle.dispose();
    _transition = _transition.then((_) => _cancelSubscription());
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (_image != null) ref.watch(taskScreenProvider);
    final l10n = context.l10n;
    return SafeArea(
      top: false,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SheetHeader(l10n.phonePreviewTitle),
          SizedBox(
            height: MediaQuery.sizeOf(context).height * 0.55,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(kSheetGutter, 0, kSheetGutter, 20),
              child: _image != null
                  ? InteractiveViewer(
                      minScale: 1,
                      child: IgnorePointer(
                        child: RawImage(image: _image, fit: BoxFit.contain, filterQuality: FilterQuality.medium),
                      ),
                    )
                  : Center(
                      child: Text(
                        switch (widget.enabled ? _state : 'off') {
                          'off' => l10n.phonePreviewOff,
                          'inUse' => l10n.phonePreviewInUse,
                          'protected' => l10n.phonePreviewProtected,
                          'unavailable' => l10n.phonePreviewUnavailable,
                          'blackFrame' => l10n.phonePreviewBlackFrame,
                          'frameTooLarge' => l10n.phonePreviewFrameTooLarge,
                          'captureFailed' => l10n.phonePreviewCaptureFailed,
                          _ => l10n.phonePreviewWaiting,
                        },
                        textAlign: TextAlign.center,
                        style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                          color: DshColors.of(context).textTertiary,
                        ),
                      ),
                    ),
            ),
          ),
        ],
      ),
    );
  }
}
