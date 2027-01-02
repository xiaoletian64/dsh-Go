// The composer's ＋ panel: the attachment tiles (相册 · 拍照 · 文件, and 生成 where the host can
// generate), then what applies to this conversation (本对话: permissions and
// plan mode) and, while phone control is on, how it confirms.
//
// ```
//                  ───
//  ╭──────╮  ╭──────╮  ╭──────╮  ╭──────╮
//  │ 相册 │  │ 拍照 │  │ 文件 │  │ 生成 │     equal, 8 apart, 16 from the sides
//  ╰──────╯  ╰──────╯  ╰──────╯  ╰──────╯
//   本对话
//  ╭────────────────────────────────────╮   card edges = the tiles' edges
//  │ 权限               工作区内修改  › │
//  │ 计划模式                     [○  ] │
//  ╰────────────────────────────────────╯
// ```

import 'dart:async';

import 'package:dsh_client/dsh_client.dart' show AgentProjections, compareSemver;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show PlatformException;
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../desktop/platform.dart';
import '../../../feel/feel.dart';
import '../../../l10n/l10n.dart';
import '../../../plugins/native/native_model.dart';
import '../../../plugins/native/native_state.dart';
import '../../../plugins/seams/seat_state.dart' show webBootProvider;
import '../../../runtime/runtime_state.dart';
import '../../../state/agents_state.dart';
import '../../../state/android_features.dart';
import '../../../state/artifacts.dart' show FilesChannel;
import '../../../state/attachments.dart';
import '../../../state/chat_state.dart';
import '../../../state/commands_state.dart';
import '../../../state/connection_state.dart';
import '../../../state/draft_store.dart' show ChatDraftOwner, chatDraftOwnerProvider;
import '../../../state/features_state.dart';
import '../../../state/phone_state.dart';
import '../../../state/session_modes.dart';
import '../../../state/system_actions_state.dart';
import '../../../state/workspace_state.dart' show WorkspaceVisit, workspaceVisitsProvider;
import '../../common/app_sheet.dart';
import '../../common/gallery_retry.dart';
import '../../common/list_page_row.dart';
import '../../common/risk_notice.dart';
import '../../common/sheet_navigator.dart';
import '../../common/sheet_title_bar.dart';
import '../../features/feature_format.dart';
import '../../features/permission_page.dart' show confirmPermissionWrite, writePermissionDefault;
import '../../files/recent_workspace_files.dart' show RecentWorkspaceFiles;
import '../../phone/phone_control_screen.dart' show PhoneConfirmModeText;
import '../../phone/system_actions_page.dart';
import '../../session/conversation_overview.dart' show PanelContextRow;
import '../../theme/app_icons.dart';
import '../../theme/theme.dart';
import '../new_chat_options.dart' show newChatPermissionProvider;
import 'draft_crop.dart';

/// Where a picked attachment comes from.
enum AttachSource { gallery, camera, files, clipboard }

/// The action is always available on supported phones. Never poll the clipboard to decide.
bool offersImagePaste(WidgetRef ref) => wordsForIos || ref.watch(operatingSystemProvider) == 'android';

/// Android's photo picker can return a URI the provider then refuses to
/// open (#3300). Offer the independent Files picker for a fresh selection.
Future<PickedAttachments> pickChatAttachments(
  BuildContext context,
  AttachmentPicker picker,
  AttachSource source, {
  required int limit,
  required int heldBytes,
  required bool Function() current,
}) async {
  if (source == AttachSource.clipboard) {
    try {
      final picture = pastedPicture(await const FilesChannel().pasteImage(maxImageBytes));
      return picture == null
          ? PickedAttachments(const [], problem: appL10n.chatReadImageFailed)
          : PickedAttachments([picture]);
    } on PlatformException catch (e) {
      return PickedAttachments(
        const [],
        problem: e.code == 'too_large'
            ? appL10n.stateAttachmentImageLimit(appL10n.fileImageName)
            : appL10n.statePasteFailed,
      );
    }
  }
  if (source == AttachSource.camera) {
    while (true) {
      final photo = await picker.takePhoto();
      if (photo == null || !context.mounted || !current()) return const PickedAttachments([]);
      var retake = false;
      final result = await Navigator.of(context).push<DraftAttachment>(
        MaterialPageRoute(
          builder: (_) => DraftCrop(source: photo, onRetake: () => retake = true),
        ),
      );
      if (!retake || !context.mounted || !current()) return PickedAttachments([?result]);
    }
  }
  Future<PickedAttachments> files() => picker.pickFiles(limit: limit, heldBytes: heldBytes);
  if (source == AttachSource.gallery) {
    return await pickGalleryOrFile(
          context,
          gallery: () async => PickedAttachments(await picker.pickImages(limit: limit)),
          files: files,
          current: current,
        ) ??
        const PickedAttachments([]);
  }
  return files();
}

