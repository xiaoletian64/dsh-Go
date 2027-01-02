// The ways in from the rest of the phone, sent where they
// belong —
//
//   share sheet        a lone `.dshgo` file or a share link → the share-code
//                      importer (as if opened); a hosted conversation link →
//                      its replay; a lone character card → 酒馆; anything
//                      else → a draft (新对话 by default, or choose a chat)
//   Android drop       add files to the visible chat draft captured at drop time
//   launcher shortcut  新对话 / 语音输入 → 新对话 (listening) · a recent
//                      conversation → that conversation, on its host
//   Quick Settings     新对话
//   pet screenshot     新对话 with the image attached, focused and unsent
//   companion phone    back to her room when the task was asked for there;
//   task               otherwise the app as it was
//   a file opened with the app that no feature claims → the same draft choice
//
// and keeps the launcher's recent conversations current. Bridges:
// lib/links/share_intake.dart, lib/links/launcher_entries.dart; the composer
// side: lib/state/compose_inbox.dart.
//
// Arrivals wait for this widget (the home shell): during the splash or
// onboarding they are held, natively and in the bridges.

import 'dart:async';
import 'dart:io';

import 'package:dsh_tavern/dsh_tavern.dart' show isDeepSeekExport;
import 'package:flutter/foundation.dart' show compute;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../companion/companion_state.dart' show companionSessionFilterProvider, companionSessionsProvider;
import '../../l10n/l10n.dart';
import '../../links/app_links.dart';
import '../../links/launcher_entries.dart';
import '../../links/share_intake.dart';
import '../../pets/pet_prefs.dart';
import '../../state/agent_activity_state.dart' show agentTarget;
import '../../state/agent_backend_state.dart' show activeAgentBackendProvider;
import '../../state/android_features.dart';
import '../../state/attachments.dart';
import '../../state/compose_inbox.dart';
import '../../state/draft_store.dart';
import '../../state/hosts_state.dart';
import '../../state/notify_state.dart' show chatAlertsProvider, voiceCallOpenProvider;
import '../../state/phone_skill_draft_target.dart';
import '../../state/sessions_state.dart';
import '../../state/settings_state.dart';
import '../common/discard_guard.dart';
import '../companion/companion_page.dart';
import '../companion/companion_tasks_page.dart';
import '../tavern/tavern_deepseek_import.dart';
import '../tavern/tavern_intake.dart';
import 'share_chat_sheet.dart';

/// Draws nothing. Put it once in the home shell's stack, next to [LinkHost].
class SystemEntryHost extends ConsumerStatefulWidget {
  const SystemEntryHost({super.key, this.onReveal, this.chatVisible});

  /// The sessions drawer or quick panel can hide a still-selected chat.
  final bool Function()? chatVisible;

  /// Brings the chat out from under the sessions drawer (false: at once).
  final ValueChanged<bool>? onReveal;

  @override
  ConsumerState<SystemEntryHost> createState() => _SystemEntryHostState();
}

class _SystemEntryHostState extends ConsumerState<SystemEntryHost> {
  late final ShareIntake _intake;
  StreamSubscription<IncomingShare>? _shares;
  StreamSubscription<LauncherEntry>? _entries;
  VoidCallback? _offFiles;
  VoidCallback? _offAsk;
  int _entryGeneration = 0;
  int _lastDraftEntry = 0;

  @override
  void initState() {
    super.initState();
    _intake = ref.read(shareIntakeProvider)..dropTarget = _dropTarget;
    _shares = _intake.shares.listen((share) => unawaited(_onShare(share)));
    _entries = ref.read(launcherBridgeProvider).entries.listen((entry) => unawaited(_onEntry(entry)));
    final router = ref.read(linkRouterProvider);
    _offFiles = router.registerFileFallback(_onFile);
    _offAsk = router.registerLinkHandler('ask', _onAsk);
    ref.listenManual(recentShortcutsProvider, (_, recents) {
      if (recents != null) {
        unawaited(ref.read(launcherBridgeProvider).setRecent(recents));
      }
    }, fireImmediately: true);
  }

  @override
  void dispose() {
    if (_intake.dropTarget == _dropTarget) _intake.dropTarget = null;
    unawaited(_shares?.cancel());
    unawaited(_entries?.cancel());
    _offFiles?.call();
    _offAsk?.call();
    super.dispose();
  }

  String? _dropTarget() {
    if (widget.chatVisible?.call() == false || ModalRoute.isCurrentOf(context) == false) return null;
    final session = ref.read(currentSessionProvider);
    if (session == null || ref.read(activeAgentBackendProvider) != null) return null;
    return ref.read(chatDraftOwnerProvider).keyFor(session);
  }

