// Host directory selection uses the existing folders/update endpoints only.
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../l10n/l10n.dart';
import '../../state/bots_state.dart';
import '../common/app_sheet.dart';
import '../common/confirm_dialog.dart';
import '../common/sheet_title_bar.dart';
import '../providers/provider_widgets.dart' show SelectionTick;
import '../settings/settings_widgets.dart';
import '../theme/theme.dart';
import 'bot_action_scope.dart';

Future<void> showWorkingFolderSheet(
  BuildContext context, {
  String? botId,
  String? roomId,
  String? workDir,
  BotActionScope? scope,
  WidgetRef? ref,
}) {
  if (scope != null && (ref == null || !scope.connected(context, ref))) return Future.value();
  return showAppSheet<void>(
    context,
    isScrollControlled: true,
    builder: (_) => WorkingFolderSheet(botId: botId, roomId: roomId, workDir: workDir, scope: scope),
  );
}

class WorkingFolderSheet extends ConsumerStatefulWidget {
  const WorkingFolderSheet({super.key, this.botId, this.roomId, this.workDir, this.scope})
    : assert((botId == null) != (roomId == null));
  final String? botId;
  final String? roomId;
  final String? workDir;
  final BotActionScope? scope;

  @override
  ConsumerState<WorkingFolderSheet> createState() => _WorkingFolderSheetState();
}

class _WorkingFolderSheetState extends ConsumerState<WorkingFolderSheet> {
  late final BotActionScope _scope;
  late String _selected;
  DsBotFolders? _catalog;
  String? _error;
  bool _loading = false;
  bool _saving = false;

  @override
  void initState() {
    super.initState();
    _scope = widget.scope ?? BotActionScope(ref, botId: widget.botId, roomId: widget.roomId);
    _selected = widget.workDir ?? '';
    _load();
  }

  bool get _current {
    if (!mounted || !_scope.connected(context, ref)) return false;
    final status = ref.read(dsBotProvider);
    if (!status.ready) return false;
    final bot = status.team?.bot(widget.botId);
    final room = widget.roomId == null ? null : status.team?.room(widget.roomId!);
    return widget.botId != null
        ? bot != null && bot.workDir == widget.workDir
        : room != null && room.workDir == widget.workDir;
  }

  bool get _writable => _current && _scope.current(context, ref);

  Future<void> _load() async {
    if (_loading || !_current) return;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final catalog = await _scope.api!.folders();
      if (_current) setState(() => _catalog = catalog);
    } catch (error) {
      if (_current) setState(() => _error = describeDsBotError(error));
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  bool get _validChoice =>
      _catalog != null && (_selected.isEmpty || _catalog!.folders.any((folder) => folder.path == _selected));

  String get _defaultLabel =>
      widget.botId != null ? context.l10n.botsFolderTeamDefault : context.l10n.botsFolderRoomDefault;

  Future<void> _save() async {
    if (_saving || !_writable || !_validChoice || _selected == (widget.workDir ?? '')) return;
    final selected = _selected;
    setState(() => _saving = true);
    try {
      final confirmed = await showConfirm(
        context,
        title: context.l10n.botsFolderConfirm,
        body: selected.isNotEmpty
            ? selected
            : widget.botId != null && _catalog?.team != null
            ? '$_defaultLabel\n${_catalog!.team}'
            : _defaultLabel,
        action: context.l10n.botsFolderUse,
      );
      if (!confirmed || !_writable) return;
      setState(() => _error = null);
      if (widget.botId != null) {
        await _scope.api!.setBotWorkDir(widget.botId!, selected);
      } else {
        await _scope.api!.setRoomWorkDir(widget.roomId!, selected);
      }
      // The successful write changes workDir; use identity, not the original value.
      if (!mounted || !_scope.connected(context, ref)) return;
      await ref.read(dsBotProvider.notifier).refresh();
      if (mounted && _scope.connected(context, ref)) Navigator.pop(context);
    } catch (error) {
      if (_current) {
        setState(
          () => _error = error is DshRemoteException && error.code == 'bot/refused'
              ? context.l10n.botsFolderRefused
              : describeDsBotError(error),
        );
      }
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    ref.watch(dsBotProvider);
    final l10n = context.l10n;
    final colors = DshColors.of(context);
    final quiet = Theme.of(context).textTheme.bodySmall?.copyWith(color: colors.textTertiary);
    final danger = Theme.of(context).textTheme.bodySmall?.copyWith(color: colors.danger);
    final current = _current;
    final enabled = _writable && !_saving;
    final paths = <String>{};
    Widget note(String text, [TextStyle? style]) => Padding(
      padding: const EdgeInsets.fromLTRB(SheetTitleBar.inset + 8, 4, SheetTitleBar.inset + 8, 8),
      child: Text(text, style: style ?? quiet),
    );
    Widget choice(Key key, String path, String title, String? subtitle) => Semantics(
      inMutuallyExclusiveGroup: true,
      checked: _selected == path,
      enabled: enabled,
      child: SettingsTile(
        key: key,
        title: title,
        subtitle: subtitle,
        trailing: Padding(
          padding: const EdgeInsets.only(right: 8),
          child: SelectionTick(checked: _selected == path, dimmed: !enabled),
        ),
        onTap: enabled ? () => setState(() => _selected = path) : null,
      ),
    );
    return SafeArea(
      top: false,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SheetTitleBar(l10n.botsWorkingFolder),
          Flexible(
            child: SingleChildScrollView(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (widget.workDir case final workDir?) note('${l10n.botsFolderCurrent} · $workDir'),
                  if (!current)
                    note(l10n.botsFolderUnavailable, danger)
                  else ...[
                    if (_loading)
                      const Padding(
                        padding: EdgeInsets.symmetric(vertical: 32),
                        child: Center(
                          child: SizedBox.square(dimension: 22, child: CircularProgressIndicator(strokeWidth: 2.2)),
                        ),
                      ),
                    if (_catalog case final catalog?) ...[
                      SheetGroup(
                        children: [
                          choice(
                            const ValueKey('folder-default'),
                            '',
                            _defaultLabel,
                            widget.botId == null ? null : catalog.team,
                          ),
                          for (final folder in catalog.folders)
                            if (paths.add(folder.path))
                              choice(ValueKey('folder:${folder.path}'), folder.path, folder.title, folder.path),
                        ],
                      ),
                      if (catalog.folders.isEmpty) note(l10n.botsFolderNoChoices),
                    ],
                    if (_error case final error?) ...[
                      note(error, danger),
                      if (_catalog == null)
                        Center(
                          child: TextButton(onPressed: _loading ? null : _load, child: Text(l10n.commonRetry)),
                        ),
                    ],
                  ],
                ],
              ),
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(SheetTitleBar.inset, 12, SheetTitleBar.inset, 16),
            child: FilledButton(
              key: const ValueKey('folder-save'),
              style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(48)),
              onPressed: enabled && _validChoice && _selected != (widget.workDir ?? '') ? _save : null,
              child: Text(l10n.commonSave),
            ),
          ),
        ],
      ),
    );
  }
}