/// What the ＋ panel was closed with.
sealed class PlusChoice {
  const PlusChoice();
}

final class AutoReadChoice extends PlusChoice {
  const AutoReadChoice(this.enabled);
  final bool enabled;
}

/// A tile that picks an attachment.
final class AttachChoice extends PlusChoice {
  const AttachChoice(this.source);
  final AttachSource source;
}

/// 「生成」: into generation mode.
final class GenerateChoice extends PlusChoice {
  const GenerateChoice();
}

/// 「语音通话」: a call with this conversation (speech/call/).
final class CallChoice extends PlusChoice {
  const CallChoice();
}

/// 「上下文」: what fills this conversation's context.
final class ContextChoice extends PlusChoice {
  const ContextChoice();
}

final class RecentFileChoice extends PlusChoice {
  const RecentFileChoice(this.file);
  final WorkspaceVisit file;
}

final class BranchCurrentChoice extends PlusChoice {
  const BranchCurrentChoice();
}

/// Prefill only. The person can still edit the line before sending.
final class SlashChoice extends PlusChoice {
  const SlashChoice(this.line);
  final String line;
}

/// Create a conversation if needed and open its team page without switching modes.
final class TeamChoice extends PlusChoice {
  const TeamChoice();
}

/// A plugin's tool: the caller runs it, in front of the composer.
final class NativeToolChoice extends PlusChoice {
  const NativeToolChoice(this.action);
  final NativeAction action;
}

/// The panel's measured geometry; `test/chat/plus_panel_test.dart` checks it.
abstract final class PlusPanelMetrics {
  /// Panel edge → first / last tile, and → the cards below.
  static const side = 16.0;

  /// Between tiles.
  static const gap = 8.0;

  /// The tile's coloured square.
  static const square = 60.0;
}

/// How much of the conversation's context window is used.
typedef ContextUse = ({double? fraction, int? used, int? window});

/// The media picker can be opened by a bot without a DSH session or plugin tools.
Widget plusSourceTiles(BuildContext context, {required bool files, bool generate = false, bool call = false}) {
  final l10n = context.l10n;
  final tiles = [
    (AttachChoice(AttachSource.gallery), AppIcons.gallery, l10n.chatGallery, 0),
    if (!isDesktop) (AttachChoice(AttachSource.camera), AppIcons.camera, l10n.chatTakePhoto, 2),
    if (files) (AttachChoice(AttachSource.files), AppIcons.files, l10n.chatFile, 4),
    if (generate) (const GenerateChoice(), AppIcons.generateMedia, l10n.mediaGenerateTile, 6),
    if (call) (const CallChoice(), AppIcons.call, l10n.speechCallTile, 1),
  ];
  return Padding(
    padding: const EdgeInsets.fromLTRB(PlusPanelMetrics.side, 4, PlusPanelMetrics.side, 0),
    child: Row(
      spacing: PlusPanelMetrics.gap,
      children: [
        for (final (choice, icon, label, tint) in tiles)
          Expanded(
            child: PlusTile(icon: icon, label: label, tint: tint, onTap: () => Navigator.pop(context, choice)),
          ),
      ],
    ),
  );
}

