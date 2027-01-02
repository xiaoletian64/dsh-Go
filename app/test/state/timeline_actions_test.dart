import 'dart:convert';

import 'package:dsh_app/state/attachments.dart';
import 'package:dsh_app/state/chat_state.dart';
import 'package:dsh_app/state/connection_state.dart';
import 'package:dsh_app/state/timeline_actions.dart';
import 'package:dsh_app/state/timeline_state.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../chat/support/harness.dart' show testApp;

class _Host extends DshConnection {
  _Host() : super(Uri.parse('http://timeline.invalid'));

  final actions = <String>[];
  final ids = <String>[];
  VoidCallback? afterSave;

  @override
  Future<DshHttpResponse> postJson(String path, Object? body, {Duration? timeout}) async {
    final request = body as Map;
    final payload = request['payload'] as Map;
    final action = payload['action'] as String;
    actions.add(action);
    ids.add(payload['id'] as String);
    if (action != 'delivery') afterSave?.call();
    final value = {
      'action': action,
      'dispatch': true,
      'annotation': {
        'id': payload['id'],
        'target': payload['target'],
        'text': payload['text'],
        'createdAt': 123456789,
        if (action == 'control') 'control': {'action': payload['intent'], 'delivery': 'sending'},
      },
    };
    return DshHttpResponse(
      200,
      'application/json',
      utf8.encode(
        jsonEncode({
          'type': 'server-response',
          'rpcId': request['rpcId'],
          'result': {'ok': true, 'value': value},
        }),
      ),
    );
  }
}

class _Chat extends ChatController {
  _Chat(super.sessionId, this.sent);
  final List<DshClient> sent;

  @override
  ChatState build() => const ChatState(loading: false);

  @override
  Future<bool> send(
    String text, {
    List<DraftAttachment> attachments = const [],
    SendMode mode = SendMode.now,
    bool verbatim = false,
    String? originalRequestId,
    Future<bool> Function(String requestId)? beforeDeliver,
    bool Function()? deliveryAllowed,
  }) async {
    sent.add(ref.read(activeConnectionProvider).value!.client);
    return true;
  }
}

void main() {
  const tree = TimelineTree(id: 'tree', title: 'same plan', tasks: []);
  const report = TimelineReport(id: 'report', level: 0, start: 1, end: 2, progress: []);
  for (final mode in ['same', 'pause', 'resume', 'before', 'loading', 'failed', 'note', 'report', 'control']) {
    testWidgets('timeline submission stays on its originating host ($mode)', (tester) async {
      final first = _Host();
      final second = _Host();
      final a = HostConnection(client: DshClient(first), isLocal: true);
      final b = HostConnection(client: DshClient(second), isLocal: true);
      addTearDown(a.client.close);
      addTearDown(b.client.close);
      AsyncValue<HostConnection?> current = AsyncData(a);
      late WidgetRef ref;
      final sent = <DshClient>[];
      await tester.pumpWidget(
        testApp(
          Consumer(
            builder: (_, r, _) {
              ref = r;
              return const SizedBox.shrink();
            },
          ),
          overrides: [
            activeConnectionProvider.overrideWith((_) => current),
            chatProvider.overrideWith2((id) => _Chat(id, sent)),
          ],
        ),
      );
      void change() {
        current = switch (mode) {
          // ignore: invalid_use_of_internal_member
          'loading' => const AsyncLoading<HostConnection?>().copyWithPrevious(current),
          // ignore: invalid_use_of_internal_member
          'failed' => AsyncError<HostConnection?>(StateError('offline'), StackTrace.current).copyWithPrevious(current),
          _ => AsyncData(b),
        };
        ref.invalidate(activeConnectionProvider);
      }

      final editor = TimelineEditor(ref, 'same-id');
      final before = const ['before', 'loading', 'failed'].contains(mode);
      final stays = const ['same', 'pause', 'resume'].contains(mode);
      if (before) {
        change();
      } else if (!stays) {
        first.afterSave = change;
      }
      final result = await switch (mode) {
        'report' => editor.noteReport(report, 'private note'),
        'control' || 'pause' => editor.control(tree, null, TimelineIntent.pause),
        'resume' => editor.control(tree, null, TimelineIntent.resume),
        _ => editor.note(tree, null, 'private note'),
      };
      expect(second.actions, isEmpty);
      expect(sent, stays ? [a.client] : isEmpty);
      if (mode == 'pause' || mode == 'resume') expect(first.actions, ['control', 'delivery']);
      expect(first.actions.isEmpty, before);
      if (!before) {
        // dsh-timeline/records.ts annotationId: the plugin's current note ID.
        expect(first.ids.first, matches(RegExp(r'^note-[0-9a-f]{16}$')));
        expect(first.ids.toSet(), hasLength(1), reason: 'delivery acknowledges the same control');
      }
      expect(
        result,
        before
            ? TimelineSent.unavailable
            : stays
            ? TimelineSent.sent
            : TimelineSent.savedOnly,
      );
    });
  }
}
