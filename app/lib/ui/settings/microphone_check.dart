import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../l10n/l10n.dart';
import '../../state/notify_state.dart' show voiceCallOpenProvider;
import '../../state/voice_state.dart';
import '../../voice/voice_bridge.dart';
import '../theme/app_icons.dart';
import 'settings_widgets.dart';

class MicrophoneCheckSection extends ConsumerStatefulWidget {
  const MicrophoneCheckSection({super.key});

  @override
  ConsumerState<MicrophoneCheckSection> createState() => _MicrophoneCheckSectionState();
}

enum _Status { idle, requesting, recording, denied, blocked, busy, error, empty, silent, signal }

class _MicrophoneCheckSectionState extends ConsumerState<MicrophoneCheckSection> with WidgetsBindingObserver {
  _Status _status = _Status.idle;
  int? _rate;
  int _request = 0;

  bool get _active => _status == _Status.requesting || _status == _Status.recording;
  bool get _inUse => ref.read(voiceCallOpenProvider) || ref.read(voiceInputActiveProvider);

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (ModalRoute.isCurrentOf(context) == false) _cancel();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // The permission dialog itself can briefly make Android inactive.
    if (!_active || state == AppLifecycleState.resumed) return;
    if (_status == _Status.requesting && state == AppLifecycleState.inactive) return;
    setState(_cancel);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _cancel();
    super.dispose();
  }

  void _cancel() {
    if (!_active) return;
    _request++;
    if (_status == _Status.recording) unawaited(MethodChannelVoiceBridge.cancelMicrophoneCheck());
    _status = _Status.idle;
  }

  Future<void> _start() async {
    final request = ++_request;
    setState(() {
      _status = _inUse ? _Status.busy : _Status.requesting;
      _rate = null;
    });
    if (_status == _Status.busy) return;
    try {
      final permission = await ref.read(voiceBridgeProvider).requestPermission();
      if (request != _request) return;
      if (permission != VoicePermission.granted) {
        setState(() => _status = permission == VoicePermission.blocked ? _Status.blocked : _Status.denied);
        return;
      }
      if (_inUse) {
        setState(() => _status = _Status.busy);
        return;
      }
      setState(() => _status = _Status.recording);
      final report = await MethodChannelVoiceBridge.checkMicrophone();
      if (request != _request) return;
      setState(() {
        _rate = report?['rate'] as int?;
        _status = switch (report) {
          null => _Status.idle,
          {'received': false} => _Status.empty,
          {'nonzero': false} => _Status.silent,
          {'nonzero': true} => _Status.signal,
          _ => _Status.error,
        };
      });
    } on PlatformException catch (error) {
      if (request != _request) return;
      setState(() {
        _status = switch (error.code) {
          'busy' => _Status.busy,
          'permission' => _Status.denied,
          _ => _Status.error,
        };
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final message = switch (_status) {
      _Status.idle || _Status.requesting => null,
      _Status.recording => l10n.voiceMicCheckSpeak,
      _Status.denied || _Status.blocked => l10n.voiceErrorPermission,
      _Status.busy => l10n.voiceMicCheckBusy,
      _Status.error => l10n.voiceErrorAudio,
      _Status.empty => l10n.voiceMicCheckEmpty,
      _Status.silent => l10n.voiceMicCheckSilent,
      _Status.signal => l10n.voiceMicCheckSignal,
    };
    return SettingsSection(
      footer: Text(l10n.voiceMicCheckHint),
      children: [
        SettingsTile(
          icon: AppIcons.voice,
          title: l10n.voiceMicCheck,
          chevron: false,
          trailing: _active ? Text(l10n.commonCancel) : null,
          onTap: _active ? () => setState(_cancel) : _start,
        ),
        if (message != null)
          SettingsTile(
            title: message,
            titleMaxLines: 4,
            subtitle: _rate == null ? null : '$_rate Hz',
            trailing: _status == _Status.blocked ? Text(l10n.accessOpenSettings) : null,
            onTap: _status == _Status.blocked ? ref.read(voiceBridgeProvider).openSettings : null,
          ),
      ],
    );
  }
}