/// The ＋ panel. [files] false (DSH Remote stages no files) leaves 文件 out;
/// [generate] adds 生成; [call] adds 语音通话; [sessionId] adds 本对话 (a new
/// chat can create a session for team setup), and [contextUse] how full its context
/// is. [dsh] false (an external agent's chat) leaves out DSH-only phone control
/// and system actions while still surfacing plugin `composer.tools` matching
/// [backend] when a host bridge is available.
Future<PlusChoice?> showPlusPanel(
  BuildContext context, {
  List<SlashCommand>? commands,
  bool files = true,
  bool generate = false,
  bool call = false,
  bool? autoRead,
  bool branchCurrent = false,
  String? sessionId,
  ContextUse contextUse = (fraction: null, used: null, window: null),
  bool dsh = true,
  String backend = 'dsh',
}) {
  return showAppSheet<PlusChoice>(
    context,
    isScrollControlled: true,
    builder: (sheet) => SafeArea(
      top: false,
      child: SingleChildScrollView(
        child: SheetNavigator(
          root: (_) => _PlusRoot(
            commands: commands,
            files: files,
            generate: generate,
            call: call,
            autoRead: autoRead,
            branchCurrent: branchCurrent,
            sessionId: sessionId,
            contextUse: contextUse,
            dsh: dsh,
            backend: backend,
          ),
        ),
      ),
    ),
  );
}

/// 本对话的权限 on its own (the permission pill above the composer).
Future<void> showPermissionSheet(BuildContext context, String sessionId) {
  return showAppSheet<void>(
    context,
    isScrollControlled: true,
    builder: (sheet) => SafeArea(
      top: false,
      child: SingleChildScrollView(
        child: SheetNavigator(root: (_) => SessionPermissionPage(sessionId: sessionId)),
      ),
    ),
  );
}

class _PlusRoot extends ConsumerWidget {
  const _PlusRoot({
    this.commands,
    required this.files,
    required this.generate,
    required this.call,
    this.autoRead,
    required this.branchCurrent,
    required this.sessionId,
    required this.contextUse,
    this.dsh = true,
    this.backend = 'dsh',
  });

  final List<SlashCommand>? commands;
  final bool files;
  final bool generate;
  final bool call;
  final bool? autoRead;
  final bool branchCurrent;
  final String? sessionId;
  final ContextUse contextUse;
  final bool dsh;
  final String backend;

  bool _offersTeam(WidgetRef ref, String? id) {
    // 0.3 projects the team even when off. A fresh host may have no leads yet.
    if (id == null) {
      final connection = ref.watch(activeConnectionProvider).value;
      if (connection == null) return false;
      final version = connection.isLocal
          ? ref.watch(localRuntimeProvider.select((r) => r.status.dshVersion))
          : connection.client.carrier.hostVersion;
      if (version != null && compareSemver(version, '0.3.0-0') >= 0) return true;
      final sessions = ref.watch(hostSessionsProvider);
      if (sessions.values.any((s) => s.projections.agentTeam != null)) return true;
      // HTTP (including SSH and this computer) reports the version in its
      // boot graph. Only consult it when there is no session to inspect.
      if (sessions.isEmpty && version == null && !connection.isLocal) {
        final release = ref.watch(webBootProvider.select((s) => s.asData?.value?.release?.version));
        if (release != null && compareSemver(release, '0.3.0-0') >= 0) return true;
      }
    } else {
      final leadId = ref.watch(subagentParentProvider(id))?.address.parentSessionId ?? id;
      if (ref.watch(hostSessionsProvider.select((all) => all[leadId]?.projections.agentTeam != null))) return true;
    }
    // DSH 0.2 offers teams through a plugin.
    return ref.watch(agentTeamBundleProvider.select((bundle) => bundle.value != null));
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = context.l10n;
    final sessionId = this.sessionId;
    final phoneOn = dsh && ref.watch(phoneProvider.select((s) => s.status.enabled));
    final team = dsh && _offersTeam(ref, sessionId);
    final pasteImage = offersImagePaste(ref);
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        plusSourceTiles(context, files: files, generate: generate, call: call),
        _PluginTools(dsh: dsh, backend: backend),
        if (pasteImage || commands != null)
          Padding(
            padding: const EdgeInsets.fromLTRB(PlusPanelMetrics.side, 12, PlusPanelMetrics.side, 0),
            child: Wrap(
              spacing: PlusPanelMetrics.gap,
              children: [
                if (pasteImage)
                  ActionChip(
                    avatar: const Icon(AppIcons.paste, size: 18),
                    label: Text(l10n.chatPasteImage),
                    onPressed: () => Navigator.pop(context, const AttachChoice(AttachSource.clipboard)),
                  ),
                if (commands case final commands?) ...[
                  ActionChip(
                    label: Text('/ ${l10n.activitySlashCommands}'),
                    onPressed: () => Navigator.pop(context, const SlashChoice('/')),
                  ),
                  for (final name in [
                    for (final c in commands)
                      if (c.kind == SlashCommandKind.host && (c.name == 'plan' || c.name == 'goal')) c.name,
                    ?compactCommandName(commands),
                  ])
                    ActionChip(
                      key: ValueKey('plus-slash-$name'),
                      label: Text('/$name'),
                      onPressed: () => Navigator.pop(context, SlashChoice('/$name ')),
                    ),
                ],
              ],
            ),
          ),
        if (dsh && sessionId != null && ref.exists(workspaceVisitsProvider))
          RecentWorkspaceFiles(
            sessionId: sessionId,
            onOpen: (visit) => Navigator.pop(context, RecentFileChoice(visit)),
          ),
        if (sessionId != null || contextUse.fraction != null || team) ...[
          const SizedBox(height: 16),
          _ThisChatCard(
            sessionId: dsh ? sessionId : null,
            contextUse: contextUse,
            team: team,
            autoRead: autoRead,
            branchCurrent: branchCurrent,
          ),
        ],
        if (phoneOn) ...[const SizedBox(height: 24), const _PhoneCard()],
        if (dsh &&
            ref.watch(operatingSystemProvider) == 'ohos' &&
            ref.watch(systemActionsProvider.select((s) => s.enabled))) ...[
          const SizedBox(height: 24),
          const _SystemActionsCard(),
        ],
        const SizedBox(height: 20),
      ],
    );
  }
}

