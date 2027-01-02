// Native mirror of the official session-log download
// (`dsh-session-log-export`: the session header's "下载 Session 日志" and
// `/export`): the conversation tree as a ZIP, shared or saved to a file.

import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../l10n/l10n.dart';
import '../../state/android_features.dart';
import '../../state/artifacts.dart' show savedInChosenPlace, saveWindowDismissed;
import '../../state/connection_state.dart';
import '../../state/session_export.dart';
import '../common/list_page_row.dart';
import '../shell/page_frame.dart';
import '../theme/app_icons.dart';
import 'feature_widgets.dart';
import '../common/brief_notice.dart';

enum _Action { share, save, choose }

class SessionExportPage extends ConsumerStatefulWidget {
  const SessionExportPage({super.key, required this.sessionId}) : webOrigin = null, _webClient = null;

  // A reopened tunnel can reuse a loopback port between the navigation
  // callback and the route's first frame. Capture the client at the click.
  SessionExportPage.web(BuildContext context, {super.key, required this.sessionId, required String origin})
    : webOrigin = origin,
      _webClient = ProviderScope.containerOf(
        context,
        listen: false,
      ).read(sessionLogExporterProvider).connection?.client;

  final String? webOrigin;
  final DshClient? _webClient;

  final String sessionId;

  @override
  ConsumerState<SessionExportPage> createState() => _SessionExportPageState();
}

class _SessionExportPageState extends ConsumerState<SessionExportPage> {
  _Action? _busy;

  bool _matchesSource(SessionLogExporter exporter) {
    if (widget.webOrigin == null) return true;
    final client = exporter.connection?.client;
    final carrier = client?.carrier;
    return identical(client, widget._webClient) &&
        carrier is DshHttpCarrier &&
        carrier.connection.baseUri.origin == widget.webOrigin;
  }

  Future<void> _run(_Action action) async {
    final l10n = context.l10n;
    final exporter = ref.read(sessionLogExporterProvider);
    if (_busy != null || !_matchesSource(exporter)) return;
    final route = ModalRoute.of(context);
    bool isCurrent() {
      final current = ref.read(sessionLogExporterProvider);
      return route?.isCurrent != false &&
          identical(current.connection?.client, exporter.connection?.client) &&
          _matchesSource(current);
    }

    bool canPresent() => mounted && isCurrent();
    setState(() => _busy = action);
    try {
      switch (action) {
        case _Action.share:
          await exporter.share(widget.sessionId, canPresent: canPresent);
        case _Action.save || _Action.choose:
          final where = action == _Action.choose || widget.webOrigin != null
              ? await exporter.saveAs(widget.sessionId, canPresent: canPresent)
              : await exporter.saveToDownloads(widget.sessionId);
          if (mounted && isCurrent()) {
            showBriefNotice(context, savedInChosenPlace(where) ? l10n.harmonySaved : l10n.featuresExportSavedTo(where));
          }
      }
    } catch (error) {
      if (mounted && isCurrent() && !saveWindowDismissed(error)) {
        ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(content: Text(sessionExportErrorText(error))));
      }
    } finally {
      if (mounted) setState(() => _busy = null);
    }
  }

  Widget? _spinner(_Action action) => _busy == action
      ? const SizedBox.square(
          dimension: 18,
          child: CircularProgressIndicator(strokeWidth: 2, strokeCap: StrokeCap.round),
        )
      : null;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final connected = ref.watch(activeConnectionProvider).value != null;
    final exporter = ref.watch(sessionLogExporterProvider);
    final sourceMatches = _matchesSource(exporter);
    final idle = _busy == null;
    final os = ref.watch(operatingSystemProvider);
    final chooseLocation = widget.webOrigin != null || os == 'ohos';
    return AppPage.list(
      title: l10n.featuresExportTitle,
      subtitle: Text(l10n.featuresExportSubtitle),
      children: [
        if (!connected)
          const FeatureOffline()
        else if (!sourceMatches)
          FeatureMessage(icon: AppIcons.offline, title: l10n.pluginsOperationHostChanged)
        else if (!exporter.supported)
          FeatureMessage(
            icon: AppIcons.offline,
            title: l10n.featuresExportUnavailable,
            body: l10n.featuresExportRemoteHint,
          )
        else ...[
          if (widget.webOrigin != null)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
              child: Text('${exporter.connection!.label} · ${sessionLogZipName(widget.sessionId)}'),
            ),
          ListPageCard(
            children: [
              ListPageRow(
                icon: AppIcons.share,
                title: l10n.commonShare,
                subtitle: l10n.featuresExportShareHint,
                trailing: _spinner(_Action.share),
                chevron: _busy != _Action.share,
                onTap: idle ? () => _run(_Action.share) : null,
              ),
              ListPageRow(
                icon: AppIcons.download,
                title: chooseLocation
                    ? l10n.harmonySaveToFile
                    : wordsForIos
                    ? l10n.iosSaveToFiles
                    : l10n.featuresExportSaveDownloads,
                subtitle: chooseLocation
                    ? l10n.harmonySaveChooseLocation
                    : wordsForIos
                    ? l10n.iosFilesFolderHint
                    : l10n.featuresExportDownloadsHint,
                trailing: _spinner(_Action.save),
                chevron: _busy != _Action.save,
                onTap: idle ? () => _run(_Action.save) : null,
              ),
              if (!chooseLocation && os == 'android')
                ListPageRow(
                  icon: AppIcons.folder,
                  title: l10n.harmonySaveToFile,
                  subtitle: l10n.harmonySaveChooseLocation,
                  trailing: _spinner(_Action.choose),
                  chevron: _busy != _Action.choose,
                  onTap: idle ? () => _run(_Action.choose) : null,
                ),
            ],
          ),
          FeatureNote(l10n.featuresExportContents),
        ],
      ],
    );
  }
}