  // External dictation supplies draft text only. The app owns the destination.
  Future<bool> _onAsk(Uri uri) async {
    if (uri.scheme != appLinkScheme || (uri.path.isNotEmpty && uri.path != '/')) return false;
    final text = uri.queryParameters['q'];
    if (text == null || text.trim().isEmpty) return false;
    if (!await _showChat() || !mounted) return true;
    final key = ref.read(chatDraftOwnerProvider).keyFor(ref.read(currentSessionProvider));
    ref.read(composeInboxProvider.notifier).push(ComposeRequest(text: text, targetDraftKey: key));
    return true;
  }

  Future<void> _onShare(IncomingShare share) async {
    // A share code goes to its importer, the same way as when it's opened.
    if (share.shareCodeFile case final file?) {
      ref.read(appLinksProvider).add(Uri.file(file.path));
      return;
    }
    if (share.hostedLink case final link?) {
      ref.read(appLinksProvider).add(link);
      return;
    }
    if (share.shareLink case final link?) {
      ref.read(appLinksProvider).add(link.appLink);
      return;
    }
    final agent = share.dropTarget == null ? ref.read(agentShareTargetProvider) : null;
    // A lone character card goes to 酒馆.
    if (share.files case [final file]
        when share.skipped.isEmpty && await isTavernCardFile(File(file.path), file.name)) {
      final ui = ref.read(linkRouterProvider).context ?? (mounted ? context : null);
      if (ui != null && ui.mounted) await openTavernCardFile(ui, ref, File(file.path), file.name);
      // HarmonyOS's inbox holds the batch until it is used: the card has been read.
      if (share.consumption case final consumption?) unawaited(consumption.finish());
      return;
    }
    // DeepSeek's chat export goes to 酒馆 too, to be continued there.
    if (share.files case [final file]
        when share.skipped.isEmpty &&
            file.name.toLowerCase().endsWith('.zip') &&
            await compute(isDeepSeekExport, file.path)) {
      final ui = ref.read(linkRouterProvider).context ?? (mounted ? context : null);
      if (ui != null && ui.mounted) await takeInDeepSeekExport(ui, ref, path: file.path);
      if (share.consumption case final consumption?) unawaited(consumption.finish());
      return;
    }
    // Android's native side keeps only a few unread shares, dropping the oldest
    // as the next arrives, with no way to say one is still wanted: read it now.
    final os = ref.read(operatingSystemProvider);
    final deferred = os == 'ohos' || os == 'ios';
    if (agent != null) {
      return _placeAgentShare(
        agent,
        (held) => ComposeRequest.fromShare(share, heldBytes: held),
        discard: deferred ? () => ComposeRequest.discardShare(share) : null,
      );
    }
    if (share.dropTarget == null && _chooseShareChat) {
      // Android's short-lived cache must be read even while a previous
      // destination picker is up. The actual draft budget is checked at merge.
      final eager = deferred ? null : ComposeRequest.fromShare(share);
      return _placeShare(
        (held) => eager ?? ComposeRequest.fromShare(share, heldBytes: held),
        sessionHint: share.sessionHint,
        selection: os == 'android' && share.selection,
        discard: deferred ? () => ComposeRequest.discardShare(share) : null,
      );
    }
    if (!deferred) {
      // Only a real Android drop can name a draft. A slow copy must not
      // attach to a different chat selected while the provider was reading.
      final target = share.dropTarget != null && share.dropTarget == _dropTarget() ? share.dropTarget : null;
      final draft = ref.read(draftStoreProvider).drafts[target ?? 'new'];
      final request = await ComposeRequest.fromShare(
        share,
        targetDraftKey: target,
        heldBytes: totalAttachmentBytes(draft?.attachments ?? const []),
      );
      if (mounted) await _compose(request);
      return;
    }
    // HarmonyOS's and iOS's inboxes hold a batch until it is used. Read after
    // the answer: shares arriving behind an unanswered 「放弃修改？」 wait in the
    // cache, not in memory.
    await _showChat();
    if (!mounted) return ComposeRequest.discardShare(share);
    final request = await ComposeRequest.fromShare(share, heldBytes: _heldDraftBytes);
    if (mounted) ref.read(composeInboxProvider.notifier).push(request);
  }

  /// Android's short-lived cache must be read before asking about edits.
  /// Deferred inboxes can wait for the answer before bringing files into memory.
  Future<void> _placeAgentShare(
    AgentShareTarget target,
    Future<ComposeRequest> Function(int held) read, {
    VoidCallback? discard,
  }) async {
    bool current() => ref.read(agentShareTargetProvider) == target;
    if (discard != null) await _showChat(current: current);
    if (!mounted) return discard?.call();
    final draft = ref.read(draftStoreProvider).drafts[target.draftKey];
    final request = await read(totalAttachmentBytes(draft?.attachments ?? const []));
    if (!mounted) return;
    if (discard == null && current()) await _showChat(current: current);
    if (mounted) ref.read(agentShareInboxProvider(target).notifier).push(request);
  }