/// Plugins' tools on the attachment tiles' grid, four to a row; nothing without any.
class _PluginTools extends ConsumerWidget {
  const _PluginTools({required this.dsh, required this.backend});

  final bool dsh;
  final String backend;

  static const _perRow = 4;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    // Pure agent-host without a host bridge degrades silently without cold-booting DSH.
    if (!dsh && ref.watch(nativeBridgeProvider) == null) return const SizedBox.shrink();
    final tools = ref.watch(nativeComposerToolsForBackendProvider(backend));
    if (tools.isEmpty) return const SizedBox.shrink();
    return Padding(
      key: const ValueKey('plus-plugin-tools'),
      padding: const EdgeInsets.fromLTRB(PlusPanelMetrics.side, 16, PlusPanelMetrics.side, 0),
      child: Column(
        spacing: PlusPanelMetrics.gap,
        children: [
          for (var start = 0; start < tools.length; start += _perRow)
            Row(
              spacing: PlusPanelMetrics.gap,
              children: [
                for (var i = start; i < start + _perRow; i++)
                  Expanded(
                    child: i < tools.length
                        ? PlusTile(
                            key: ValueKey('plus-tool|${tools[i].package}|${tools[i].id}'),
                            icon: tools[i].icon ?? AppIcons.plugin,
                            label: tools[i].label,
                            tint: 1,
                            onTap: () => Navigator.pop(context, NativeToolChoice(tools[i])),
                          )
                        : const SizedBox.shrink(),
                  ),
              ],
            ),
        ],
      ),
    );
  }
}

/// One attachment tile: a 60 coloured square and its name, the whole tile
/// the tap target.
class PlusTile extends StatelessWidget {
  const PlusTile({super.key, required this.icon, required this.label, required this.tint, required this.onTap});

