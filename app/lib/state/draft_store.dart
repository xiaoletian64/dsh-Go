import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../clipboard/binary_text.dart';
import 'attachments.dart';
import 'hosts_state.dart';
import 'sessions_state.dart' show CurrentSessionController;

/// New conversations can still be moved to another host before sending.
/// An existing conversation may have been copied with its ID intact.
String chatDraftKey(HostRef host, String? sessionId, {String? sshTarget}) {
  if (sessionId == null) return 'new';
  if (host.isLocal || host.isThisComputer) return sessionId;
  final suffix = sshTarget == null ? '' : '@$sshTarget';
  return 'dsh:${host.kind.name}.${Uri.encodeComponent(host.id)}$suffix:$sessionId';
}

/// Keep credentials, addresses and launch commands out of draft keys. Changing
/// a label or a transport preference does not move a conversation.
String sshDraftTarget(SshHostConfig host) {
  final target = [
    host.host,
    host.port,
    host.user,
    host.dshMode.name,
    if (host.customDshHost) host.remoteHost,
    host.dshMode == SshDshMode.attachOnly ? host.remotePort : host.launchCommand.trim(),
    host.hostKeyType,
    host.hostKeyFingerprint,
  ];
  return sha256.convert(utf8.encode(jsonEncode(target))).toString();
}

typedef ChatDraftOwner = ({HostRef host, String? sshTarget});

extension ChatDraftOwnerKey on ChatDraftOwner {
  String keyFor(String? sessionId) => chatDraftKey(host, sessionId, sshTarget: sshTarget);
}

final chatDraftOwnerProvider = Provider<ChatDraftOwner>((ref) {
  final host = ref.watch(activeHostProvider);
  final config = host.kind == HostKind.ssh ? ref.watch(hostsProvider.select((s) => s.sshById(host.id))) : null;
  return (host: host, sshTarget: config == null ? null : sshDraftTarget(config));
});

/// What is in the composer of one conversation and not sent yet.
class ChatDraft {
  const ChatDraft({this.text = '', this.attachments = const [], required this.updatedAt});

  final String text;
  final List<DraftAttachment> attachments;
  final DateTime updatedAt;
}

class DraftState {
  const DraftState({this.drafts = const {}, this.loaded = false});

  /// By conversation draft key; `new` is the new-chat screen.
  final Map<String, ChatDraft> drafts;

  /// The saved texts are in (they arrive a moment after launch).
  final bool loaded;
}

/// Composer drafts per conversation. The text of the latest 30 survives a
/// restart; attachments only live as long as the app.
class DraftStore extends Notifier<DraftState> {
  static const preferenceKey = 'chat_drafts_v1';
  static const limit = 30;

  Timer? _write;
  Future<void> _writing = Future.value();
  final _forgotten = <String>{};
  Future<void>? _restored;
  // Null once preferences were read; until then, keep even cleared edits.
  Set<String>? _editedBeforeRestore = {};

  @override
  DraftState build() {
    ref.onDispose(() => _write?.cancel());
    _restored = _restore();
    return const DraftState();
  }

