import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../feel/feel.dart';
import '../../l10n/l10n.dart';
import '../../phone/adb_port.dart';
import '../../phone/android_shell_channel.dart';
import '../../state/phone_state.dart';
import '../../state/root_state.dart';
import '../common/app_sheet.dart';
import '../common/list_page_row.dart';
import '../common/risk_notice.dart';
import '../shell/page_frame.dart';
import '../theme/app_icons.dart';
import 'phone_form_sheet.dart';
import 'phone_widgets.dart';

String androidShellErrorText(L10n l10n, String code, {AndroidShellBackend? backend}) => switch (code) {
  'disabled' => l10n.androidShellErrorDisabled,
  'stopped' => l10n.androidShellErrorStopped,
  'notConnected' => l10n.androidShellErrorNotConnected,
  'shizukuMissing' => l10n.androidShellErrorShizukuMissing,
  'shizukuStopped' => l10n.androidShellErrorShizukuStopped,
  'shizukuBindTimeout' => l10n.androidShellErrorShizukuBindTimeout,
  'shizukuRequestFailed' => l10n.androidShellErrorShizukuRequestFailed,
  'permissionRequired' => l10n.androidShellErrorPermissionRequired,
  'adbNotPaired' => l10n.androidShellErrorAdbNotPaired,
  'connectFailed' when backend == AndroidShellBackend.adb => l10n.androidShellErrorConnectFailed,
  'connectFailed' => l10n.androidShellErrorServiceConnectFailed,
  'identityChanged' => l10n.androidShellErrorIdentityChanged,
  'helperStartFailed' => l10n.androidShellErrorHelperStartFailed,
  'busy' => l10n.androidShellErrorBusy,
  'invalidArguments' => l10n.androidShellErrorInvalidArguments,
  'cancelled' => l10n.androidShellErrorCancelled,
  'timeout' || 'rootTimeout' => l10n.androidShellErrorTimeout,
  'confirmationDenied' => l10n.androidShellErrorConfirmationDenied,
  'confirmationTimeout' => l10n.androidShellErrorConfirmationTimeout,
  'cleanupFailed' when backend == AndroidShellBackend.shizuku => l10n.androidShellErrorShizukuCleanup,
  'cleanupFailed' => l10n.androidShellErrorCleanupFailed,
  'locked' => l10n.androidShellErrorLocked,
  'confirmationUnavailable' => l10n.androidShellErrorConfirmationUnavailable,
  'transportLost' => l10n.androidShellErrorTransportLost,
  'protocolMismatch' => l10n.androidShellErrorProtocolMismatch,
  'nativeUnavailable' => l10n.androidShellErrorNativeUnavailable,
  'invalidResponse' => l10n.androidShellErrorInvalidResponse,
  'stopFailed' => l10n.androidShellErrorStopFailed,
  'rootPluginRequired' => l10n.androidShellErrorRootPluginRequired,
  'rootCancelled' => l10n.androidShellErrorRootCancelled,
  'rootStartFailed' => l10n.androidShellErrorRootStartFailed,
  _ => l10n.androidShellErrorUnknown,
};

/// Setup is separate from screen control; only its master switch gates enabling.
class AndroidShellPage extends ConsumerStatefulWidget {
  const AndroidShellPage({super.key, this.forAccessibilityRestore = false});

  final bool forAccessibilityRestore;

  @override
  ConsumerState<AndroidShellPage> createState() => _AndroidShellPageState();
}

class _AndroidShellPageState extends ConsumerState<AndroidShellPage> {
  static const _channel = AndroidShellChannel();
  static const _margin = EdgeInsets.fromLTRB(16, 12, 16, 12);

  late final AppLifecycleListener _lifecycle;
  AndroidShellStatus _status = const AndroidShellStatus();
  bool _loading = true;
  bool _busy = false;
  bool _stopping = false;
  ({String code, AndroidShellBackend? connection})? _failure;
  int _read = 0;
  int _operation = 0;

  @override
  void initState() {
    super.initState();
    _lifecycle = AppLifecycleListener(
      onResume: () {
        unawaited(ref.read(phoneProvider.notifier).refreshStatus());
        unawaited(_refresh());
      },
    );
    unawaited(_refresh());
  }