  final IconData icon;
  final String label;
  final int tint;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = DshColors.of(context);
    final bg = colors.identity[tint % colors.identity.length];
    final fg = colors.onIdentity[tint % colors.onIdentity.length];
    return Semantics(
      button: true,
      label: label,
      onTap: onTap,
      excludeSemantics: true,
      child: InkWell(
        onTap: onTap,
        customBorder: AppShape.card,
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 10),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                width: PlusPanelMetrics.square,
                height: PlusPanelMetrics.square,
                decoration: ShapeDecoration(color: bg, shape: Squircle.border(AppShape.lg)),
                child: Icon(icon, size: 26, color: fg),
              ),
              const SizedBox(height: 8),
              Text(label, maxLines: 1, overflow: TextOverflow.ellipsis, style: theme.textTheme.labelLarge),
            ],
          ),
        ),
      ),
    );
  }
}

/// 本对话: context usage, and for DSH the preset, plan mode and team.
class _ThisChatCard extends ConsumerWidget {
  const _ThisChatCard({
    required this.sessionId,
    required this.contextUse,
    required this.team,
    required this.branchCurrent,
    this.autoRead,
  });

  final bool branchCurrent;

  final bool? autoRead;

  final String? sessionId;
  final ContextUse contextUse;
  final bool team;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = context.l10n;
    final sessionId = this.sessionId;
    final preset = sessionId == null ? null : ref.watch(sessionModesProvider(sessionId).select((m) => m.preset));
    return ListPageCard(
      title: l10n.nearbyThisChat,
      margin: const EdgeInsets.symmetric(horizontal: PlusPanelMetrics.side),
      children: [
        if (contextUse.fraction case final fraction?)
          PanelContextRow(
            key: const ValueKey('plus-context'),
            fraction: fraction,
            used: contextUse.used,
            window: contextUse.window,
            hasTokens: true,
            facts: const [],
            onTap: () => Navigator.pop(context, const ContextChoice()),
          ),
        if (sessionId != null) ...[
          if (branchCurrent)
            ListPageRow(
              title: l10n.chatBranchCurrent,
              subtitle: l10n.chatBranchCurrentHint,
              subtitleMaxLines: 5,
              onTap: () => Navigator.pop(context, const BranchCurrentChoice()),
            ),
          ListPageRow(
            title: l10n.featuresPermissions,
            value: switch (preset) {
              final preset? => permissionName(preset),
              null => null,
            },
            onTap: () => SheetNavigator.of(context).push((_) => SessionPermissionPage(sessionId: sessionId)),
          ),
          PlanModeRow(sessionId: sessionId),
          if (autoRead case final enabled?)
            ListPageRow(
              title: l10n.speechAutoRead,
              subtitle: l10n.speechAutoReadHint,
              subtitleMaxLines: 4,
              onTap: () => Navigator.pop(context, AutoReadChoice(!enabled)),
              trailing: Switch.adaptive(
                value: enabled,
                onChanged: (value) => Navigator.pop(context, AutoReadChoice(value)),
              ),
              chevron: false,
            ),
        ],
        if (team)
          ListPageRow(
            key: const ValueKey('plus-team'),
            title: sessionId == null ? l10n.botsCreateChatForTeam : l10n.botsAgentTeam,
            onTap: () => Navigator.pop(context, const TeamChoice()),
          ),
      ],
    );
  }
}

/// 计划模式 as a switch row: [sessionId]'s, switched with `/plan`. The ＋ panel and
/// the side panel's 信息 both show it.
class PlanModeRow extends ConsumerStatefulWidget {
  const PlanModeRow({super.key, required this.sessionId, this.icon});

  final String sessionId;
  final IconData? icon;

  @override
  ConsumerState<PlanModeRow> createState() => _PlanModeRowState();
}

class _PlanModeRowState extends ConsumerState<PlanModeRow> {
  /// Asked for and not yet in the log (a switch mid-turn lands at the next
  /// step); null follows the log.
  bool? _plan;
  bool _busy = false;

  Future<void> _togglePlan(bool next) async {
    if (_busy) return;
    Feel.toggle(next);
    setState(() {
      _busy = true;
      _plan = next;
    });
    final ok = await ref.read(chatProvider(widget.sessionId).notifier).runCommand(next ? '/plan' : '/plan off');
    if (!mounted) return;
    setState(() {
      _busy = false;
      if (!ok) _plan = null;
    });
  }