  Future<void> _restore() async {
    final restored = <String, ChatDraft>{};
    var readable = false;
    try {
      final prefs = await SharedPreferences.getInstance();
      readable = true;
      final raw = prefs.getString(preferenceKey);
      if (raw != null) {
        final saved = jsonDecode(raw) as Map;
        for (final MapEntry(:key, :value) in saved.entries) {
          // A picture pasted as its bytes (#1684) is no one's draft, and put
          // back in the composer it costs the launch: keep what was typed.
          if (value case {'t': String savedText, 'at': int at}) {
            final text = looksLikeBytes(savedText) ? typedBeforeBytes(savedText) : savedText;
            if (text.isEmpty) continue;
            try {
              restored[key as String] = ChatDraft(text: text, updatedAt: DateTime.fromMillisecondsSinceEpoch(at));
            } on ArgumentError {
              // A corrupt timestamp belongs to this entry alone.
              continue;
            }
          }
        }
        // Older versions used a bare ID on every host. Migrate a remote
        // draft only when the saved selection identifies that exact pair.
        final selection = prefs.getString(CurrentSessionController.selectionKey);
        if (selection != null) {
          final host = HostRef.decode(prefs.getString(ActiveHostController.prefsKey));
          final id = CurrentSessionController.savedSession(selection, host);
          final key = chatDraftKey(host, id);
          if (id != null &&
              key != id &&
              !restored.containsKey(key) &&
              restored.containsKey(id) &&
              saved[id]['scoped'] != true) {
            restored[key] = restored.remove(id)!;
          }
        }
        // Bind drafts from the host-id-only format to the saved account before
        // an in-place edit can attach the same id to a different machine.
        for (final config in HostsController.decodeSaved(prefs.getString(HostsController.prefsKey))) {
          final host = HostRef.ssh(config.id);
          final prefix = chatDraftKey(host, '');
          final keys = restored.keys.where((k) => k.startsWith(prefix)).toList();
          if (keys.isEmpty) continue;
          final target = sshDraftTarget(config);
          for (final key in keys) {
            final scoped = chatDraftKey(host, key.substring(prefix.length), sshTarget: target);
            final old = restored.remove(key)!;
            restored.putIfAbsent(scoped, () => old);
          }
        }
      }
    } catch (_) {
      // No preferences backend (tests) or an unreadable value: start empty.
    }
    if (!ref.mounted) return;
    if (readable) {
      _editedBeforeRestore?.forEach(restored.remove);
      _editedBeforeRestore = null;
    } else {
      _restored = null;
    }
    // Anything typed before the load finished wins.
    state = DraftState(
      drafts: _latest({...restored, ...state.drafts}..removeWhere((key, _) => _forgotten.contains(key))),
      loaded: true,
    );
  }

  Map<String, ChatDraft> _latest(Map<String, ChatDraft> drafts) {
    final entries = drafts.entries.toList()..sort((a, b) => b.value.updatedAt.compareTo(a.value.updatedAt));
    return Map.unmodifiable(Map.fromEntries(entries.take(limit)));
  }

  /// Two stacked chat pages can show the same conversation. Compare the
  /// complete draft, including a change of files with the same count.
  bool matches(String key, String text, List<DraftAttachment> attachments) {
    final current = state.drafts[key];
    return (current?.text ?? '') == text && listEquals(current?.attachments ?? const [], attachments);
  }

  /// Empty text and no attachments drops the slot.
  void save(String key, String text, List<DraftAttachment> attachments) {
    if (_forgotten.contains(key) || matches(key, text, attachments)) return;
    _editedBeforeRestore?.add(key);
    final next = {...state.drafts};
    if (text.isEmpty && attachments.isEmpty) {
      next.remove(key);
    } else {
      next[key] = ChatDraft(text: text, attachments: List.unmodifiable(attachments), updatedAt: DateTime.now());
    }
    state = DraftState(drafts: _latest(next), loaded: state.loaded);
    _scheduleWrite();
  }

  void clear(String key) {
    // An explicit clear can arrive before the saved text is available.
    if (!state.drafts.containsKey(key) && _editedBeforeRestore?.add(key) == true) {
      _scheduleWrite();
      return;
    }
    save(key, '', const []);
  }

  /// A deleted session cannot regain a draft through a late preferences load
  /// or the outgoing chat screen's save-on-selection/dispose callback.
  void forget(String key) {
    _forgotten.add(key);
    state = DraftState(drafts: Map.unmodifiable({...state.drafts}..remove(key)), loaded: state.loaded);
    _scheduleWrite();
  }

  void _scheduleWrite() {
    _write?.cancel();
    _write = Timer(const Duration(milliseconds: 400), () => unawaited(flush()));
  }

  /// Writes the texts now (also done 400 ms after the last change).
  Future<void> flush() {
    _write?.cancel();
    _write = null;
    // Each write replaces the entire map. A delayed save must finish before
    // a newer one can persist text changes and deletions.
    return _writing = _writing.then((_) => _persist());
  }

  Future<void> _persist() async {
    // Writing before the saved drafts are in would drop them.
    await _restored;
    if (_restored == null) {
      if (!ref.mounted) return;
      state = DraftState(drafts: state.drafts, loaded: false);
      _restored = _restore();
    }
    await _restored;
    if (!ref.mounted || _editedBeforeRestore != null) return;
    final json = jsonEncode({
      for (final MapEntry(:key, :value) in state.drafts.entries)
        if (value.text.isNotEmpty) key: {'t': value.text, 'at': value.updatedAt.millisecondsSinceEpoch, 'scoped': true},
    });
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(preferenceKey, json);
    } catch (_) {}
  }
}

final draftStoreProvider = NotifierProvider<DraftStore, DraftState>(DraftStore.new);