  @override
  void dispose() {
    _lifecycle.dispose();
    super.dispose();
  }

  Future<void> _refresh() async {
    final read = ++_read;
    final status = await _channel.status();
    if (!mounted || read != _read) return;
    setState(() {
      _status = status;
      _loading = false;
      final failure = _failure;
      if (failure == null || !status.supported) return;
      if (status.shizuku.granted && (failure.code == 'permissionRequired' || failure.code == 'shizukuRequestFailed')) {
        _failure = null;
      }
      // A setup warning belongs to the channel that failed. Once the
      // native status owns that warning it also owns clearing it on recovery.
      if (failure.connection != null &&
          (failure.connection != status.backend || status.ready || status.reasonCode == failure.code)) {
        _failure = null;
      }
    });
  }

  Future<void> _run(Future<AndroidShellResult> Function() action, {bool channelSetup = false}) async {
    if (_busy || _stopping || !_status.supported) return;
    final connection = channelSetup ? _status.backend : null;
    final operation = ++_operation;
    setState(() {
      _busy = true;
      _failure = null;
    });
    try {
      final result = await action();
      if (!mounted || operation != _operation) return;
      if (!result.ok) {
        setState(() => _failure = (code: result.errorCode ?? 'invalidResponse', connection: connection));
      }
      await _refresh();
    } finally {
      if (mounted && operation == _operation) setState(() => _busy = false);
    }
  }

  Future<bool> _confirmSelection(RiskNotice notice) async {
    final before = _status;
    if (!await confirmRisk(context, notice) || !mounted) return false;
    // Returning from system settings can change what the open sheet refers to.
    return _status.supported && _status.backend == before.backend && _status.enabled == before.enabled;
  }

  Future<void> _toggle(bool enabled) => _run(() async {
    if (enabled) {
      final l10n = context.l10n;
      final accepted = await _confirmSelection(
        _status.backend == AndroidShellBackend.root
            ? RiskNotices.androidShellRoot
            : RiskNotice(
                id: 'phone.android-shell.enable',
                level: RiskLevel.high,
                title: l10n.androidShellRiskTitle,
                body: l10n.androidShellRiskBody,
                action: l10n.androidShellRiskAction,
              ),
      );
      if (!accepted) return const AndroidShellResult(true);
      final phone = ref.read(phoneProvider);
      if (!phone.loaded || !phone.status.ready || !phone.status.enabled) {
        return const AndroidShellResult(false, errorCode: 'disabled');
      }
    }
    // Turning off a Root selection left behind by a removed plugin falls back
    // to Shizuku so the switch always shuts cleanly even while Root is locked.
    final rootUnlocked = ref.read(localRootUnlockedProvider) && _status.root.available;
    final backend = !enabled && _status.backend == AndroidShellBackend.root && !rootUnlocked
        ? AndroidShellBackend.shizuku
        : _status.backend;
    return _channel.configure(enabled: enabled, backend: backend);
  });

  /// Root runs every command as UID 0: switching to it is confirmed each time.
  Future<void> _selectBackend(AndroidShellBackend backend) => _run(() async {
    if (backend == AndroidShellBackend.root) {
      final accepted = await _confirmSelection(RiskNotices.androidShellRoot);
      if (!accepted) return const AndroidShellResult(true);
    }
    return _channel.configure(enabled: _status.enabled, backend: backend);
  });

  Future<void> _authorize() => _run(
    () async => AndroidShellResult(await _channel.requestPermission(), errorCode: 'shizukuRequestFailed'),
    channelSetup: true,
  );

  Future<void> _adbInput({required bool pairing}) async {
    if (_busy || _stopping) return;
    final input = await showAppSheet<_AdbInput>(
      context,
      isScrollControlled: true,
      builder: (_) => _AdbInputSheet(pairing: pairing),
    );
    if (input == null || !mounted || _status.backend != AndroidShellBackend.adb) return;
    if (pairing) {
      await _run(() => _channel.pair(input.code!, port: input.port), channelSetup: true);
    } else if (_status.enabled && _status.adb.paired && !_status.ready) {
      await _run(() => _channel.connect(port: input.port), channelSetup: true);
    }
  }