  @override
  Widget build(BuildContext context) {
    final logged = ref.watch(sessionModesProvider(widget.sessionId).select((m) => m.plan));
    if (_plan == logged) _plan = null;
    final plan = _plan ?? logged;
    return MergeSemantics(
      child: ListPageRow(
        icon: widget.icon,
        title: context.l10n.hubSessionPlanMode,
        onTap: _busy ? null : () => unawaited(_togglePlan(!plan)),
        trailing: Switch.adaptive(value: plan, onChanged: _busy ? null : (v) => unawaited(_togglePlan(v))),
      ),
    );
  }
}

/// 手机操控: how phone actions are confirmed.
class _PhoneCard extends ConsumerWidget {
  const _PhoneCard();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = context.l10n;
    final mode = ref.watch(phoneProvider.select((s) => s.policies?.confirmMode));
    return ListPageCard(
      title: l10n.phoneControlTitle,
      margin: const EdgeInsets.symmetric(horizontal: PlusPanelMetrics.side),
      children: [
        ListPageRow(
          title: l10n.phoneConfirmTitle,
          value: mode?.label,
          onTap: mode == null ? null : () => SheetNavigator.of(context).push((_) => const _ConfirmModePage()),
        ),
      ],
    );
  }
}

/// 系统操作: confirmed the way the chat's permissions say, so there is no mode to
/// pick here; the row opens its page.
class _SystemActionsCard extends StatelessWidget {
  const _SystemActionsCard();

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    return ListPageCard(
      title: l10n.systemActionsTitle,
      margin: const EdgeInsets.symmetric(horizontal: PlusPanelMetrics.side),
      children: [
        ListPageRow(
          title: l10n.systemActionsConfirmTitle,
          value: l10n.systemActionsConfirmValue,
          onTap: () => Navigator.of(
            context,
            rootNavigator: true,
          ).push(MaterialPageRoute<void>(builder: (_) => const SystemActionsPage())),
        ),
      ],
    );
  }
}

/// 本对话的权限: the four presets, then what new conversations start with.
class SessionPermissionPage extends ConsumerStatefulWidget {
  const SessionPermissionPage({super.key, required this.sessionId});

  final String sessionId;

  @override
  ConsumerState<SessionPermissionPage> createState() => _SessionPermissionPageState();
}

class _SessionPermissionPageState extends ConsumerState<SessionPermissionPage> {
  /// Picked here and not yet in the log.
  ({ChatDraftOwner owner, String sessionId, String value})? _picked;
  bool _busy = false;

