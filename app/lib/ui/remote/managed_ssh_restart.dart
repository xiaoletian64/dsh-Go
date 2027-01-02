import 'dart:async';

import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../l10n/l10n.dart';
import '../../remote/ssh/remote_bootstrap.dart';
import '../../remote/ssh/ssh_link.dart';
import '../../state/connection_state.dart';
import '../../state/hosts_state.dart';
import '../../state/ssh_retention.dart';
import '../common/app_sheet.dart';
import '../common/brief_notice.dart';
import '../common/confirm_dialog.dart';

typedef _ManagedTarget = ({HostRef host, SshHostLink link, RemoteDshEndpoint endpoint, DshClient client});

/// Plugin results can outlive their sheet. Capture the process when the
/// operation starts, never resolve a delayed action against a different one.
class RemoteDshRestart {
  RemoteDshRestart.capture(BuildContext context, DshClient? client)
    : _navigator = Navigator.of(context, rootNavigator: true),
      _messenger = ScaffoldMessenger.maybeOf(context),
      _container = ProviderScope.containerOf(context, listen: false) {
    _target = _capture(client);
  }

  final NavigatorState _navigator;
  final ScaffoldMessengerState? _messenger;
  final ProviderContainer _container;
  late final _ManagedTarget? _target;

  _ManagedTarget? _capture(DshClient? client) {
    if (client == null || !_container.exists(activeHostProvider)) return null;
    final host = _container.read(activeHostProvider);
    if (host.kind != HostKind.ssh || !_container.exists(hostLinkProvider(host))) return null;
    final link = _container.read(hostLinkProvider(host));
    if (link is! SshHostLink || link.currentClient != client || link.config.dshMode != SshDshMode.managed) return null;
    final endpoint = link.endpoint;
    if (endpoint == null || !endpoint.managed || endpoint.pid == null) return null;
    return (host: host, link: link, endpoint: endpoint, client: client);
  }

  bool get managed => _target != null;
  String get label => managed ? appL10n.pluginsRestartNow : appL10n.pluginsRestartHelp;

  void _notice(String text, {bool brief = false}) {
    final messenger = _messenger;
    if (messenger == null || !messenger.mounted) return;
    messenger.showSnackBar(brief ? briefNoticeBar(text) : SnackBar(content: Text(text)));
  }

  Future<void> run({bool stopOnly = false}) async {
    if (!_navigator.mounted) return;
    final l10n = _navigator.context.l10n;
    final target = _target;
    if (target == null) {
      await showAppSheet<void>(
        _navigator.context,
        isScrollControlled: true,
        builder: (_) => SafeArea(
          top: false,
          child: SingleChildScrollView(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                SheetHeader(l10n.pluginsRestartHelp),
                Padding(
                  padding: const EdgeInsets.fromLTRB(kSheetGutter, 0, kSheetGutter, 20),
                  child: SelectableText(l10n.pluginsRemoteRestartHelp),
                ),
              ],
            ),
          ),
        ),
      );
      return;
    }

    bool current() => _capture(target.client) == target;
    final changed = stopOnly ? l10n.pluginsOperationHostChanged : l10n.remoteManagedRestartChanged;
    if (!current()) return _notice(changed);
    final name = target.link.config.name;
    final confirmed = await showConfirm(
      _navigator.context,
      title: stopOnly ? l10n.remoteStopManagedTitle(name) : l10n.remoteRestartManagedTitle(name),
      body: stopOnly ? l10n.remoteStopManagedWarning : l10n.remoteManagedRestartConfirm,
      action: stopOnly ? l10n.commonStop : l10n.pluginsRestartNow,
      danger: true,
    );
    if (!confirmed || !_navigator.mounted) return;
    if (!current()) return _notice(changed);

    final controller = _container.read(sshStoppedProvider(target.host.id).notifier);
    if (stopOnly) {
      final stopped = await controller.stop(target.link, target.endpoint).catchError((_) => false);
      return _notice(stopped ? l10n.remoteManagedStopped : l10n.remoteManagedStopFailed);
    }
    _notice(l10n.remoteManagedRestarting, brief: true);
    try {
      final error = await controller.restart(target.link, target.endpoint);
      if (!_navigator.mounted) return;
      if (error != null) return _notice(error.message);
      if (_container.read(activeHostProvider) != target.host) return _notice(l10n.remoteManagedRestartChanged);
      final next = _container.read(hostLinkProvider(target.host));
      final connection = await _container.read(remoteConnectionProvider(target.host).future);
      if (!_navigator.mounted) return;
      if (_container.read(activeHostProvider) != target.host ||
          _container.read(hostLinkProvider(target.host)) != next) {
        return _notice(l10n.remoteManagedRestartChanged);
      }
      _notice(connection?.hasDsh == true ? l10n.remoteManagedRestarted : l10n.remoteManagedRestartFailed);
    } on Object {
      _notice(l10n.remoteManagedRestartFailed);
    }
  }
}
