import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../l10n/l10n.dart';
import '../../../links/system_browser.dart';
import '../../../state/connection_state.dart';
import '../../../state/read_list_identity.dart';
import '../../common/scroll_edge_fade.dart';
import '../../engine_settings/engine_settings_page.dart' show openSettingsPage;
import '../../theme/app_icons.dart';
import '../../theme/theme.dart';
import '../output_page.dart';

// Looking at a stored result must not start an engine or load its settings.
final _canViewSearchSettings = Provider.autoDispose<bool>((ref) {
  return watchActiveConnectionStarted(ref) && ref.watch(readListLiveConnectionProvider) != null;
});

/// Replay metadata does not identify the provider that performed the search.
/// Show the current host's settings without attributing a historical charge.
class WebSearchSettingsLink extends ConsumerWidget {
  const WebSearchSettingsLink({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    if (!ref.watch(_canViewSearchSettings)) return const SizedBox.shrink();
    return TextButton(
      onPressed: () => openSettingsPage(context, 'web'),
      child: Text(context.l10n.engineSearchViewSettings),
    );
  }
}

/// Use web_search's replayable meta. Keep the generic result for old hosts
/// or incomplete metadata instead of trying to parse model-facing Markdown.
Widget? webSearchSources(ToolChatItem item, {required double maxHeight}) {
  if (item.name != 'web_search') return null;
  if (item.meta case {'sources': final List sources} when sources.isNotEmpty) {
    final rows = <({Uri url, String? title})>[];
    for (final source in sources) {
      if (source is! Map || source['url'] is! String) return null;
      final url = Uri.tryParse(source['url'] as String);
      if (url == null || url.host.isEmpty || !(url.isScheme('https') || url.isScheme('http'))) return null;
      final title = source['title'];
      rows.add((url: url, title: title is String ? title.trim() : null));
    }
    return _Sources(rows: rows, maxHeight: maxHeight, original: item.resultText);
  }
  return null;
}

class _Sources extends StatelessWidget {
  const _Sources({required this.rows, required this.maxHeight, required this.original});

  final List<({Uri url, String? title})> rows;
  final double maxHeight;
  final String original;

  Future<void> _open(BuildContext context, Uri url) async {
    final opened = await openBrowserLink(url);
    if (!opened && context.mounted) {
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(content: Text(context.l10n.stateLinkOpenFailed)));
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = DshColors.of(context);
    final l10n = context.l10n;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        ConstrainedBox(
          constraints: BoxConstraints(maxHeight: maxHeight),
          child: ScrollEdgeFade(
            child: ListView.separated(
              padding: const EdgeInsets.symmetric(horizontal: 12),
              primary: false,
              shrinkWrap: true,
              itemCount: rows.length,
              separatorBuilder: (_, _) => Divider(height: 1, color: colors.codeWellBorder),
              itemBuilder: (context, index) {
                final (:url, :title) = rows[index];
                return Material(
                  type: MaterialType.transparency,
                  child: InkWell(
                    onTap: () => _open(context, url),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(vertical: 10),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            children: [
                              Expanded(
                                child: Text(
                                  url.host,
                                  style: theme.textTheme.labelMedium?.copyWith(color: theme.colorScheme.primary),
                                ),
                              ),
                              Icon(AppIcons.openLink, size: 16, color: theme.colorScheme.primary),
                            ],
                          ),
                          if (title != null && title.isNotEmpty && title != url.host)
                            Text(title, style: theme.textTheme.titleSmall),
                          Text(url.toString(), style: theme.textTheme.bodySmall?.copyWith(color: colors.textTertiary)),
                        ],
                      ),
                    ),
                  ),
                );
              },
            ),
          ),
        ),
        if (original.isNotEmpty)
          TextButton(
            onPressed: () => Navigator.of(context).push(OutputPage.route(title: l10n.chatResult, text: original)),
            child: Text(l10n.chatViewOriginal),
          ),
      ],
    );
  }
}