  bool get _chooseShareChat =>
      ref.read(settingsProvider).chooseShareChat && ref.read(activeAgentBackendProvider) == null;

  // Destination sheets take turns: opening a second one would dismiss the
  // first via _showChat, losing the first share.
  Future<void>? _lastChoice;

  Future<void> _placeShare(
    Future<ComposeRequest> Function(int held) read, {
    String? sessionHint,
    bool selection = false,
    VoidCallback? discard,
  }) async {
    final previous = _lastChoice;
    final done = Completer<void>();
    _lastChoice = done.future;
    try {
      if (previous != null) await previous;
      final revealed = await _showChat();
      if (!mounted) return discard?.call();
      final choice = revealed
          ? await chooseShareChat(context, sessionHint: sessionHint, selection: selection)
          : (owner: ref.read(chatDraftOwnerProvider), session: null, instruction: null);
      if (!mounted || choice == null) return discard?.call();

      final key = choice.owner.keyFor(choice.session);
      final draft = ref.read(draftStoreProvider).drafts[key];
      final request = await read(totalAttachmentBytes(draft?.attachments ?? const []));
      if (!mounted) return;
      final session = choice.session;
      String? target;
      if (session != null &&
          choice.owner == ref.read(chatDraftOwnerProvider) &&
          ref.read(activeAgentBackendProvider) == null &&
          (request.text.isNotEmpty || request.attachments.isNotEmpty)) {
        if (session != ref.read(currentSessionProvider)) ref.read(currentSessionProvider.notifier).select(session);
        target = key;
      }
      ref.read(composeInboxProvider.notifier).push(request.forDraft(target, instruction: choice.instruction));
    } finally {
      done.complete();
    }
  }

  // Without a choice, the new draft's existing attachments count against intake.
  int get _heldDraftBytes =>
      totalAttachmentBytes(ref.read(draftStoreProvider).drafts['new']?.attachments ?? const []);

  Future<void> _onEntry(LauncherEntry entry) async {
    // A call can start after Android has launched a return but before the intent is delivered.
    bool keepCall() => entry.phoneReturn && ref.read(voiceCallOpenProvider);
    if (keepCall()) return;
    final generation = ++_entryGeneration;
    var selection = entry is OpenChatEntry && entry.draftId != null
        ? ref.read(currentSessionProvider.notifier).selectionRevision
        : null;
    if (selection != null) _lastDraftEntry = generation;
    bool current() =>
        mounted &&
        !keepCall() &&
        generation >= _lastDraftEntry &&
        (selection == null ||
            (generation == _entryGeneration &&
                ref.read(currentSessionProvider.notifier).selectionRevision == selection));
    if (entry is OpenChatEntry) {
      // A cold start may still be reading her saved sessions.
      await ref.read(companionSessionsProvider.notifier).ready;
      if (!current()) return;
      entry = entry.forCompanion(ref.read(companionSessionFilterProvider), active: ref.read(activeHostProvider));
    }
    switch (entry) {
      case NewChatEntry(:final voice, :final text):
        // The microphone opens only for an app on screen; the shortcut's
        // intent can arrive a beat before Flutter hears it is resumed.
        if (voice) await _untilResumed();
        if (mounted) await _compose(ComposeRequest(text: text, voice: voice));
      case ScreenshotEntry(:final path):
        final session = ref.read(currentSessionProvider);
        final owner = ref.read(chatDraftOwnerProvider);
        final share = IncomingShare(files: [SharedFile(path: path, name: path.split('/').last)]);
        if (ref.read(agentShareTargetProvider) case final agent?) {
          // A screenshot is an editable draft, just like a shared image. Pin
          // the host and engine before reading the short-lived capture.
          return _placeAgentShare(agent, (held) async {
            final request = await ComposeRequest.fromShare(share, heldBytes: held);
            if (mounted) await _untilResumed();
            return request;
          });
        }
        await ref.read(petPrefsProvider.notifier).ready;
        if (!mounted) return ComposeRequest.discardShare(share);
        // A screenshot shortcut explicitly asks to open a draft, even when
        // the cached file is gone. A regular share has no such destination.
        final here = ref.read(petPrefsProvider).screenshotHere && ref.read(activeAgentBackendProvider) == null;
        final target = owner.keyFor(here ? session : null);
        final draft = ref.read(draftStoreProvider).drafts[target];
        // Reuse share intake's validation and cache cleanup; unlike an opened
        // file, this copy belongs only to this pending attachment.
        final request = await ComposeRequest.fromShare(
          share,
          targetDraftKey: target,
          heldBytes: totalAttachmentBytes(draft?.attachments ?? const []),
        );
        await _untilResumed();
        if (mounted) await _compose(request);
      case OpenChatEntry(:final host, :final sessionId, :final draftId):
        if (!await _showChat(current: current) || !current()) return;
        if (host.kind == HostKind.ssh) {
          final selection = ref.read(currentSessionProvider.notifier).selectionRevision;
          await ref.read(hostsProvider.notifier).ready;
          if (!mounted || generation != _entryGeneration) return;
          if (ref.read(currentSessionProvider.notifier).selectionRevision != selection) return;
          final hosts = ref.read(hostsProvider);
          if (hosts.sshById(host.id) == null) {
            final problem = hosts.loaded ? appL10n.shellChatGone : appL10n.commonFailedTryAgain;
            ref.read(composeInboxProvider.notifier).push(ComposeRequest(problems: [problem]));
            return;
          }
        }
        if (draftId == null && agentTarget(host, sessionId) != null) {
          ref.read(chatAlertsProvider.notifier).open(host, sessionId);
          return;
        }
        // Always select the host: it also stops a pending restore of the last
        // one from switching away on a cold start (as notification taps do).
        if (draftId != null && !ref.read(activeHostProvider).isLocal && ref.read(currentSessionProvider) != null) {
          final previousHost = ref.read(activeHostProvider);
          final session = ref.read(currentSessionProvider.notifier)..select(null);
          selection = session.selectionRevision;
          await WidgetsBinding.instance.endOfFrame;
          if (!mounted) return;
          if (!current() || ModalRoute.isCurrentOf(context) == false || ref.read(activeHostProvider) != previousHost) return;
        }
        ref.read(activeHostProvider.notifier).select(host);
        ref.read(currentSessionProvider.notifier).select(sessionId);
        if (draftId != null || ref.exists(phoneSkillDraftTargetProvider)) {
          ref.read(phoneSkillDraftTargetProvider.notifier).open(sessionId, draftId);
        }
      case OpenCompanionTaskEntry(:final taskId, :final taskRev):
        await _untilResumed();
        if (mounted) {
          await Navigator.of(context, rootNavigator: true).push(
            MaterialPageRoute<void>(
              builder: (_) => CompanionTasksPage(taskId: taskId, openedRevision: taskRev),
            ),
          );
        }
      case CompanionAssistantEntry():
        if (mounted) await openCompanionAssistant(context, ref, entry);
      case OpenCompanionEntry(:final room):
        // Never _showChat: closing the room would end her turn, and she is no chat.
        if (room && mounted && !keepCall()) await showCompanionRoom(context, ref);
    }
  }