  /// Stop remains available while a pairing/connection request is pending.
  Future<void> _stop() async {
    if (_stopping) return;
    final operation = ++_operation;
    setState(() {
      _stopping = true;
      _failure = null;
    });
    try {
      final stopped = await _channel.stop();
      if (!mounted || operation != _operation) return;
      if (!stopped) setState(() => _failure = (code: 'stopFailed', connection: null));
      await _refresh();
    } finally {
      if (mounted && operation == _operation) {
        setState(() {
          _stopping = false;
          _busy = false;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    ref.watch(phoneSettingsObservingProvider);
    // A Root plugin enabled, disabled or removed: the native side changed
    // what it offers (and may have dropped a Root link) — read it again.
    ref.listen(localRootUnlockedProvider, (_, _) => unawaited(_refresh()));
    final l10n = context.l10n;
    final phone = ref.watch(phoneProvider);
    final canSetup = !_loading && _status.supported && !_busy && !_stopping;
    final canEnable = canSetup && phone.loaded && phone.status.ready && phone.status.enabled;
    final reasonCode = _status.reasonCode;
    final timeout = _status.limits['maxTimeoutMs'];
    final output = _status.limits['maxOutputBytes'];
    final backend = _status.backend;
    final shizuku = backend == AndroidShellBackend.shizuku;
    final rootUnlocked = ref.watch(localRootUnlockedProvider);
    // Root is offered only while unlocked; a Root selection left behind by a
    // removed plugin shows why it stopped and switches back from here.
    final backends = [
      AndroidShellBackend.shizuku,
      AndroidShellBackend.adb,
      if (rootUnlocked && _status.root.available) AndroidShellBackend.root,
    ];
    final setUp = switch (backend) {
      AndroidShellBackend.shizuku => _status.shizuku.granted,
      AndroidShellBackend.adb => _status.adb.paired,
      AndroidShellBackend.root => rootUnlocked && _status.root.available,
    };
    final authorize = ListPageRow(
      key: const ValueKey('android-shell-authorize'),
      title: l10n.androidShellAuthorize,
      titleMaxLines: 2,
      subtitle: !_status.shizuku.installed
          ? l10n.androidShellErrorShizukuMissing
          : !_status.shizuku.running
          ? l10n.androidShellErrorShizukuStopped
          : null,
      subtitleMaxLines: 3,
      onTap: canSetup ? () => unawaited(_authorize()) : null,
    );
    final pairing = [
      ListPageRow(
        key: const ValueKey('android-shell-start-pairing'),
        title: l10n.androidShellStartPairing,
        titleMaxLines: 2,
        onTap: canSetup ? () => unawaited(_run(_channel.startPairing, channelSetup: true)) : null,
      ),
      ListPageRow(
        key: const ValueKey('android-shell-pair'),
        title: l10n.androidShellPair,
        onTap: canSetup ? () => unawaited(_adbInput(pairing: true)) : null,
      ),
    ];
    return AppPage.list(
      title: l10n.androidShellTitle,
      children: [
        if (widget.forAccessibilityRestore) PhoneNote(text: l10n.a11yRestoreIndependentSetup),
        PhoneNote(tone: NoteTone.warn, text: l10n.androidShellConfirmationNote),
        if (!phone.status.enabled) PhoneNote(text: l10n.androidShellMasterOff),
        ListPageCard(
          margin: _margin,
          children: [
            ListPageRow(
              icon: AppIcons.terminal,
              title: l10n.androidShellEnable,
              titleMaxLines: 2,
              trailing: Switch(
                key: const ValueKey('android-shell-enable'),
                value: _status.enabled,
                onChanged: feelToggle(
                  canEnable || (canSetup && _status.enabled) ? (value) => unawaited(_toggle(value)) : null,
                ),
              ),
            ),
            ListPageRow(
              title: l10n.androidShellStatus,
              subtitle: _loading
                  ? l10n.phoneNotReadyYet
                  : !_status.supported
                  ? androidShellErrorText(l10n, reasonCode ?? 'invalidResponse', backend: backend)
                  : reasonCode != null
                  ? androidShellErrorText(l10n, reasonCode, backend: backend)
                  : !_status.enabled
                  ? l10n.androidShellErrorDisabled
                  : _status.ready
                  ? l10n.androidShellReady
                  : l10n.androidShellErrorNotConnected,
              subtitleMaxLines: 6,
            ),
            ListPageRow(title: l10n.androidShellRefresh, onTap: _loading ? null : () => unawaited(_refresh())),
          ],
        ),
        if (_failure case final failure?)
          PhoneNote(
            key: const ValueKey('android-shell-operation-error'),
            tone: NoteTone.warn,
            text: androidShellErrorText(l10n, failure.code, backend: failure.connection ?? backend),
          ),
        ListPageCard(
          margin: _margin,
          title: l10n.androidShellBackend,
          children: [
            for (final option in backends)
              Semantics(
                selected: backend == option,
                inMutuallyExclusiveGroup: true,
                child: ListPageRow(
                  key: ValueKey('android-shell-backend-${option.name}'),
                  leading: Icon(backend == option ? AppIcons.radioOn : AppIcons.radioOff),
                  title: switch (option) {
                    AndroidShellBackend.shizuku => 'Shizuku',
                    AndroidShellBackend.adb => l10n.androidShellAdb,
                    AndroidShellBackend.root => l10n.androidShellRootBackend,
                  },
                  onTap: !canSetup || backend == option ? null : () => unawaited(_selectBackend(option)),
                ),
              ),
          ],
        ),
        if (backend == AndroidShellBackend.root && !setUp)
          PhoneNote(
            key: const ValueKey('android-shell-root-locked'),
            tone: NoteTone.warn,
            text: l10n.androidShellErrorRootPluginRequired,
          ),
        if (shizuku && !_status.shizuku.granted)
          ListPageCard(margin: _margin, children: [authorize])
        else if (backend == AndroidShellBackend.adb && !_status.adb.paired)
          ListPageCard(margin: _margin, children: pairing),
        if (!_status.ready && setUp)
          ListPageCard(
            margin: _margin,
            children: [
              ListPageRow(
                key: ValueKey(switch (backend) {
                  AndroidShellBackend.shizuku => 'android-shell-connect-shizuku',
                  AndroidShellBackend.adb => 'android-shell-connect',
                  AndroidShellBackend.root => 'android-shell-connect-root',
                }),
                title: switch (backend) {
                  AndroidShellBackend.shizuku => l10n.androidShellConnectChannel,
                  AndroidShellBackend.adb => l10n.androidShellConnect,
                  AndroidShellBackend.root => l10n.androidShellConnectRoot,
                },
                titleMaxLines: 2,
                subtitle: !_status.enabled ? l10n.androidShellErrorDisabled : null,
                onTap: canSetup && _status.enabled
                    ? () => unawaited(
                        backend == AndroidShellBackend.adb
                            ? _adbInput(pairing: false)
                            : _run(_channel.connect, channelSetup: true),
                      )
                    : null,
              ),
            ],
          ),
        ListPageCard(
          margin: _margin,
          children: [
            ListPageRow(
              key: const ValueKey('android-shell-stop'),
              icon: AppIcons.stop,
              title: l10n.androidShellStop,
              titleMaxLines: 2,
              danger: true,
              onTap: _loading || _stopping ? null : () => unawaited(_stop()),
            ),
          ],
        ),
        PhoneOptionsFold(
          key: const ValueKey('android-shell-details'),
          title: l10n.androidShellDetails,
          children: [
            ListPageCard(
              margin: _margin,
              children: [
                ListPageRow(
                  key: const ValueKey('android-shell-uid'),
                  title: l10n.androidShellUid,
                  value: _status.uid?.toString() ?? l10n.androidShellUidUnknown,
                ),
                if (timeout != null && output != null)
                  ListPageRow(title: l10n.androidShellLimits(timeout ~/ 1000, output), titleMaxLines: 3),
                if (reasonCode != null)
                  ListPageRow(
                    key: const ValueKey('android-shell-reason'),
                    title: l10n.androidShellErrorCode(reasonCode),
                    titleMaxLines: 3,
                  ),
                if (_failure?.code case final code?)
                  ListPageRow(title: l10n.androidShellErrorCode(code), titleMaxLines: 3),
                ...switch (backend) {
                  AndroidShellBackend.shizuku => [
                    _fact(l10n.androidShellInstalled, _status.shizuku.installed),
                    _fact(l10n.androidShellRunning, _status.shizuku.running),
                    _fact(l10n.androidShellGranted, _status.shizuku.granted),
                    if (_status.shizuku.granted) authorize,
                  ],
                  AndroidShellBackend.adb => [
                    _fact(l10n.androidShellPaired, _status.adb.paired),
                    _fact(l10n.androidShellConnected, _status.adb.connected),
                    if (_status.adb.paired) ...pairing,
                  ],
                  AndroidShellBackend.root => [
                    _fact(l10n.androidShellRootAvailable, setUp),
                    _fact(l10n.androidShellConnected, _status.root.connected),
                  ],
                },
              ],
            ),
            PageFootnote(
              [
                switch (backend) {
                  AndroidShellBackend.shizuku => l10n.androidShellShizukuHint,
                  AndroidShellBackend.adb => l10n.androidShellAdbHint,
                  AndroidShellBackend.root => l10n.androidShellRootHint,
                },
                if (backend == AndroidShellBackend.adb) l10n.androidShellPairingGuide,
                l10n.androidShellStopHint,
              ].join('\n\n'),
            ),
          ],
        ),
      ],
    );
  }

  Widget _fact(String title, bool ready) => ListPageRow(
    title: title,
    titleMaxLines: 2,
    value: ready ? context.l10n.phoneReady : context.l10n.phoneNotReadyYet,
  );
}

class _AdbInput {
  const _AdbInput({this.code, this.port});

  final String? code;
  final int? port;
}

/// Pairing and connection use separate short-lived forms and port controllers.
class _AdbInputSheet extends StatefulWidget {
  const _AdbInputSheet({required this.pairing});

  final bool pairing;

  @override
  State<_AdbInputSheet> createState() => _AdbInputSheetState();
}

class _AdbInputSheetState extends State<_AdbInputSheet> {
  final _code = TextEditingController();
  final _port = TextEditingController();

  @override
  void dispose() {
    _code.clear();
    _code.dispose();
    _port.dispose();
    super.dispose();
  }

  _AdbInput? _readInput() {
    final portText = _port.text.trim();
    final port = parseLocalAdbPort(portText);
    if (portText.isNotEmpty && port == null) return null;
    if (widget.pairing && !RegExp(r'^[0-9]{6}$').hasMatch(_code.text)) return null;
    return _AdbInput(code: widget.pairing ? _code.text : null, port: port);
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    return PhoneFormSheet(
      title: widget.pairing ? l10n.androidShellPair : l10n.androidShellConnect,
      hint: widget.pairing ? l10n.phoneAdbMissingCodeHint : null,
      fields: [if (widget.pairing) _code, _port],
      action: widget.pairing ? l10n.androidShellPairSubmit : l10n.androidShellConnect,
      actionKey: const ValueKey('android-shell-adb-submit'),
      onSubmit: _readInput() == null
          ? null
          : () {
              // Input may change after this button was built but before the next frame.
              final input = _readInput();
              if (input == null) return;
              _code.clear();
              Navigator.pop(context, input);
            },
      children: [
        if (widget.pairing)
          TextField(
            key: const ValueKey('android-shell-pair-code'),
            controller: _code,
            autofocus: true,
            keyboardType: TextInputType.number,
            obscureText: true,
            autocorrect: false,
            enableSuggestions: false,
            enableIMEPersonalizedLearning: false,
            maxLength: 6,
            inputFormatters: [FilteringTextInputFormatter.digitsOnly],
            decoration: InputDecoration(labelText: l10n.androidShellPairCode, counterText: ''),
            onChanged: (_) => setState(() {}),
          ),
        TextField(
          key: ValueKey(widget.pairing ? 'android-shell-pair-port' : 'android-shell-connect-port'),
          controller: _port,
          autofocus: !widget.pairing,
          keyboardType: TextInputType.number,
          decoration: InputDecoration(
            labelText: widget.pairing ? l10n.androidShellPairPort : l10n.androidShellConnectPort,
            helperText: widget.pairing ? l10n.androidShellPairPortHint : l10n.androidShellConnectPortHint,
            helperMaxLines: 3,
            hintText: l10n.phoneAdbPortInputHint,
          ),
          onChanged: (_) => setState(() {}),
        ),
      ],
    );
  }
}
