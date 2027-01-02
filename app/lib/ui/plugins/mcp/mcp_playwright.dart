import 'package:flutter/material.dart';

import '../../../l10n/l10n.dart';
import '../../common/capsule_chip.dart';
import '../../common/discard_guard.dart';
import '../../engine_settings/field_sheets.dart' show FieldSheetFrame, SheetActions, showFieldSheet;
import '../../providers/provider_widgets.dart' show FormFieldBlock;
import '../../settings/settings_widgets.dart';
import '../../theme/app_icons.dart';

/// Playwright runs on the selected host. Paths are argv entries, never shell text.
class PlaywrightTemplate extends StatelessWidget {
  const PlaywrightTemplate({super.key, required this.onFill});

  final ValueChanged<List<String>>? onFill;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final fill = onFill;
    return SettingsTile(
      key: const ValueKey('mcp-playwright'),
      icon: AppIcons.browser,
      title: l10n.mcpPlaywrightTemplate,
      subtitle: l10n.mcpPlaywrightHint,
      onTap: fill == null ? null : () => fill(const ['--headless', '--isolated']),
      trailing: IconButton(
        key: const ValueKey('mcp-playwright-options'),
        tooltip: 'Playwright MCP · ${l10n.commonSettings}',
        icon: const Icon(AppIcons.configure),
        onPressed: fill == null ? null : () => _configure(context, fill),
      ),
    );
  }

  Future<void> _configure(BuildContext context, ValueChanged<List<String>> fill) async {
    final args = await showFieldSheet<List<String>>(context, (_) => const _PlaywrightOptionsSheet());
    if (args != null && context.mounted) fill(args);
  }
}

/// The browser and the folders the command gets; pops its arguments.
class _PlaywrightOptionsSheet extends StatefulWidget {
  const _PlaywrightOptionsSheet();

  @override
  State<_PlaywrightOptionsSheet> createState() => _PlaywrightOptionsSheetState();
}

class _PlaywrightOptionsSheetState extends State<_PlaywrightOptionsSheet> {
  static const _browsers = [('chrome', 'Chrome'), ('firefox', 'Firefox'), ('webkit', 'WebKit'), ('msedge', 'Edge')];

  final _profile = TextEditingController();
  final _output = TextEditingController();
  var _browser = '';

  @override
  void dispose() {
    _profile.dispose();
    _output.dispose();
    super.dispose();
  }

  void _done() {
    final profile = _profile.text.trim();
    final output = _output.text.trim();
    Navigator.pop(context, [
      '--headless',
      if (_browser.isNotEmpty) ...['--browser', _browser],
      if (profile.isEmpty) '--isolated' else ...['--user-data-dir', profile],
      if (output.isNotEmpty) ...['--output-dir', output],
    ]);
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    return DiscardGuard(
      listenable: Listenable.merge([_profile, _output]),
      isDirty: () => _browser.isNotEmpty || _profile.text.trim().isNotEmpty || _output.text.trim().isNotEmpty,
      child: FieldSheetFrame(
        title: 'Playwright MCP',
        actions: SheetActions(
          primary: FilledButton(onPressed: _done, child: Text(l10n.commonDone)),
        ),
        children: [
          FormFieldBlock(
            label: l10n.agentCmdBrowser,
            child: Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                for (final (value, label) in [('', l10n.commonDefault), ..._browsers])
                  CapsuleChoiceChip(
                    label: label,
                    selected: _browser == value,
                    onSelected: () => setState(() => _browser = value),
                  ),
              ],
            ),
          ),
          FormFieldBlock(
            label: l10n.mcpPlaywrightProfile,
            helper: l10n.mcpPlaywrightProfileHint,
            child: TextField(
              key: const ValueKey('mcp-playwright-profile'),
              controller: _profile,
              autocorrect: false,
              enableSuggestions: false,
            ),
          ),
          FormFieldBlock(
            label: l10n.mcpPlaywrightOutput,
            child: TextField(
              key: const ValueKey('mcp-playwright-output'),
              controller: _output,
              autocorrect: false,
              enableSuggestions: false,
              decoration: const InputDecoration(hintText: './browser-output'),
            ),
          ),
        ],
      ),
    );
  }
}