  static Future<void> _untilResumed() async {
    final state = WidgetsBinding.instance.lifecycleState;
    if (state == null || state == AppLifecycleState.resumed) return;
    final resumed = Completer<void>();
    final listener = AppLifecycleListener(
      onResume: () {
        if (!resumed.isCompleted) resumed.complete();
      },
    );
    try {
      await resumed.future.timeout(const Duration(seconds: 3), onTimeout: () {});
    } finally {
      listener.dispose();
    }
  }

  /// A file opened with the app that no feature registered for.
  Future<bool> _onFile(Uri uri) async {
    if (uri.scheme != 'file') return false;
    if (ref.read(agentShareTargetProvider) case final target?) {
      await _placeAgentShare(target, (held) => ComposeRequest.fromFile(uri.toFilePath(), heldBytes: held));
      return true;
    }
    if (_chooseShareChat) {
      await _placeShare((held) => ComposeRequest.fromFile(uri.toFilePath(), heldBytes: held));
      return true;
    }
    final request = await ComposeRequest.fromFile(uri.toFilePath(), heldBytes: _heldDraftBytes);
    if (!mounted) return false;
    await _compose(request);
    return true;
  }

  /// A request can wait for the composer if a page with unsaved edits stays open.
  Future<void> _compose(ComposeRequest request) async {
    final revealed = await _showChat();
    if (!mounted) return;
    // Siri dictation needs the visible composer. Keeping an edit page open
    // cancels this voice request; text and files may still wait in its draft.
    if (!revealed && request.voice && ref.read(operatingSystemProvider) == 'ios') return;
    ref.read(composeInboxProvider.notifier).push(request);
  }

  /// Back to the chat: pages and sheets above it closed (unsaved edits only
  /// with the person's say-so), the drawer pushed away. False when they chose
  /// to stay.
  Future<bool> _showChat({bool Function()? current}) async {
    if (!mounted || !await DiscardGuard.confirmLeave(context) || !mounted || current?.call() == false) {
      return false;
    }
    widget.onReveal?.call(false);
    Navigator.of(context, rootNavigator: true).popUntil((route) => route.isFirst);
    return true;
  }

  @override
  Widget build(BuildContext context) => const SizedBox.shrink();
}
