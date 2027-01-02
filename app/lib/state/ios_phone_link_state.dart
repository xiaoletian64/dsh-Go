// 手机操控 → 本机连接 (iOS): the pairing record, the developer connection switch, connection
// checks and the developer disk image, through lib/phone/ios_phone_link.dart. The native side
// asks the user every question itself; this only starts each step and shows what came back.

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../phone/ios_phone_link.dart';

/// Null where there is none: everywhere but iOS.
final phoneLinkApiProvider = Provider<PhoneLinkApi?>(
  (ref) => !kIsWeb && defaultTargetPlatform == TargetPlatform.iOS ? PhoneLinkChannel() : null,
);

/// A setup step the page can start.
enum PhoneLinkStep {
  importPairing,
  migratePairing,
  clearPairing,
  enable,
  disable,
  xctestOn,
  xctestOff,
  check,
  downloadDdi,
  mount,
}

class PhoneLinkView {
  const PhoneLinkView({
    this.status,
    this.failure,
    this.failedStep,
    this.failedCheck,
    this.checked = false,
    this.submitting = false,
  });

  /// Null until the first answer, and off iOS (or a build without the native side).
  final PhoneLinkStatus? status;

  /// The last step that didn't work, by its `ERR_PHONE_...` code. Saying no isn't one.
  final String? failure;
  final PhoneLinkStep? failedStep;

  /// A failed step can return before the native side replaces its previous check.
  final DateTime? failedCheck;

  /// Immediate acknowledgement for a reply without lastCheck. A new native
  /// snapshot supersedes it, including when pairing changes clear lastCheck.
  final bool checked;

  /// The picker can take a moment to present before native progress arrives.
  final bool submitting;

  bool get busy => submitting || status?.operationPending == true;
}

final phoneLinkProvider = NotifierProvider<PhoneLinkController, PhoneLinkView>(PhoneLinkController.new);

class PhoneLinkController extends Notifier<PhoneLinkView> {
  PhoneLinkApi? get _api => ref.read(phoneLinkApiProvider);
  int _readVersion = 0;

  @override
  PhoneLinkView build() {
    final api = ref.watch(phoneLinkApiProvider);
    if (api == null) return const PhoneLinkView();
    final sub = api.events.listen(_show, onError: (_) {});
    ref.onDispose(() {
      _readVersion++;
      unawaited(sub.cancel());
    });
    unawaited(refresh());
    return const PhoneLinkView();
  }

  Future<PhoneLinkStatus?> refresh() async {
    final api = _api;
    if (api == null) return null;
    final read = ++_readVersion;
    try {
      final status = await api.status();
      if (read != _readVersion) return null;
      _show(status);
      return status;
    } on Object {
      // No native side (an app built without it): the section stays away.
      return null;
    }
  }

  void _show(PhoneLinkStatus status) {
    if (!ref.mounted) return;
    // A native event supersedes any status query that was already in flight.
    _readVersion++;
    state = PhoneLinkView(
      status: status,
      submitting: state.submitting,
      failure: state.failure,
      failedStep: state.failedStep,
      failedCheck: state.failedCheck,
    );
  }

  /// Starts [step]; the native side asks whatever it needs to. One at a time.
  Future<void> run(PhoneLinkStep step) => _submit(
    (api) => switch (step) {
      PhoneLinkStep.importPairing => api.importPairing(),
      PhoneLinkStep.migratePairing => api.migrateLegacyPairing(),
      PhoneLinkStep.clearPairing => api.clearPairing(),
      PhoneLinkStep.enable => api.setEnabled(true),
      PhoneLinkStep.disable => api.setEnabled(false),
      PhoneLinkStep.xctestOn => api.setXCTestEnabled(true),
      PhoneLinkStep.xctestOff => api.setXCTestEnabled(false),
      PhoneLinkStep.check => api.checkConnection(),
      PhoneLinkStep.downloadDdi => api.downloadDDI(),
      PhoneLinkStep.mount => api.mountDDI(),
    },
    step: step,
  );

  Future<void> _submit(Future<PhoneLinkResult> Function(PhoneLinkApi) call, {PhoneLinkStep? step}) async {
    final api = _api;
    if (api == null || state.busy) return;
    final previousCheck = state.status?.lastCheck;
    _readVersion++;
    state = PhoneLinkView(status: state.status, submitting: true);
    PhoneLinkResult result;
    try {
      result = await call(api);
    } on PlatformException catch (error) {
      result = PhoneLinkResult(false, error.code, null);
    } on MissingPluginException {
      result = const PhoneLinkResult(false, 'ERR_PHONE_NATIVE_UNAVAILABLE', null);
    } catch (_) {
      if (ref.mounted && identical(api, _api)) state = PhoneLinkView(status: state.status);
      rethrow;
    }
    if (!ref.mounted || !identical(api, _api)) return;
    _readVersion++;
    final failed = !result.ok && !result.cancelled;
    state = PhoneLinkView(
      status: result.status ?? state.status,
      failure: failed ? result.code : null,
      failedStep: failed ? step : null,
      failedCheck: failed && step != null && result.status?.lastCheck != previousCheck
          ? result.status?.lastCheck
          : null,
      checked: result.ok && (step == PhoneLinkStep.check || step == PhoneLinkStep.mount),
    );
    if (result.status == null) unawaited(refresh());
  }

  Future<void> cancel() async {
    try {
      await _api?.cancelPreparation();
    } on Object {
      // Nothing under way any more.
    }
  }

  /// The clipboard as it was before text was typed through it. The native side asks first.
  Future<void> restoreClipboard({bool overwriteChanged = false}) =>
      _submit((api) => api.restoreClipboard(overwriteChanged: overwriteChanged));

  Future<void> discardClipboard() => _submit((api) => api.discardSavedClipboard());
}