  void _toast(String text) => ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(content: Text(text)));

  Future<void> _pick(String value, String? current) async {
    if (_busy) return;
    final pick = await confirmPermissionWrite(ref, value, () => widget.sessionId, selected: current);
    if (pick == null || !mounted) return;
    setState(() {
      _busy = true;
      _picked = (owner: ref.read(chatDraftOwnerProvider), sessionId: widget.sessionId, value: value);
    });
    final ok = await ref.read(chatProvider(widget.sessionId).notifier).runCommand('/permission $value');
    if (ok) pick.onApplied?.call();
    if (!mounted) return;
    ref.invalidate(permissionStateProvider(widget.sessionId));
    setState(() {
      _busy = false;
      if (!ok) _picked = null;
    });
    if (!ok) _toast(context.l10n.featuresSwitchFailed);
  }

  Future<void> _makeDefault(String value, int revision) async {
    if (_busy) return;
    final pick = await confirmPermissionWrite(ref, value, () => widget.sessionId, asDefault: true);
    if (pick == null || !mounted) return;
    setState(() => _busy = true);
    final problem = await writePermissionDefault(ref, pick.client, value, revision);
    if (!mounted) return;
    ref.invalidate(permissionStateProvider(widget.sessionId));
    setState(() => _busy = false);
    if (problem != null) _toast(problem);
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    final dsh = DshColors.of(context);
    final async = ref.watch(permissionStateProvider(widget.sessionId));
    final logged = ref.watch(sessionModesProvider(widget.sessionId)).preset;
    final state = async.value;
    if (_picked case final pick?) {
      if (pick.sessionId != widget.sessionId ||
          pick.owner != ref.watch(chatDraftOwnerProvider) ||
          pick.value == (logged ?? state?.current)) {
        _picked = null;
      }
    }
    final current = _picked?.value ?? logged ?? state?.current;

    final Widget body;
    if (state == null) {
      body = SizedBox(
        height: 160,
        child: Center(
          child: async.hasError
              ? Text(
                  l10n.featuresPermissionsReadFailed,
                  style: theme.textTheme.bodyMedium?.copyWith(color: dsh.textTertiary),
                )
              : const SizedBox.square(dimension: 20, child: CircularProgressIndicator(strokeWidth: 2)),
        ),
      );
    } else {
      final effectiveDefault = ref.watch(newChatPermissionProvider(state));
      final defaults = state.defaultOptions ?? state.options.where((o) => o.value != 'auto').toList();
      final revision = state.defaultRevision;
      final canDefault =
          current != null && current != effectiveDefault && revision != null && defaults.any((o) => o.value == current);
      body = Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SheetGroup(
            children: [
              for (final o in state.options)
                Semantics(
                  selected: o.value == current,
                  inMutuallyExclusiveGroup: true,
                  child: ListPageRow(
                    title: permissionName(o.value, o.name),
                    subtitle: permissionHint(o.value, o.description),
                    onTap: _busy ? null : () => unawaited(_pick(o.value, current)),
                    trailing: o.value == current
                        ? Icon(AppIcons.selected, size: 22, color: theme.colorScheme.primary)
                        : o.value == 'danger-full-access'
                        ? Icon(AppIcons.permissionRisky, size: 18, color: dsh.warning)
                        : const SizedBox.square(dimension: 22),
                  ),
                ),
            ],
          ),
          const SizedBox(height: 8),
          Text(
            l10n.nearbyNewChatDefault(permissionName(effectiveDefault)),
            textAlign: TextAlign.center,
            style: theme.textTheme.bodySmall?.copyWith(color: dsh.textTertiary),
          ),
          if (canDefault)
            Center(
              child: TextButton(
                onPressed: _busy ? null : () => unawaited(_makeDefault(current, revision)),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(l10n.nearbySetAsDefault),
                    const SizedBox(width: 2),
                    const Icon(AppIcons.disclosure, size: 14),
                  ],
                ),
              ),
            ),
        ],
      );
    }
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [SheetTitleBar(l10n.nearbyPermissionTitle), body, const SizedBox(height: 16)],
    );
  }
}

/// 确认方式 inside the panel: the three modes; 始终免确认 asks first.
class _ConfirmModePage extends ConsumerWidget {
  const _ConfirmModePage();

  Future<void> _pick(BuildContext context, WidgetRef ref, PhoneConfirmMode next, PhoneConfirmMode? current) async {
    if (next == current) return;
    final sheet = SheetNavigator.of(context);
    final messenger = ScaffoldMessenger.maybeOf(context);
    final failed = context.l10n.phoneConfirmSaveFailed;
    if (next == PhoneConfirmMode.always) {
      final ok = await confirmRisk(context, RiskNotices.phoneConfirmAlways);
      if (!ok || !context.mounted) return;
    }
    final done = await ref.read(phoneProvider.notifier).setConfirmMode(next);
    if (!done) {
      messenger?.showSnackBar(SnackBar(content: Text(failed)));
      return;
    }
    if (sheet.mounted && sheet.canPop) sheet.pop();
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = context.l10n;
    final current = ref.watch(phoneProvider.select((s) => s.policies?.confirmMode));
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SheetTitleBar(l10n.phoneConfirmTitle),
        SheetGroup(
          children: [
            for (final mode in PhoneConfirmMode.values)
              Semantics(
                selected: mode == current,
                inMutuallyExclusiveGroup: true,
                child: ListPageRow(
                  icon: mode.icon,
                  title: mode.label,
                  subtitle: mode.detail,
                  chevron: false,
                  trailing: mode == current
                      ? Icon(AppIcons.selected, size: 22, color: Theme.of(context).colorScheme.primary)
                      : const SizedBox.square(dimension: 22),
                  onTap: () => unawaited(_pick(context, ref, mode, current)),
                ),
              ),
          ],
        ),
        const SizedBox(height: 16),
      ],
    );
  }
}
