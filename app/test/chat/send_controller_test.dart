import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:dsh_app/state/attachments.dart';
import 'package:dsh_app/state/android_features.dart';
import 'package:dsh_app/state/chat_state.dart';
import 'package:dsh_app/state/connection_state.dart';
import 'package:dsh_app/state/hosts_state.dart';
import 'package:dsh_app/ui/chat/chat_list.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/harness.dart';

class _SelectedSshHost extends ActiveHostController {
  @override
  HostRef build() => const HostRef.ssh('pc');
}

class _EditableHosts extends HostsController {
  static const pc = SshHostConfig(id: 'pc', name: 'Work', host: 'alpha.test', user: 'me', hostKeyFingerprint: 'first');

  @override
  HostsState build() => const HostsState(loaded: true, ssh: [pc]);

  void replace(SshHostConfig host) => state = HostsState(loaded: true, ssh: [host]);
}

/// A [DshClient] that records the calls [ChatController.send] and the queue
/// actions make, and plays back a scripted event stream.
class _FakeClient extends DshClient {
  _FakeClient() : super(DshConnection(Uri.parse('http://127.0.0.1:9')));

  final events = StreamController<DshEvent>.broadcast();
  final prompts = <({int images, List<String> receipts, String? requestId, PromptMode mode})>[];
  final imageData = <List<Map<String, Object?>>>[];
  final uploads = <String?>[];
  final queue = <(String itemId, bool remove, bool steer)>[];
  var cancels = 0;

  /// Every call in order: `upload:<name>`, `prompt:<mode>:<text>`, `cancel`,
  /// `remove:<item>`, `steer:<item>`.
  final calls = <String>[];

  /// Refuse inline images like DSH does for a text-only model (V4 Pro).
  bool textOnlyModel = false;

  bool uploadsAllowed = true;
  bool workspaceUploadsAllowed = false;
  final uploadSteps = <({void Function(int)? progress, Completer<void> done})>[];
  bool holdUploads = false;
  Object? receiptError;
  Completer<FileReceipt>? receiptResult;
  Object? uploadError;
  Object? promptError;
  Object? cancelError;
  Completer<void>? cancelResult;
  Object? responseError;
  Completer<void>? answerGate;

  /// Holds the prompt's result until completed.
  Completer<String>? promptResult;

  @override
  bool supportsEndpoint(String endpoint) => endpoint != 'fileUploads/upload' || uploadsAllowed;

  @override
  bool get supportsWorkspaceUpload => workspaceUploadsAllowed;

  @override
  Future<WorkspaceUploadedFile> uploadWorkspaceFile(
    String sessionId,
    List<int> bytes, {
    required String name,
    void Function(int receivedBytes)? onProgress,
  }) async {
    calls.add('workspace:$name');
    if (holdUploads) {
      final done = Completer<void>();
      uploadSteps.add((progress: onProgress, done: done));
      await done.future;
    }
    if (uploadError case final error?) throw error;
    return WorkspaceUploadedFile(name: name, path: './$name', bytes: bytes.length);
  }

  @override
  Stream<DshEvent> watch(String sessionId, {WatchOptions options = const WatchOptions()}) => events.stream;

  @override
  Future<String> prompt(
    String sessionId,
    String text, {
    List<PromptImage> images = const [],
    List<String> fileReceiptIds = const [],
    String? requestId,
    PromptMode mode = PromptMode.queue,
    String? timeZone,
  }) async {
    imageData.add(images.map((image) => image.toJson()).toList());
    calls.add('prompt:${mode.wire}:$text');
    prompts.add((images: images.length, receipts: [...fileReceiptIds], requestId: requestId, mode: mode));
    if (textOnlyModel && images.isNotEmpty) {
      throw const DshRemoteException(
        'session/attachment-invalid',
        'Model "deepseek-v4-pro" does not support image input.',
        {'reason': 'MODEL_DOES_NOT_SUPPORT_IMAGES'},
      );
    }
    if (promptError case final e?) throw e;
    if (promptResult case final result?) return result.future;
    return requestId ?? 'r';
  }

  @override
  Future<FileReceipt> uploadFile(String sessionId, List<int> bytes, {String? name}) async {
    calls.add('upload:$name');
    uploads.add(name);
    if (receiptError case final error?) throw error;
    if (receiptResult case final result?) return result.future;
    return FileReceipt('receipt-$name', FileAttachment(name: name, bytes: bytes.length));
  }

  @override
  Future<void> cancel(String sessionId) async {
    calls.add('cancel');
    cancels++;
    if (cancelError case final e?) throw e;
    if (cancelResult case final result?) await result.future;
  }

  @override
  Future<void> respondApproval(ApprovalRequest request, ApprovalDecision decision) async {
    if (responseError case final e?) throw e;
  }

  @override
  Future<void> answerQuestion(UserQuestionRequest request, List<QuestionAnswer> answers) async {
    await answerGate?.future;
    if (responseError case final e?) throw e;
  }

  @override
  Future<void> updateQueue(
    String sessionId,
    String itemId, {
    String? editText,
    bool remove = false,
    bool steer = false,
  }) async {
    calls.add('${remove ? 'remove' : 'steer'}:$itemId');
    queue.add((itemId, remove, steer));
    if (gone.contains(itemId)) {
      throw const DshRemoteException('session/queue-item-not-found', 'queued item is no longer pending');
    }
  }

  /// Inbox items the agent already took (`updateQueue` answers not-found).
  final gone = <String>{};
}

void main() {
  late _FakeClient client;
  late ProviderContainer container;

  ChatController chat() => container.read(chatProvider('s1').notifier);
  ChatState state() => container.read(chatProvider('s1'));
  Future<void> settle() => Future<void>.delayed(const Duration(milliseconds: 60));

  Future<void> waitForChat(bool Function(ChatState) ready) async {
    final completed = Completer<void>();
    final subscription = container.listen(chatProvider('s1'), (_, next) {
      if (!completed.isCompleted && ready(next)) completed.complete();
    }, fireImmediately: true);
    try {
      await completed.future;
    } finally {
      subscription.close();
    }
  }

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    client = _FakeClient();
    container = ProviderContainer(
      overrides: [
        operatingSystemProvider.overrideWithValue('ios'),
        activeConnectionProvider.overrideWithValue(
          AsyncData<HostConnection?>(HostConnection(client: client, label: '本机', isLocal: true)),
        ),
      ],
    );
    // Keep the controller alive and listening for the whole test.
    container.listen(chatProvider('s1'), (_, _) {});
    // Real watch() always begins with a baseline. G54 now waits for it
    // before admitting sends; this fake must model the same contract.
    client.events.add(
      SessionSnapshotEvent.fromJson('s1', {
        'header': {'id': 's1'},
        'cursor': -1,
        'records': <Object?>[],
        'projections': {'asOfSeq': -1, 'values': <String, Object?>{}},
      }),
    );
    await container.pump();
    expect(state().controlReady, isTrue);
  });

  tearDown(() async {
    container.dispose();
    await client.events.close();
  });

  Future<void> inTestClock(WidgetTester tester) async {
    // Build the event subscription inside this test's fake clock, so the
    // normal 32ms publish timer is advanced by pump, never a wall wait.
    container.dispose();
    await client.events.close();
    client = _FakeClient();
    container = ProviderContainer(
      overrides: [
        activeConnectionProvider.overrideWithValue(
          AsyncData<HostConnection?>(HostConnection(client: client, label: '本机', isLocal: true)),
        ),
      ],
    );
    container.listen(chatProvider('s1'), (_, _) {});
    client.events.add(
      SessionSnapshotEvent.fromJson('s1', {
        'header': {'id': 's1'},
        'cursor': -1,
        'records': <Object?>[],
        'projections': {'asOfSeq': -1, 'values': <String, Object?>{}},
      }),
    );
    await tester.pump();
    expect(state().controlReady, isTrue);
  }

  final image = DraftAttachment.sniff('cat.png', tinyPng);
  final file = DraftAttachment.sniff('notes.md', Uint8List.fromList('hi'.codeUnits));

  group('images and a text-only model', () {
    test('a refused image goes again as a file, same request, with a notice', () async {
      client.textOnlyModel = true;
      final ok = await chat().send('看看这张图', attachments: [file, image]);

      expect(ok, isTrue);
      expect(client.uploads, ['notes.md', 'cat.png']);
      expect(client.prompts, hasLength(2));
      expect(client.prompts[0].images, 1);
      expect(client.prompts[1].images, 0);
      expect(client.prompts[1].receipts, ['receipt-notes.md', 'receipt-cat.png']);
      expect(client.prompts[1].requestId, client.prompts[0].requestId);
      expect(state().notice, contains('已按文件发送'));
      expect(state().error, isNull);

      chat().dismissNotice();
      expect(state().notice, isNull);
    });

    test('a model that reads images gets them inline, no notice', () async {
      expect(await chat().send('看看', attachments: [image]), isTrue);
      expect(client.prompts.single.images, 1);
      expect(client.uploads, isEmpty);
      expect(state().notice, isNull);
    });

    test('other refusals still fail the send and drop the bubble', () async {
      client.promptError = const DshRemoteException('session/agent-busy', 'busy', {'reason': 'x'});
      expect(await chat().send('你好', attachments: [image]), isFalse);
      expect(client.prompts, hasLength(1));
      expect(state().error, '发送失败：AI 正忙，稍后再试');
      expect(state().pending, isEmpty);
    });
  });

  group('Remote workspace uploads', () {
    setUp(() {
      client.uploadsAllowed = false;
      client.workspaceUploadsAllowed = true;
    });

    testWidgets('workspace progress follows each confirmed file without republishing chat', (tester) async {
      await inTestClock(tester);
      try {
        client
          ..uploadsAllowed = false
          ..workspaceUploadsAllowed = true
          ..holdUploads = true;
        final clip = DraftAttachment.sniff('clip.mp4', Uint8List(4));
        final sent = chat().send('read this', attachments: [file, clip]);
        await tester.pump();
        final pending = state();
        final harness = ChatHarness(session: 's1', states: {'s1': pending});
        await tester.pumpWidget(
          testApp(
            const Scaffold(body: ChatList(sessionId: 's1', topInset: 0, bottomInset: 0)),
            overrides: harness.overrides,
          ),
        );
        await pumpFrames(tester, 3);

        final notes = client.uploadSteps.single;
        notes.progress?.call(1);
        await tester.pump();
        expect(find.textContaining('50% · notes.md'), findsOneWidget);
        expect(state(), same(pending));

        notes.done.complete();
        await tester.pump();
        expect(client.uploadSteps, hasLength(2));
        final video = client.uploadSteps.last;
        video.progress?.call(1);
        await tester.pump();
        expect(find.textContaining('25% · clip.mp4'), findsOneWidget);
        expect(find.textContaining('50% · notes.md'), findsNothing);
        expect(client.prompts, isEmpty);
        video.done.complete();
        await tester.pump();
        expect(await sent, isTrue);
        await tester.pump();
        expect(find.textContaining('25% · clip.mp4'), findsNothing);
        expect(client.prompts, hasLength(1));
      } finally {
        container.dispose();
      }
    });

    test('only an explicit missing receipt endpoint can fall back to a workspace path', () async {
      client.uploadsAllowed = true;
      client.receiptError = const DshRemoteException('gateway/invocation-unavailable', 'missing', {
        'endpoint': 'fileUploads/upload',
      });
      expect(await chat().send('read this', attachments: [file, image]), isTrue);
      expect(client.calls.take(2), ['upload:notes.md', 'workspace:notes.md']);
      expect(client.calls.last, contains('"./notes.md"'));
      expect(client.prompts.single.receipts, isEmpty);
      expect(client.prompts.single.images, 1);
    });

    for (final error in const [
      DshTransportException('timeout'),
      DshCarrierLostException('lost'),
      DshProtocolException('no receipt'),
      DshRemoteException('RESPONSE_TOO_LARGE', 'large'),
      DshRemoteException('METHOD_NOT_ALLOWED', 'denied'),
      DshRemoteException('gateway/invocation-unavailable', 'other', {'endpoint': 'session/prompt'}),
    ]) {
      test('no workspace retry or prompt after $error', () async {
        client.uploadsAllowed = true;
        client.receiptError = error;
        expect(await chat().send('read this', attachments: [file]), isFalse);
        expect(client.calls, ['upload:notes.md']);
        expect(state().error, isNotNull);
      });
    }

    test('files supply workspace paths, never fictitious receipt IDs', () async {
      expect(await chat().send('read this', attachments: [file]), isTrue);
      expect(client.calls.first, 'workspace:notes.md');
      expect(client.calls.last, contains('"./notes.md"'));
      expect(client.prompts.single.receipts, isEmpty);
      expect(client.uploads, isEmpty);
    });

    test('file-only prompts still name the uploaded file', () async {
      expect(await chat().send('', attachments: [file]), isTrue);
      expect(client.calls.last, contains('"./notes.md"'));
      expect(client.prompts.single.receipts, isEmpty);
    });

    test('text-only fallback keeps file paths and the same prompt ID', () async {
      client.textOnlyModel = true;
      expect(await chat().send('read these', attachments: [file, image]), isTrue);
      expect(client.calls.where((call) => call.startsWith('workspace:')), ['workspace:notes.md', 'workspace:cat.png']);
      expect(client.prompts, hasLength(2));
      expect(client.prompts.last.images, 0);
      expect(client.prompts.last.receipts, isEmpty);
      expect(client.prompts.last.requestId, client.prompts.first.requestId);
      expect(client.calls.last, contains('"./notes.md"'));
      expect(client.calls.last, contains('"./cat.png"'));
    });

    test('progress coalesces repeated percentages and clears on failure', () async {
      client
        ..holdUploads = true
        ..uploadError = const DshTransportException('lost');
      final sent = chat().send('read this', attachments: [DraftAttachment.sniff('part.bin', Uint8List(1000))]);
      await settle();
      final upload = state().pending.single.upload!;
      var changes = 0;
      upload.addListener(() => changes++);
      final step = client.uploadSteps.single;
      step.progress!(101);
      step.progress!(109);
      expect(upload.value?.percent, 10);
      expect(changes, 1);
      step.done.complete();
      expect(await sent, isFalse);
      expect(upload.value, isNull);
      expect(changes, 2);
      expect(client.prompts, isEmpty);
    });

    test('Host upload refusal prevents the prompt and preserves its reason', () async {
      client.uploadError = const DshRemoteException('UPLOAD_LIMIT', 'Host refused');
      expect(await chat().send('read this', attachments: [file]), isFalse);
      expect(client.prompts, isEmpty);
      expect(state().pending, isEmpty);
      expect(state().error, contains('主机拒绝了上传'));
    });
  });

  group('send modes', () {
    test('idle: a plain queue prompt, whatever was asked', () async {
      await chat().send('你好');
      expect(client.prompts.single.mode, PromptMode.queue);
      expect(client.cancels, 0);
    });

    test('running: "now" steers into the turn', () async {
      client.events.add(const SessionStatusEvent('s1', true));
      await settle();
      expect(state().running, isTrue);

      await chat().send('用 pnpm');
      expect(client.prompts.single.mode, PromptMode.steer);
      expect(state().pending.single.mode, SendMode.steer);
    });

    test('running: queue waits; interrupt stops first, then sends', () async {
      client.events.add(const SessionStatusEvent('s1', true));
      await waitForChat((next) => next.running);

      await chat().send('之后再说', mode: SendMode.queue);
      expect(client.calls, ['prompt:queue:之后再说']);

      // Only a prompt that arrives after the stopped turn has ended starts the
      // next one: while it winds down, an interjection it hands back drops the
      // wake (#1762).
      client.calls.clear();
      final sending = chat().send('停一下', mode: SendMode.interrupt, attachments: [file]);
      await waitForChat((next) => next.stopping);
      expect(client.calls, ['upload:notes.md', 'cancel']);
      expect(state().stopping, isTrue);
      client.events.add(const SessionStatusEvent('s1', false));
      expect(await sending, isTrue);
      expect(client.calls, ['upload:notes.md', 'cancel', 'prompt:queue:停一下']);
      expect(state().error, isNull);
    });

    testWidgets('an accepted interrupt with no idle event never queues the draft behind a stopping turn', (tester) async {
      await inTestClock(tester);
      try {
        client.events.add(const SessionStatusEvent('s1', true));
        await tester.pump(const Duration(milliseconds: 40));
        expect(state().running, isTrue);
        final sending = chat().send('停一下', mode: SendMode.interrupt);
        await tester.pump();
        expect(state().stopping, isTrue);
        await tester.pump(const Duration(seconds: 10));
        expect(await sending, isFalse);
        expect(client.calls, ['cancel']);
        expect(state().pending, isEmpty);
        expect(state().stopping, isFalse);
        expect(state().error, '没能停下，再试一次');
      } finally {
        container.dispose();
      }
    });

    test('interrupt: a stop that fails sends it as an interjection', () async {
      client.events.add(const SessionStatusEvent('s1', true));
      await settle();
      client.cancelError = const DshCarrierLostException('gone');
      expect(await chat().send('停一下', mode: SendMode.interrupt), isTrue);
      expect(client.calls, ['cancel', 'prompt:steer:停一下']);
      final pending = state().pending.single;
      expect(pending.requestId, client.prompts.single.requestId);
      expect(pending.mode, SendMode.steer);
      expect(state().stopping, isFalse);
      expect(state().error, '没能停下本轮，已作为插话发送');
    });

    test('interrupt: stopped but not sent goes back to the caller', () async {
      client.events.add(const SessionStatusEvent('s1', true));
      await settle();
      client.promptError = const DshRemoteException('session/agent-busy', 'busy', {'reason': 'x'});
      final sending = chat().send('停一下', mode: SendMode.interrupt);
      await settle();
      client.events.add(const SessionStatusEvent('s1', false));
      expect(await sending, isFalse);
      expect(client.calls, ['cancel', 'prompt:queue:停一下']);
      expect(state().pending, isEmpty);
      expect(state().error, '发送失败：AI 正忙，稍后再试');
    });
  });

  group('an overtaken send', () {
    test('does not keep waiting as 插话中 after a new follow takes over', () async {
      client.events.add(const SessionStatusEvent('s1', true));
      await settle();
      final gate = Completer<String>();
      client.promptResult = gate;
      final sending = chat().send('现在停止');
      await settle();
      expect(state().pending.single.mode, SendMode.steer);

      // Back on screen or reconnected: a new follow makes this send the old
      // one's business. Its answer can never be matched to the bubble again.
      client.events.add(SessionSyncEvent(SessionFollowEpoch()));
      await settle();

      gate.completeError(const DshCarrierLostException('gone'));
      expect(await sending, isFalse);
      expect(state().pending, isEmpty);
    });

    test('a prompt the Host never took stops showing as on its way', () async {
      client.events.add(const SessionStatusEvent('s1', true));
      await settle();
      expect(await chat().send('现在停止'), isTrue);
      await settle();
      expect(state().pending.single.mode, SendMode.steer);

      // The Host's own baseline says it holds nothing and never echoed it.
      client.events.add(
        SessionSnapshotEvent.fromJson('s1', {
          'header': {'id': 's1'},
          'cursor': 3,
          'records': <Object?>[],
          'projections': {
            'asOfSeq': 3,
            'values': {
              'inbox': {'next-turn': <Object?>[], 'next-step': <Object?>[]},
            },
          },
        }),
      );
      await settle();
      final pending = state().pending.single;
      expect(pending.failed, isTrue);
      expect(pending.mode, SendMode.steer);
    });
  });

  test('approval and answer failures never show an unknown reason', () async {
    client.responseError = const DshRemoteException('x', 'boom');
    const approval = ApprovalRequest(eventId: 'a', sessionId: 's1', toolName: 'bash');
    client.events.add(const ApprovalRequestedEvent(approval));
    await container.pump();
    await chat().respond(approval, ApprovalDecision.allowOnce);
    expect(state().error, '审批提交失败');
    const question = UserQuestionRequest(eventId: 'q', sessionId: 's1', questions: []);
    client.events.add(const UserQuestionRequestedEvent(question));
    await container.pump();
    expect(await chat().answer(question, const []), isFalse);
    expect(state().error, '回答提交失败');
  });

  group('interrupted question answers', () {
    const request = UserQuestionRequest(
      eventId: 'q',
      sessionId: 's1',
      questions: [UserQuestion(id: 'target', question: 'Deploy where?')],
    );
    const answers = [
      QuestionAnswer('target', selected: ['staging'], custom: 'after tests'),
    ];
    const unknown = 'TOOL_OUTCOME_UNKNOWN';

    Map<String, Object?> event(int seq, String type, Map<String, Object?> data) => {
      'seq': seq,
      'time': 1792700000000,
      'type': type,
      'data': data,
    };

    void emit(Map<String, Object?> data) => client.events.add(SessionLogEvent.fromJson(data));

    Map<String, Object?> call(int seq, {String question = 'Deploy where?', String? option}) => event(seq, 'tool/call', {
      'turn': seq == 2 ? 1 : 2,
      'step': 1,
      'callId': 'reused',
      'name': 'ask_user_question',
      'arguments': jsonEncode({
        'questions': [
          {
            'id': 'target',
            'question': question,
            if (option != null)
              'options': [
                {'label': option},
              ],
          },
        ],
      }),
    });

    Map<String, Object?> result(int seq, {String? error, Object? value, int? turn}) => {
      ...event(seq, 'tool/result', {
        'turn': turn ?? (seq == 3 ? 1 : 2),
        'step': 1,
        'message': {
          'role': 'tool',
          'toolCallId': 'reused',
          'isError': error != null,
          if (value != null)
            'content': [
              {'type': 'text', 'text': jsonEncode(value)},
            ],
        },
        if (error != null) 'error': {'code': error},
      }),
      'sourceEventSeqs': [seq - 1],
      'surfaceOp': 'append',
    };

    Map<String, Object?> end(int seq) => event(seq, 'turn/end', {
      'turn': seq == 4 ? 1 : 2,
      'reason': {'kind': 'interrupted'},
    });

    for (final order in ['live', 'before RPC ack', 'resync']) {
      test('only an interrupted tool result keeps an editable copy ($order)', () async {
        emit(event(1, 'turn/start', {'turn': 1}));
        emit(call(2));
        await settle();
        if (order == 'before RPC ack') client.answerGate = Completer<void>();
        final submission = chat().answer(request, answers);
        if (client.answerGate == null) expect(await submission, isTrue);
        expect(state().pending, isEmpty);
        final closers = [result(3, error: unknown), end(4)];
        if (order == 'resync') {
          client.events.add(
            SessionSnapshotEvent.fromJson('s1', {
              'cursor': 4,
              'records': [
                for (final e in closers) {'type': 'event', 'event': e},
              ],
            }, isResync: true),
          );
        } else {
          closers.forEach(emit);
        }
        await settle();
        if (client.answerGate case final gate?) {
          gate.complete();
          expect(await submission, isTrue);
          await settle();
        }
        expect(state().running, isFalse);
        expect(state().items.whereType<ToolChatItem>().single.failure?.code, unknown);
        final copy = state().pending.single;
        expect(copy.failed, isTrue);
        expect(copy.inboxId, isNull);
        expect(copy.text, contains('staging'));
        expect(copy.text, contains('after tests'));
        expect(client.calls, isEmpty);
      });
    }

    for (final scenario in ['lost HTTP reply', 'lost carrier', 'saved', 'refused']) {
      test('an interrupted question keeps input only for an uncertain delivery ($scenario)', () async {
        emit(event(1, 'turn/start', {'turn': 1}));
        emit(call(2));
        await settle();
        client.responseError = switch (scenario) {
          'lost carrier' => const DshCarrierLostException('lost during reply'),
          'refused' => const DshRemoteException('gateway/interactions-forbidden', 'not allowed'),
          _ => const DshTransportException('lost during reply'),
        };
        client.answerGate = Completer<void>();
        final submission = chat().answer(request, answers);
        final lostAfterResult = scenario == 'lost HTTP reply';
        if (!lostAfterResult) {
          client.answerGate!.complete();
          expect(await submission, isFalse);
        }
        emit(result(3, error: scenario == 'saved' ? null : unknown));
        emit(end(4));
        await settle();
        if (lostAfterResult) {
          client.answerGate!.complete();
          expect(await submission, isFalse);
          await settle();
        }
        if (scenario == 'saved' || scenario == 'refused') {
          expect(state().pending, isEmpty);
        } else {
          expect(state().pending.single.text, 'staging\nafter tests');
          expect(state().pending.single.failed, isTrue);
        }
        expect(client.calls, isEmpty);
      });
    }

    test('reused event IDs do not alias two interrupted replies during explicit recovery', () async {
      for (final turn in [1, 2]) {
        final seq = (turn - 1) * 4;
        emit(event(seq + 1, 'turn/start', {'turn': turn}));
        emit(call(seq + 2));
        await settle();
        expect(await chat().answer(request, [QuestionAnswer('target', custom: 'reply $turn')]), isTrue);
        emit(result(seq + 3, error: unknown));
        emit(end(seq + 4));
        await settle();
      }
      expect(state().pending.map((p) => p.text), ['reply 1', 'reply 2']);
      expect(client.calls, isEmpty);
      expect(await chat().retryFailed(state().pending.last, 'edited second'), isTrue);
      expect(state().pending.where((p) => p.failed).single.text, 'reply 1');
    });

    const early = UserQuestionRequest(
      eventId: 'early',
      sessionId: 's1',
      waitCallId: 'reused',
      questions: [UserQuestion(id: 'target', question: 'Deploy where?')],
    );

    const timed = UserQuestionRequest(
      eventId: 'timed',
      sessionId: 's1',
      waitCallId: 'reused',
      timed: true,
      questions: [
        UserQuestion(id: 'target', question: 'Deploy where?', options: [QuestionOption('staging', null)]),
      ],
    );
    const timeout = {'pending': true, 'callId': 'reused', 'message': 'No reply yet'};

    for (final scenario in ['other device', 'same answer', 'unreadable', 'different form']) {
      test('only a conflicting saved answer keeps a copy after a successful RPC ($scenario)', () async {
        emit(event(1, 'turn/start', {'turn': 1}));
        emit(call(2, option: scenario == 'different form' ? 'other' : 'staging'));
        await settle();
        client.answerGate = Completer<void>();
        final submission = chat().answer(timed, answers);
        final saved = switch (scenario) {
          'same answer' => answers.single.toJson(),
          'unreadable' => {'id': 'target'},
          _ => const QuestionAnswer('target', custom: 'from PC').toJson(),
        };
        emit(
          result(
            3,
            value: {
              'answers': [saved],
            },
          ),
        );
        await settle();
        client.answerGate!.complete();
        expect(await submission, isTrue);
        await settle();
        if (scenario == 'other device') {
          expect(state().pending.single.failed, isTrue);
          expect(state().pending.single.text, 'staging\nafter tests');
        } else {
          expect(state().pending, isEmpty);
        }
        expect(client.calls, isEmpty);
      });
    }

    Map<String, Object?> receipt(int seq, {String change = 'none'}) => event(seq, 'user/message', {
      'role': 'user',
      'source': {'kind': 'user-question-reply', 'callId': 'reused', 'outcome': 'answered'},
      'content': [
        {
          'type': 'text',
          'text': jsonEncode({
            'kind': 'answer_to_pending_question',
            'tool': 'ask_user_question',
            'callId': change == 'id' ? 'other' : 'reused',
            'questions': [
              {
                'id': 'target',
                'question': change == 'form' ? 'Restore where?' : 'Deploy where?',
                'options': [
                  {'label': 'staging'},
                ],
              },
            ],
            'answers': [
              {
                'id': 'target',
                'selected': [change == 'option' ? 'production' : 'staging'],
                'custom': change == 'text' ? 'now' : 'after tests',
              },
            ],
          }),
        },
      ],
    });

    for (final late in [false, true]) {
      for (final change in ['none', 'form', 'option', 'text', 'id']) {
        test('continued receipt clears only the matching answer (late=$late, change=$change)', () async {
          emit(event(1, 'turn/start', {'turn': 1}));
          emit(call(2, option: 'staging'));
          await settle();
          if (!late) client.answerGate = Completer<void>();
          final submission = chat().answer(timed, answers);
          emit(result(3, value: timeout));
          await settle();
          if (late) expect(state().pending.single.failed, isTrue);
          emit(receipt(4, change: change));
          await settle();
          client.answerGate?.complete();
          expect(await submission, isTrue);
          await settle();
          expect(state().pending.map((p) => p.text), [if (change != 'none') 'staging\nafter tests']);
          expect(client.calls, isEmpty);
        });
      }
    }

    for (final body in ['source only', 'malformed', 'saved']) {
      test('a resync needs a complete continued receipt to retract a displayed copy ($body)', () async {
        final records = [
          event(1, 'turn/start', {'turn': 1}),
          call(2, option: 'staging'),
          result(3, value: timeout),
        ];
        records.take(2).forEach(emit);
        await settle();
        final frame = receipt(4);
        final data = frame['data']! as Map<String, Object?>;
        final request = UserQuestionRequest.fromWaterfall('timed', 's1', {
          'wait': {'callId': 'reused', 'timed': true},
          'questions': [
            {
              'id': 'target',
              'question': 'Deploy where?',
              'options': [
                {'label': 'staging'},
              ],
            },
          ],
        });
        expect(await chat().answer(request, answers), isTrue);
        emit(records.last);
        await settle();
        expect(state().pending.single.failed, isTrue);
        if (body == 'source only') data.remove('content');
        if (body == 'malformed') {
          data['content'] = [
            {'type': 'text', 'text': '{broken'},
          ];
        }
        client.events.add(
          SessionSnapshotEvent.fromJson('s1', {
            'cursor': 4,
            'records': [
              for (final e in [...records, frame]) {'type': 'event', 'event': e},
            ],
          }, isResync: true),
        );
        await settle();
        expect(state().pending, hasLength(body == 'saved' ? 0 : 1));
        expect(client.calls, isEmpty);
      });
    }

    test('a later call with identical questions and answers cannot retire the first recovery', () async {
      emit(event(1, 'turn/start', {'turn': 1}));
      emit(call(2, option: 'staging'));
      await settle();
      expect(await chat().answer(timed, answers), isTrue);
      emit(result(3, value: timeout));
      emit(end(4));
      await settle();
      final first = state().pending.single;
      emit(event(5, 'turn/start', {'turn': 2}));
      emit(call(6, option: 'staging'));
      await settle();
      expect(await chat().answer(timed, answers), isTrue);
      emit(result(7, error: unknown));
      await settle();
      expect(state().pending, hasLength(2));
      emit(receipt(8));
      await settle();
      expect(state().pending, [first]);
      expect(client.calls, isEmpty);
    });

    test('a receipt cannot discard an edited recovery after the explicit retry failed', () async {
      emit(event(1, 'turn/start', {'turn': 1}));
      emit(call(2, option: 'staging'));
      await settle();
      expect(await chat().answer(timed, answers), isTrue);
      emit(result(3, value: timeout));
      emit(end(4));
      await settle();
      client.promptError = const DshRemoteException('session/agent-busy', 'busy');
      expect(await chat().retryFailed(state().pending.single, 'edited here'), isFalse);
      emit(receipt(5));
      await settle();
      expect(state().pending.single.text, 'edited here');
    });

    for (final lateAck in [false, true]) {
      test('a timed answer that lost to the host deadline stays editable (late ack: $lateAck)', () async {
        emit(event(1, 'turn/start', {'turn': 1}));
        emit(call(2, option: 'staging'));
        client.events.add(const UserQuestionRequestedEvent(timed));
        await settle();
        if (lateAck) client.answerGate = Completer<void>();
        final submission = chat().answer(state().questions.single, answers);
        if (!lateAck) expect(await submission, isTrue);
        client.events.add(const HostRequestCancelledEvent('timed'));
        emit(result(3, value: timeout));
        await settle();
        if (lateAck) {
          client.answerGate!.complete();
          expect(await submission, isTrue);
          await settle();
        }
        expect(state().questions, isEmpty);
        final copy = state().pending.single;
        expect(copy.text, 'staging\nafter tests');
        expect(copy.failed, isTrue);
        expect(client.calls, isEmpty);
      });
    }

    for (final scenario in [
      'unanswered',
      'untimed',
      'different turn',
      'different call',
      'different question',
      'different option',
      'answered',
      'continued reply',
    ]) {
      test('a pending question does not fabricate a retry ($scenario)', () async {
        emit(event(1, 'turn/start', {'turn': 1}));
        emit(
          call(
            2,
            question: scenario == 'different question' ? 'Rollback?' : 'Deploy where?',
            option: scenario == 'different option' ? 'other' : 'staging',
          ),
        );
        await settle();
        client.answerGate = Completer<void>();
        final submission = scenario == 'unanswered'
            ? null
            : chat().answer(scenario == 'untimed' ? early : timed, answers);
        emit(
          result(
            3,
            turn: scenario == 'different turn' ? 2 : 1,
            value: switch (scenario) {
              'different call' => {...timeout, 'callId': 'another'},
              'answered' => {
                'answers': [answers.single.toJson()],
              },
              _ => timeout,
            },
          ),
        );
        if (scenario == 'continued reply') {
          emit(
            event(4, 'user/message', {
              'role': 'user',
              'source': {'kind': 'user-question-reply', 'callId': 'reused', 'outcome': 'answered'},
            }),
          );
        }
        await settle();
        client.answerGate!.complete();
        if (submission != null) expect(await submission, isTrue);
        await settle();
        expect(state().pending, isEmpty);
        expect(client.calls, isEmpty);
      });
    }

    test('a question delivered before its tool log keeps an interrupted answer on late acknowledgement', () async {
      emit(event(1, 'turn/start', {'turn': 1}));
      await settle();
      client.answerGate = Completer<void>();
      final submission = chat().answer(early, answers);
      emit(call(2));
      emit(result(3, error: unknown));
      emit(end(4));
      await settle();
      expect(state().items.whereType<ToolChatItem>().single.failure?.code, unknown);
      client.answerGate!.complete();
      expect(await submission, isTrue);
      await settle();
      expect(state().pending.map((p) => p.text), ['staging\nafter tests']);
      expect(client.calls, isEmpty);
    });

    test('a tool log that arrives after an early answer acknowledgement still owns its copy', () async {
      emit(event(1, 'turn/start', {'turn': 1}));
      await settle();
      expect(await chat().answer(early, answers), isTrue);
      await settle();
      expect(state().pending, isEmpty);
      emit(call(2));
      emit(result(3, error: unknown));
      emit(end(4));
      await settle();
      expect(state().pending.map((p) => p.text), ['staging\nafter tests']);
    });

    for (final scenario in ['next turn', 'different wording', 'legacy', 'already saved']) {
      test('an early answer never attaches to a different call on a late ack ($scenario)', () async {
        emit(event(1, 'turn/start', {'turn': 1}));
        await settle();
        client.answerGate = Completer<void>();
        final submission = chat().answer(scenario == 'legacy' ? request : early, answers);
        if (scenario != 'next turn') {
          emit(call(2, question: scenario == 'different wording' ? 'Remove what?' : 'Deploy where?'));
          emit(result(3, error: scenario == 'already saved' ? null : unknown));
        }
        emit(end(4));
        emit(event(5, 'turn/start', {'turn': 2}));
        emit(call(6));
        emit(result(7, error: unknown));
        emit(end(8));
        await settle();
        client.answerGate!.complete();
        expect(await submission, isTrue);
        await settle();
        expect(state().pending, isEmpty);
      });
    }

    test('timed answers stay with their call and preserve question and option labels', () async {
      const timed = UserQuestionRequest(
        eventId: 'timed',
        sessionId: 's1',
        waitCallId: 'reused',
        timed: true,
        questions: [
          UserQuestion(id: 'target', question: 'Deploy where?'),
          UserQuestion(id: 'when', question: 'When?'),
        ],
      );
      emit(event(1, 'turn/start', {'turn': 1}));
      emit(call(2));
      await settle();
      expect(
        await chat().answer(timed, const [
          QuestionAnswer('target', selected: ['staging', 'test']),
          QuestionAnswer('when', custom: 'later'),
        ]),
        isTrue,
      );
      emit(result(3, error: unknown));
      emit(end(4));
      await settle();
      expect(state().pending.single.text, 'Deploy where?\nstaging\ntest\nWhen?\nlater');
      expect(client.calls, isEmpty);
    });

    for (final lateAck in [false, true]) {
      test('a copied session on another host never inherits an answer (late ack: $lateAck)', () async {
        final start = event(1, 'turn/start', {'turn': 1});
        emit(start);
        emit(call(2));
        await settle();
        if (lateAck) client.answerGate = Completer<void>();
        final submission = chat().answer(request, answers);
        if (!lateAck) expect(await submission, isTrue);

        container.read(activeHostProvider.notifier).select(const HostRef.ssh('different'));
        await container.pump();
        expect(state().items, isEmpty);
        client.events.add(
          SessionSnapshotEvent.fromJson('s1', {
            'cursor': 4,
            'records': [
              for (final e in [start, call(2), result(3, error: unknown), end(4)]) {'type': 'event', 'event': e},
            ],
          }),
        );
        if (lateAck) {
          client.answerGate!.complete();
          await submission;
        }
        await settle();
        expect(state().items.whereType<ToolChatItem>().single.failure?.code, unknown);
        expect(state().pending, isEmpty);
        expect(client.calls, isEmpty);
      });
    }

    for (final change in ['rename', 'address', 'account', 'host key']) {
      test('SSH endpoint $change keeps delayed answers and consent only on the same host', () async {
        container.dispose();
        HostConnection connection() => HostConnection(client: client, isLocal: false, kind: HostKind.ssh, hostId: 'pc');
        FutureOr<HostConnection?> active = connection();
        final transport = FutureProvider<HostConnection?>((ref) => active);
        container = ProviderContainer(
          overrides: [
            operatingSystemProvider.overrideWithValue('ios'),
            activeHostProvider.overrideWith(_SelectedSshHost.new),
            hostsProvider.overrideWith(_EditableHosts.new),
            activeConnectionProvider.overrideWith((ref) => ref.watch(transport)),
          ],
        );
        container.listen(chatProvider('s1'), (_, _) {});
        final hosts = container.read(hostsProvider.notifier) as _EditableHosts;
        final first = client;
        UserQuestionRequest form() => UserQuestionRequest.fromWaterfall('pending', 's1', {
          'questions': [
            {'id': 'another', 'question': 'Also restart?'},
          ],
        });
        final draft = form();
        client.events.add(UserQuestionRequestedEvent(draft));
        final records = [
          event(1, 'turn/start', {'turn': 1}),
          call(2),
        ];
        void replay() => client.events.add(
          SessionSnapshotEvent.fromJson('s1', {
            'cursor': records.length,
            'records': [
              for (final e in records) {'type': 'event', 'event': e},
            ],
          }),
        );
        replay();
        await settle();
        chat().setAutoApprove(true);
        final gate = client.answerGate = Completer<void>();
        final submission = chat().answer(request, answers);
        const pc = _EditableHosts.pc;
        final sameEndpoint = change == 'rename';
        final connecting = Completer<HostConnection?>();
        active = connecting.future;
        container.invalidate(transport);
        hosts.replace(switch (change) {
          'address' => pc.copyWith(host: 'beta.test'),
          'account' => pc.copyWith(user: 'other'),
          'host key' => pc.copyWith(hostKeyFingerprint: () => 'second'),
          _ => pc.copyWith(name: 'Office'),
        });
        await container.pump();
        if (change == 'account') {
          final failed = expectLater(container.read(transport.future), throwsStateError);
          connecting.completeError(StateError('offline'));
          await failed;
          await container.pump();
        }
        final retained = container.read(activeConnectionProvider);
        expect(retained.value?.client, same(first));
        expect(retained.isLoading || retained.hasError, isTrue);
        expect(state().autoApprove, sameEndpoint);
        if (!sameEndpoint) {
          expect(state().items, isEmpty);
          first.events.add(const UserQuestionRequestedEvent(request));
          await settle();
          expect(state().questions, isEmpty, reason: 'a pending or failed connection still carries the old client');
          first.answerGate = null;
          expect(await chat().answer(request, answers), isFalse);
        }
        client = _FakeClient();
        addTearDown(first.events.close);
        if (connecting.isCompleted) {
          active = connection();
          container.invalidate(transport);
        } else {
          connecting.complete(connection());
        }
        await container.read(transport.future);
        await container.pump();
        expect(client.events.hasListener, isTrue);
        final replayed = form();
        client.events.add(UserQuestionRequestedEvent(replayed));
        records.addAll([result(3, error: unknown), end(4)]);
        replay();
        await settle();
        gate.complete();
        await submission;
        await settle();
        expect(state().items.whereType<ToolChatItem>().single.failure?.code, unknown);
        expect(state().autoApprove, sameEndpoint);
        expect(state().questions.single, same(sameEndpoint ? draft : replayed));
        if (sameEndpoint) {
          expect(state().pending.single.text, contains('after tests'));
        } else {
          expect(state().pending, isEmpty);
        }
        expect(client.calls, isEmpty);
      });
    }

    for (final outcome in ['saved', 'declined', 'other question', 'no result']) {
      test('no stale answer after $outcome even if the next turn reuses its call ID', () async {
        emit(event(1, 'turn/start', {'turn': 1}));
        emit(call(2, question: outcome == 'other question' ? 'Remove what?' : 'Deploy where?'));
        await settle();
        expect(await chat().answer(request, answers), isTrue);
        if (outcome != 'no result') {
          emit(
            result(
              3,
              error: switch (outcome) {
                'declined' => 'ASK_CANCELLED',
                'other question' => unknown,
                _ => null,
              },
            ),
          );
        }
        emit(end(4));
        emit(event(5, 'turn/start', {'turn': 2}));
        emit(call(6));
        emit(result(7, error: unknown));
        emit(end(8));
        await settle();
        expect(state().pending, isEmpty);
        expect(client.calls, isEmpty);
      });
    }
  });

  group('stopping', () {
    test('shows at once, asks once, and ends with the turn', () async {
      client.events.add(const SessionStatusEvent('s1', true));
      await settle();
      final stop = chat().cancel();
      expect(state().stopping, isTrue);
      await chat().cancel();
      await stop;
      expect(client.cancels, 1);
      client.events.add(const SessionStatusEvent('s1', false));
      await settle();
      expect(state().running, isFalse);
      expect(state().stopping, isFalse);
    });

    test('a failed stop gives the key back with short copy', () async {
      client.events.add(const SessionStatusEvent('s1', true));
      await settle();
      client.cancelError = StateError('raw');
      await chat().cancel();
      expect(state().stopping, isFalse);
      expect(state().error, '没能停下，再试一次');
    });

    testWidgets('a turn still going after ten seconds gets the key back', (tester) async {
      // Its own client and container, on the tester's fake clock. The chat
      // controller watches the selected host, which reads saved preferences.
      SharedPreferences.setMockInitialValues({});
      final client = _FakeClient();
      final container = ProviderContainer(
        overrides: [
          activeConnectionProvider.overrideWithValue(
            AsyncData(HostConnection(client: client, label: '本机', isLocal: true)),
          ),
        ],
      );
      final sub = container.listen(chatProvider('s1'), (_, _) {});
      client.events.add(
        SessionSnapshotEvent.fromJson('s1', {
          'header': {'id': 's1'},
          'cursor': -1,
          'records': <Object?>[],
          'projections': {'asOfSeq': -1, 'values': <String, Object?>{}},
        }),
      );
      client.events.add(const SessionStatusEvent('s1', true));
      await tester.pump(const Duration(milliseconds: 40));
      unawaited(container.read(chatProvider('s1').notifier).cancel());
      await tester.pump();
      expect(sub.read().stopping, isTrue);
      await tester.pump(const Duration(seconds: 10));
      expect(sub.read().stopping, isFalse);
      expect(sub.read().error, isNull);
      sub.close();
      container.dispose();
      await client.events.close();
    });
  });

  test('DSH Remote: a text-only model asks for another model, no files', () async {
    client.uploadsAllowed = false;
    client.textOnlyModel = true;
    expect(await chat().send('图片', attachments: [image]), isFalse);
    expect(client.uploads, isEmpty);
    expect(client.prompts, hasLength(1));
    expect(state().pending, isEmpty);
    expect(state().error, '模型未标明支持图片。请换模型，或把输入设为「文本和图片」');
  });

  test('P179 iOS same-named replacement image is a new request', () async {
    final before = DraftAttachment.sniff(
      'photo.png',
      base64Decode(
        'iVBORw0KGgoAAAANSUhEUgAAAAMAAAACCAIAAAASFvFNAAAAFUlEQVR4nGO8IyfHwMDAwMDAxAADABSqARxxpky/AAAAAElFTkSuQmCC',
      ),
    );
    final after = DraftAttachment.sniff(
      'photo.png',
      base64Decode(
        'iVBORw0KGgoAAAANSUhEUgAAAAMAAAACCAIAAAASFvFNAAAAFUlEQVR4nGMUMbrDwMDAwMDAxAADABPYASZj9RzdAAAAAElFTkSuQmCC',
      ),
    );
    expect(before.bytes, isNot(orderedEquals(after.bytes)));
    expect(before.mediaType, 'image/png');
    expect(after.mediaType, 'image/png');
    client.promptError = const DshCarrierLostException('synthetic lost response');
    expect(await chat().send('看看这张照片', attachments: [before]), isFalse);
    final firstId = client.prompts.single.requestId;
    client.promptError = null;
    expect(await chat().send('看看这张照片', attachments: [after]), isTrue);
    final observation = {
      'case': 'same_name_replacement',
      'requestIds': client.prompts.map((p) => p.requestId).toList(),
      'images': client.imageData,
    };
    // A complete synthetic-only line for the separate Node admission check.
    // ignore: avoid_print
    print('P179_RESULT ${jsonEncode(observation)}');
    expect(
      client.prompts.last.requestId,
      isNot(firstId),
      reason: 'A different selected photo must not reuse the uncertain old submission.',
    );
  });

  test('P179 iOS same selected image retains uncertain retry identity', () async {
    final image = DraftAttachment.sniff(
      'photo.png',
      base64Decode(
        'iVBORw0KGgoAAAANSUhEUgAAAAMAAAACCAIAAAASFvFNAAAAFUlEQVR4nGO8IyfHwMDAwMDAxAADABSqARxxpky/AAAAAElFTkSuQmCC',
      ),
    );
    client.promptError = const DshCarrierLostException('synthetic lost response');
    expect(await chat().send('看看这张照片', attachments: [image]), isFalse);
    final firstId = client.prompts.single.requestId;
    client.promptError = null;
    expect(await chat().send('看看这张照片', attachments: [image]), isTrue);
    expect(client.prompts.last.requestId, firstId);
  });

  group('unknown outcome', () {
    test('retry identity keeps an unchanged file selection across list copies', () async {
      final selected = [file];
      client.promptError = const DshCarrierLostException('gone');
      expect(await chat().send('分析', attachments: selected), isFalse);
      final requestId = client.prompts.single.requestId;

      client.promptError = null;
      expect(await chat().send('分析', attachments: List.of(selected)), isTrue);

      expect(client.prompts.last.requestId, requestId);
    });

    test('retry identity distinguishes replacing a file with the same name', () async {
      final original = DraftAttachment.sniff('notes.md', Uint8List.fromList('old'.codeUnits));
      final replacement = DraftAttachment.sniff('notes.md', Uint8List.fromList('new'.codeUnits));
      expect(replacement.id, isNot(original.id));
      client.promptError = const DshTransportException('gone');
      expect(await chat().send('分析', attachments: [original]), isFalse);
      final requestId = client.prompts.single.requestId;

      client.promptError = null;
      expect(await chat().send('分析', attachments: [replacement]), isTrue);

      expect(client.uploads, ['notes.md', 'notes.md']);
      expect(client.prompts.last.requestId, isNot(requestId));
    });

    test('retry identity distinguishes a newly selected image with the same name', () async {
      final original = DraftAttachment.sniff('cat.png', tinyPng);
      final replacement = DraftAttachment.sniff('cat.png', Uint8List.fromList(tinyPng));
      expect(original.isImage, isTrue);
      expect(replacement.id, isNot(original.id));
      client.promptError = const DshCarrierLostException('gone');
      expect(await chat().send('看看', attachments: [original]), isFalse);
      final requestId = client.prompts.single.requestId;

      client.promptError = null;
      expect(await chat().send('看看', attachments: [replacement]), isTrue);

      expect(client.prompts.last.images, 1);
      expect(client.prompts.last.requestId, isNot(requestId));
    });

    test('retry identity separates text lines from attachment names', () async {
      client.promptError = const DshCarrierLostException('gone');
      expect(await chat().send('分析\nnotes.md'), isFalse);
      final requestId = client.prompts.single.requestId;

      client.promptError = null;
      expect(await chat().send('分析', attachments: [file]), isTrue);

      expect(client.uploads, ['notes.md']);
      expect(client.prompts.last.requestId, isNot(requestId));
    });

    test('retry identity preserves the order of same-named selections', () async {
      final first = DraftAttachment.sniff('notes.md', Uint8List.fromList([1]));
      final second = DraftAttachment.sniff('notes.md', Uint8List.fromList([2]));
      client.promptError = const DshCarrierLostException('gone');
      expect(await chat().send('按顺序分析', attachments: [first, second]), isFalse);
      final requestId = client.prompts.single.requestId;

      client.promptError = null;
      expect(await chat().send('按顺序分析', attachments: [second, first]), isTrue);

      expect(client.prompts.last.requestId, isNot(requestId));
    });

    test('sending the same content again reuses the request id', () async {
      client.promptError = const DshCarrierLostException('gone');
      expect(await chat().send('  你好  ', attachments: [image]), isFalse);
      expect(state().pending, isEmpty);
      final requestId = client.prompts.single.requestId;
      client.promptError = null;
      expect(await chat().send('你好', attachments: [image]), isTrue);
      expect(client.prompts.last.requestId, requestId);
      // Delivered: the next message is a new one.
      expect(await chat().send('你好', attachments: [image]), isTrue);
      expect(client.prompts.last.requestId, isNot(requestId));
    });

    test('changed content gets a new request id', () async {
      client.promptError = const DshTransportException('gone');
      expect(await chat().send('原文'), isFalse);
      final requestId = client.prompts.single.requestId;
      client.promptError = null;
      expect(await chat().send('新文字'), isTrue);
      expect(client.prompts.last.requestId, isNot(requestId));
    });

    test('an echo before the failure means it got there', () async {
      client.promptResult = Completer<String>();
      final result = chat().send('已送达');
      await settle();
      final requestId = client.prompts.single.requestId;
      client.events.add(
        SessionLogEvent.fromJson({
          'seq': 1,
          'time': 1792700000000,
          'type': 'user/message',
          'data': {
            'id': 'u1',
            'role': 'user',
            'content': [
              {'type': 'text', 'text': '已送达'},
            ],
            'source': {'kind': 'user', 'rpcId': requestId},
          },
        }),
      );
      await settle();
      expect(state().pending, isEmpty);
      client.promptResult!.completeError(const DshCarrierLostException('gone'));
      expect(await result, isTrue);
      expect(state().error, isNull);
    });
  });

  group('the inbox', () {
    Map<String, Object?> msg(String id, String text, String rpcId) => {
      'id': id,
      'role': 'user',
      'content': [
        {'type': 'text', 'text': text},
      ],
      'source': {'kind': 'user', 'rpcId': rpcId},
    };

    test('an in-flight send does not mask a different missing prompt on reconnect', () async {
      expect(await chat().send('missing'), isTrue);
      final gate = client.promptResult = Completer<String>();
      final second = chat().send('still sending');
      await settle();
      expect(client.prompts, hasLength(2));
      client.events.add(
        SessionSnapshotEvent.fromJson('s1', {
          'header': {'id': 's1'},
          'cursor': 0,
          'records': <Object?>[],
          'projections': {
            'asOfSeq': 0,
            'values': {
              'inbox': {'next-turn': <Object?>[], 'next-step': <Object?>[]},
            },
          },
        }, isResync: true),
      );
      await settle();
      final pending = state().pending;
      gate.complete(client.prompts.last.requestId!);
      expect(await second, isTrue);
      expect(pending.singleWhere((p) => p.text == 'still sending').failed, isFalse);
      expect(pending.singleWhere((p) => p.text == 'missing').failed, isTrue);
      expect(client.prompts, hasLength(2));
    });

    test('a fresh snapshot keeps a claimed prompt on its way until its echo', () async {
      var seq = 0;
      void emit(String type, Map<String, Object?> data) => client.events.add(
        SessionLogEvent.fromJson({'seq': ++seq, 'time': 1792700000000 + seq, 'type': type, 'data': data}),
      );
      void splice({int removed = 0, List<Map<String, Object?>> inserted = const []}) => emit('agent/inbox/spliced', {
        'target': 'next-turn',
        'start': 0,
        'removedCount': removed,
        'inserted': inserted,
      });

      emit('turn/start', {'turn': 1});
      await settle();
      await chat().send('接着做', mode: SendMode.queue);
      final claimed = client.prompts.last.requestId!;
      splice(inserted: [msg('claimed', '接着做', claimed)]);
      splice(removed: 1);
      await settle();

      // Reconnected before the agent wrote it down: the Host's baseline has an
      // empty inbox, because the claim moved the prompt into the agent.
      client.events.add(
        SessionSnapshotEvent.fromJson('s1', {
          'header': {'id': 's1'},
          'cursor': seq,
          'records': <Object?>[],
          'projections': {
            'asOfSeq': seq,
            'values': {
              'inbox': {'next-turn': <Object?>[], 'next-step': <Object?>[]},
            },
          },
        }),
      );
      await settle();
      expect(state().pending.single.requestId, claimed);
      expect(state().pending.single.failed, isFalse, reason: 'held by the agent, not lost');
    });

    for (final terminal in ['live', 'resync', 'requeued']) {
      test('a claimed prompt settles without a user echo: $terminal', () async {
        var seq = 0;
        Map<String, Object?> event(String type, Map<String, Object?> data) => {
          'seq': ++seq,
          'time': 1792700000000 + seq,
          'type': type,
          'data': data,
        };
        void emit(String type, Map<String, Object?> data) =>
            client.events.add(SessionLogEvent.fromJson(event(type, data)));
        void splice({int removed = 0, List<Map<String, Object?>> inserted = const []}) => emit('agent/inbox/spliced', {
          'target': 'next-turn',
          'start': 0,
          'removedCount': removed,
          'inserted': inserted,
        });

        emit('turn/start', {'turn': 1});
        await settle();
        await chat().send('!pwd', mode: SendMode.queue);
        final claimed = client.prompts.last.requestId!;
        splice(inserted: [msg('claimed', '!pwd', claimed)]);
        splice(removed: 1);
        await settle();
        expect(state().pending.single.requestId, claimed, reason: 'Keep feedback while the hook is running.');

        // A replayed older ending cannot settle a later claim.
        client.events.add(
          SessionLogEvent.fromJson({
            'seq': 0,
            'time': 1792700000000,
            'type': 'turn/end',
            'data': {
              'turn': 0,
              'reason': {'kind': 'completed'},
            },
          }),
        );
        await settle();
        expect(state().pending.single.requestId, claimed);

        // Identical content is a distinct request. It may still be in flight
        // when the first prompt's plugin finishes without a user/message.
        await chat().send('!pwd', mode: SendMode.queue);
        final inFlight = client.prompts.last.requestId!;
        expect(inFlight, isNot(claimed));
        if (terminal == 'requeued') splice(inserted: [msg('returned', '!pwd', claimed)]);
        final ended = event('turn/end', {
          'turn': 1,
          'reason': {'kind': 'blocked'},
        });
        if (terminal == 'resync') {
          client.events.add(
            SessionSnapshotEvent.fromJson('s1', {
              'cursor': seq,
              'records': [
                {'type': 'event', 'event': ended},
              ],
            }, isResync: true),
          );
        } else {
          client.events.add(SessionLogEvent.fromJson(ended));
        }
        await settle();
        if (terminal == 'requeued') {
          expect(state().pending.map((p) => p.requestId), [claimed, inFlight]);
          emit('turn/start', {'turn': 2});
          splice(removed: 1);
          emit('turn/end', {
            'turn': 2,
            'reason': {'kind': 'completed'},
          });
          await settle();
        }
        expect(state().pending.map((p) => p.requestId), [inFlight]);
      });
    }

    for (final reason in ['error', 'aborted', 'interrupted']) {
      for (final terminal in ['live', 'resync', 'restored-before', 'restored-after']) {
        test('unadmitted $reason input stays recoverable: $terminal', () async {
          var seq = 0;
          Map<String, Object?> event(String type, Map<String, Object?> data) => {
            'seq': ++seq,
            'time': 1792700000000 + seq,
            'type': type,
            'data': data,
          };
          void emit(String type, Map<String, Object?> data) =>
              client.events.add(SessionLogEvent.fromJson(event(type, data)));
          void splice({int removed = 0, List<Map<String, Object?>> inserted = const []}) => emit(
            'agent/inbox/spliced',
            {'target': 'next-turn', 'start': 0, 'removedCount': removed, 'inserted': inserted},
          );

          expect(await chat().send('new input', attachments: [image, file]), isTrue);
          final requestId = client.prompts.single.requestId!;
          splice(inserted: [msg('original', 'new input', requestId)]);
          emit('turn/start', {'turn': 1});
          splice(removed: 1);
          if (terminal == 'restored-before') splice(inserted: [msg('original', 'new input', requestId)]);
          final end = event('turn/end', {
            'turn': 1,
            'reason': {'kind': reason},
          });
          if (terminal == 'resync') {
            client.events.add(
              SessionSnapshotEvent.fromJson('s1', {
                'cursor': seq,
                'records': [
                  {'type': 'event', 'event': end},
                ],
              }, isResync: true),
            );
          } else {
            client.events.add(SessionLogEvent.fromJson(end));
          }
          await settle();
          final pending = state().pending.single;
          expect(pending.requestId, requestId);
          expect(pending.text, 'new input');
          expect(pending.attachments, [image, file]);
          expect(pending.failed, terminal != 'restored-before');
          expect(state().running, isFalse);
          expect(client.prompts, hasLength(1), reason: 'Recovery never automatically resends.');
          if (terminal == 'restored-after') {
            splice(inserted: [msg('original', 'new input', requestId)]);
            await waitForChat((next) => next.pending.any((p) => p.inboxId == 'original'));
            expect(state().pending.single.failed, isFalse);
            expect(state().pending.single.inboxId, 'original');
            expect(state().pending.single.attachments, [image, file]);
          }
          if (terminal.startsWith('restored-')) {
            // Restored requests can later be consumed normally, without a
            // stale failed/claimed mark resurrecting the recovery card.
            emit('turn/start', {'turn': 2});
            splice(removed: 1);
            emit('turn/end', {
              'turn': 2,
              'reason': {'kind': 'blocked'},
            });
            await settle();
            expect(state().pending, isEmpty);
          }
        });
      }
    }

    for (final delivery in ['live', 'snapshot']) {
      for (final ending in ['running', 'error', 'completed']) {
        testWidgets('batch echoes settle all 13 local requests: $delivery/$ending', (tester) async {
          await inTestClock(tester);
          var seq = 0;
          Map<String, Object?> event(String type, Map<String, Object?> data) => {
            'seq': ++seq,
            'time': 1792700000000 + seq,
            'type': type,
            'data': data,
          };
          final start = event('turn/start', {'turn': 1});
          client.events.add(SessionLogEvent.fromJson(start));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 32));
          expect(state().running, isTrue);
          for (var i = 0; i < 13; i++) {
            expect(await chat().send('steer $i', mode: SendMode.steer), isTrue);
          }
          final ids = [for (final prompt in client.prompts) prompt.requestId!];
          expect(await chat().send('unclaimed input', mode: SendMode.steer), isTrue);
          final unclaimed = client.prompts.last.requestId!;
          final messages = [for (var i = 0; i < ids.length; i++) msg('u$i', 'steer $i', ids[i])];
          final events = [
            for (var i = 0; i < messages.length; i++)
              event('agent/inbox/spliced', {
                'target': 'next-step',
                'start': i,
                'removedCount': 0,
                'inserted': [messages[i]],
              }),
            event('agent/inbox/spliced', {
              'target': 'next-step',
              'start': 0,
              'removedCount': messages.length,
              'inserted': <Object?>[],
            }),
            for (final message in messages) event('user/message', message),
            if (ending != 'running')
              event('turn/end', {
                'turn': 1,
                'reason': {
                  'kind': ending,
                  if (ending == 'error') 'error': {'message': 'synthetic model failure', 'code': 'UNKNOWN'},
                },
              }),
          ];
          if (delivery == 'snapshot') {
            client.events.add(
              SessionSnapshotEvent.fromJson('s1', {
                'cursor': seq,
                'records': [
                  for (final entry in [start, ...events]) {'type': 'event', 'event': entry},
                ],
              }, isResync: true),
            );
          } else {
            for (final entry in events) {
              client.events.add(SessionLogEvent.fromJson(entry));
            }
          }
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 32));
          expect(state().items.whereType<UserChatItem>().map((item) => item.requestId), ids);
          expect(state().pending.map((prompt) => prompt.requestId), [unclaimed]);
          expect(state().pending.single.failed, isFalse);
          expect(state().running, ending == 'running');
          expect(client.prompts, hasLength(14), reason: 'Echo reconciliation must never resend a request.');
          // Close the outstanding fourteenth prompt's echo check within the test clock.
          container.dispose();
        });
      }
    }

    testWidgets('late inbox receipt settles an attachment retry without an optimistic duplicate', (tester) async {
      await inTestClock(tester);
      client.promptError = const DshRemoteException('RESPONSE_TOO_LARGE', 'lost prompt result');
      expect(await chat().send('read', attachments: [file]), isFalse);
      final id = client.prompts.single.requestId!;
      expect(chat().awaitingPromptOutcome(id), isTrue);
      client.promptError = null;
      client.events.add(
        SessionLogEvent.fromJson({
          'seq': 1,
          'time': 1792700000001,
          'type': 'agent/inbox/spliced',
          'data': {
            'target': 'next-turn',
            'start': 0,
            'removedCount': 0,
            'inserted': [msg('queued', 'read', id)],
          },
        }),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 32));
      expect(await chat().send('read', attachments: [file]), isTrue);
      expect(client.uploads, ['notes.md']);
      expect(client.prompts, hasLength(1));
      expect(chat().awaitingPromptOutcome(id), isFalse);
      expect(state().pending.single.inboxId, 'queued');
      expect(state().pending.single.attachments, isEmpty, reason: 'only the Host inbox row remains');
    });

    for (final inbox in [false, true]) {
      testWidgets('an accepted text retry never interrupts the running turn (inbox: $inbox)', (tester) async {
        await inTestClock(tester);
        client.promptError = const DshCarrierLostException('reply lost');
        expect(await chat().send('read'), isFalse);
        final id = client.prompts.single.requestId!;
        client.promptError = null;
        client.events.add(const SessionStatusEvent('s1', true));
        client.events.add(
          SessionLogEvent.fromJson({
            'seq': 1,
            'time': 1792700000001,
            'type': inbox ? 'agent/inbox/spliced' : 'user/message',
            'data': inbox
                ? {
                    'target': 'next-turn',
                    'start': 0,
                    'removedCount': 0,
                    'inserted': [msg('queued', 'read', id)],
                  }
                : msg('accepted', 'read', id),
          }),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 32));
        expect(state().running, isTrue);
        final retry = chat().send('read', mode: SendMode.interrupt);
        await tester.pump();
        client.events.add(const SessionStatusEvent('s1', false));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 32));
        expect(await retry, isTrue);
        expect(client.cancels, 0);
        expect(client.prompts, hasLength(1));
        expect(chat().awaitingPromptOutcome(id), isFalse);
        expect(await chat().send('read'), isTrue);
        expect(client.prompts, hasLength(2));
        expect(client.prompts.last.requestId, isNot(id));
        container.dispose(); // Retire the new prompt echo timer on this test clock.
      });
    }

    testWidgets('an echo during a file retry prevents another prompt or interrupt', (tester) async {
      await inTestClock(tester);
      client.promptError = const DshCarrierLostException('reply lost');
      expect(await chat().send('read', attachments: [file]), isFalse);
      final id = client.prompts.single.requestId!;
      client.promptError = null;
      client.events.add(const SessionStatusEvent('s1', true));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 32));
      client.receiptResult = Completer<FileReceipt>();
      final retry = chat().send('read', attachments: [file], mode: SendMode.interrupt);
      await tester.pump();
      expect(client.uploads, hasLength(2));
      client.events.add(
        SessionLogEvent.fromJson({
          'seq': 1,
          'time': 1792700000001,
          'type': 'user/message',
          'data': msg('accepted', 'read', id),
        }),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 32));
      client.receiptResult!.complete(const FileReceipt('late', FileAttachment()));
      expect(await retry, isTrue);
      expect(client.cancels, 0);
      expect(client.prompts, hasLength(1));
      expect(state().pending, isEmpty);
    });

    test('a failed draft keeps its key across other sends and a failed manual retry', () async {
      client.promptError = const DshCarrierLostException('reply lost');
      expect(await chat().send('first', attachments: [file]), isFalse);
      final requestId = client.prompts.single.requestId;
      chat().keepFailedDraft('first', [file]);
      final original = state().pending.single;
      expect(original.requestId, requestId);
      expect(original.failed, isTrue);
      expect(original.attachments.single, same(file));
      client.promptError = null;
      expect(await chat().send('second'), isTrue);
      expect(client.prompts.last.requestId, isNot(requestId));
      client.promptError = const DshCarrierLostException('still offline');
      expect(await chat().retryFailed(original, 'first'), isFalse);
      expect(client.prompts.last.requestId, requestId);
      final failed = state().pending.singleWhere((p) => p.failed);
      expect(failed.text, 'first');
      expect(failed.attachments.single, same(file));
      client.promptError = null;
      expect(await chat().retryFailed(failed, 'first'), isTrue);
      expect(client.prompts.last.requestId, requestId);
      expect(state().pending.singleWhere((p) => p.requestId == requestId).failed, isFalse);
      expect(state().pending.where((p) => p.text == 'second'), hasLength(1));
    });

    test('editing a retained draft creates a new request and preserves its files', () async {
      client.promptError = const DshCarrierLostException('reply lost');
      expect(await chat().send('first', attachments: [file]), isFalse);
      final id = client.prompts.single.requestId;
      chat().keepFailedDraft('first', [file]);
      client.promptError = null;
      expect(await chat().retryFailed(state().pending.single, 'edited'), isTrue);
      expect(client.prompts.last.requestId, isNot(id));
      expect(state().pending.single.text, 'edited');
      expect(state().pending.single.attachments.single, same(file));
    });

    test('a lost reply to an edited draft keeps the edited request key after another send', () async {
      client.promptError = const DshCarrierLostException('reply lost');
      expect(await chat().send('first', attachments: [file]), isFalse);
      chat().keepFailedDraft('first', [file]);
      final original = state().pending.single;
      expect(await chat().retryFailed(original, 'edited'), isFalse);
      final editedId = client.prompts.last.requestId!;
      expect(editedId, isNot(original.requestId));
      client.promptError = null;
      expect(await chat().send('second'), isTrue);
      final failed = state().pending.singleWhere((p) => p.failed);
      expect(failed.text, 'edited');
      expect(await chat().retryFailed(failed, 'edited'), isTrue);
      expect(client.prompts.last.requestId, editedId);
    });

    testWidgets('a late echo of an edited draft retires only the edited failure', (tester) async {
      await inTestClock(tester);
      client.promptError = const DshCarrierLostException('reply lost');
      expect(await chat().send('first', attachments: [file]), isFalse);
      chat().keepFailedDraft('first', [file]);
      final original = state().pending.single;
      expect(await chat().retryFailed(original, 'edited'), isFalse);
      final editedId = client.prompts.last.requestId!;
      expect(editedId, isNot(original.requestId));
      client.events.add(
        SessionLogEvent.fromJson({
          'seq': 1,
          'time': 1792700000001,
          'type': 'user/message',
          'data': msg('accepted', 'edited', editedId),
        }),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 32));
      expect(state().pending, isEmpty);
      expect(client.prompts, hasLength(2));
    });

    testWidgets('a later echo retires a retained draft without another upload', (tester) async {
      await inTestClock(tester);
      client.promptError = const DshCarrierLostException('reply lost');
      expect(await chat().send('read', attachments: [file]), isFalse);
      final id = client.prompts.single.requestId!;
      chat().keepFailedDraft('read', [file]);
      final original = state().pending.single;
      client.events.add(
        SessionLogEvent.fromJson({
          'seq': 1,
          'time': 1792700000001,
          'type': 'user/message',
          'data': msg('accepted', 'read', id),
        }),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 32));
      expect(state().pending, isEmpty);
      expect(await chat().retryFailed(original, 'read'), isFalse);
      expect(client.uploads, ['notes.md']);
      expect(client.prompts, hasLength(1));
    });

    testWidgets('an echoed file retry skips both writes; a new send is still delivered', (tester) async {
      await inTestClock(tester);
      client.promptError = const DshCarrierLostException('reply lost');
      expect(await chat().send('read', attachments: [file]), isFalse);
      final id = client.prompts.single.requestId!;
      client.promptError = null;
      client.events.add(
        SessionLogEvent.fromJson({
          'seq': 1,
          'time': 1792700000001,
          'type': 'user/message',
          'data': msg('accepted', 'read', id),
        }),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 32));
      expect(state().items.whereType<UserChatItem>().single.requestId, id);
      expect(await chat().send('read', attachments: [file]), isTrue);
      expect(client.uploads, ['notes.md']);
      expect(client.prompts, hasLength(1));
      expect(state().pending, isEmpty);

      expect(await chat().send('read', attachments: [file]), isTrue);
      expect(client.uploads, ['notes.md', 'notes.md']);
      expect(client.prompts.last.requestId, isNot(id));
      // The second prompt is deliberately left unacknowledged.
      container.dispose();
    });

    testWidgets('an idempotent retry reconciles an echo received while no pending input existed', (tester) async {
      await inTestClock(tester);
      client.promptError = const DshCarrierLostException('reply lost');
      expect(await chat().send('retry accepted input'), isFalse);
      final id = client.prompts.single.requestId!;
      expect(state().pending, isEmpty);
      client.promptError = null;
      client.events.add(
        SessionLogEvent.fromJson({
          'seq': 1,
          'time': 1792700000001,
          'type': 'user/message',
          'data': msg('accepted', 'retry accepted input', id),
        }),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 32));
      expect(state().items.whereType<UserChatItem>().single.requestId, id);
      expect(await chat().send('retry accepted input'), isTrue);
      expect(client.prompts.map((prompt) => prompt.requestId), [id, id]);
      // The real Host's idempotent response does not append a second echo.
      client.events.add(const SessionStatusEvent('s1', false));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 32));
      expect(state().pending, isEmpty);
    });

    testWidgets('moving a captured prompt reconciles an echo that already removed it', (tester) async {
      await inTestClock(tester);
      var seq = 0;
      void emit(String type, Map<String, Object?> data) => client.events.add(
        SessionLogEvent.fromJson({'seq': ++seq, 'time': 1792700000000 + seq, 'type': type, 'data': data}),
      );
      emit('turn/start', {'turn': 1});
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 32));
      expect(await chat().send('captured steer', mode: SendMode.steer), isTrue);
      final id = client.prompts.single.requestId!;
      final input = msg('captured', 'captured steer', id);
      emit('agent/inbox/spliced', {
        'target': 'next-step',
        'start': 0,
        'removedCount': 0,
        'inserted': [input],
      });
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 32));
      final captured = state().pending.single;
      expect(captured.inboxId, 'captured');
      emit('agent/inbox/spliced', {'target': 'next-step', 'start': 0, 'removedCount': 1, 'inserted': <Object?>[]});
      emit('user/message', input);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 32));
      expect(state().pending, isEmpty);
      client.gone.add('captured');
      expect(await chat().sendNow(captured), isEmpty);
      expect(state().pending, isEmpty);
      expect(client.prompts, hasLength(1));
      expect(client.cancels, 0);
    });

    for (final fate in ['claimed', 'canceled', 'echoed', 'restored']) {
      test('a snapshot reconstructs an entirely missed request outcome: $fate', () async {
        await chat().send('missed during disconnect', attachments: [image, file]);
        final requestId = client.prompts.single.requestId!;
        await chat().send('newer unclaimed input');
        final newerId = client.prompts.last.requestId!;
        var seq = 0;
        Map<String, Object?> record(String type, Map<String, Object?> data) => {
          'type': 'event',
          'event': {'seq': ++seq, 'time': 1792700000000 + seq, 'type': type, 'data': data},
        };
        final records = [
          // Replayed endings older than this request must not consume it.
          record('turn/end', {
            'turn': 0,
            'reason': {'kind': 'completed'},
          }),
          record('agent/inbox/spliced', {
            'target': 'next-turn',
            'start': 0,
            'removedCount': 0,
            'inserted': [msg('missed', 'missed during disconnect', requestId)],
          }),
          record('turn/start', {'turn': 1}),
          record('agent/inbox/spliced', {
            'target': 'next-turn',
            'start': 0,
            'removedCount': 1,
            'inserted': <Object?>[],
            if (fate == 'canceled') 'outcome': 'canceled',
          }),
          if (fate == 'echoed') record('user/message', msg('missed', 'missed during disconnect', requestId)),
          if (fate == 'restored')
            record('agent/inbox/spliced', {
              'target': 'next-turn',
              'start': 0,
              'removedCount': 0,
              'inserted': [msg('missed', 'missed during disconnect', requestId)],
            }),
          record('turn/end', {
            'turn': 1,
            'reason': {'kind': 'error'},
          }),
        ];
        client.events.add(SessionSnapshotEvent.fromJson('s1', {'cursor': seq, 'records': records}, isResync: true));
        await settle();
        final pending = state().pending;
        expect(pending.last.requestId, newerId);
        expect(pending.last.failed, isFalse, reason: 'An unrelated unclaimed request is not settled by turn/end.');
        if (fate == 'canceled' || fate == 'echoed') {
          expect(pending.map((p) => p.requestId), [newerId]);
        } else {
          expect(pending.first.requestId, requestId);
          expect(pending.first.failed, fate == 'claimed');
          expect(pending.first.attachments, [image, file]);
        }
        expect(client.prompts, hasLength(2), reason: 'Snapshot recovery does not trigger a retry.');
      });
    }

    Future<PendingPrompt> failedSubmission() async {
      await chat().send('original input', attachments: [image, file]);
      final requestId = client.prompts.single.requestId!;
      final records = [
        (
          'agent/inbox/spliced',
          <String, Object?>{
            'target': 'next-turn',
            'start': 0,
            'removedCount': 0,
            'inserted': [msg('original', 'original input', requestId)],
          },
        ),
        ('turn/start', <String, Object?>{'turn': 1}),
        (
          'agent/inbox/spliced',
          <String, Object?>{'target': 'next-turn', 'start': 0, 'removedCount': 1, 'inserted': <Object?>[]},
        ),
        (
          'turn/end',
          <String, Object?>{
            'turn': 1,
            'reason': {'kind': 'error'},
          },
        ),
      ];
      for (var i = 0; i < records.length; i++) {
        client.events.add(
          SessionLogEvent.fromJson({
            'seq': i + 1,
            'time': 1792700000000 + i,
            'type': records[i].$1,
            'data': records[i].$2,
          }),
        );
      }
      await settle();
      return state().pending.single;
    }

    test('discard only removes the failed copy, with no Host request or later resend', () async {
      final failed = await failedSubmission();
      client.calls.clear();
      chat().discardFailed(failed);
      expect(state().pending, isEmpty);
      expect(await chat().retryFailed(failed, 'stale'), isFalse);
      expect(client.calls, isEmpty);
    });

    test('editing a failed submission preserves attachments and uses a new identity', () async {
      final failed = await failedSubmission();
      expect(await chat().retryFailed(failed, 'edited input'), isTrue);
      expect(client.calls.last, 'prompt:queue:edited input');
      expect(client.prompts.last.requestId, isNot(failed.requestId));
      expect(client.prompts.last.images, 1);
      expect(client.prompts.last.receipts, ['receipt-notes.md']);
      expect(state().pending.single.text, 'edited input');
      expect(state().pending.single.attachments, [image, file]);
      expect(state().pending.single.failed, isFalse);
    });

    test('a failed manual resend keeps the edited text and attachments', () async {
      final failed = await failedSubmission();
      client.promptError = const DshCarrierLostException('offline');
      expect(await chat().retryFailed(failed, 'edited input'), isFalse);
      expect(state().pending.single.requestId, failed.requestId);
      expect(state().pending.single.text, 'edited input');
      expect(state().pending.single.attachments, [image, file]);
      expect(state().pending.single.failed, isTrue);
      final unsettled = client.prompts.last.requestId;
      client.promptError = null;
      expect(await chat().retryFailed(state().pending.single, 'edited input'), isTrue);
      expect(client.prompts.last.requestId, unsettled, reason: 'Unknown network outcomes retain normal dedup.');
    });

    test('a restored queue item retires an open failed editor without a duplicate send', () async {
      final failed = await failedSubmission();
      client.events.add(
        SessionLogEvent.fromJson({
          'seq': 5,
          'time': 1792700000005,
          'type': 'agent/inbox/spliced',
          'data': {
            'target': 'next-turn',
            'start': 0,
            'removedCount': 0,
            'inserted': [msg('original', 'original input', failed.requestId)],
          },
        }),
      );
      await settle();
      chat().discardFailed(failed);
      expect(await chat().retryFailed(failed, 'edited input'), isFalse);
      expect(client.prompts, hasLength(1));
      expect(state().pending.single.failed, isFalse);
      expect(state().pending.single.attachments, [image, file]);
    });

    test('a late echo retires an open failed editor without replaying an older prompt', () async {
      final failed = await failedSubmission();
      client.events.add(
        SessionLogEvent.fromJson({
          'seq': 5,
          'time': 1792700000005,
          'type': 'user/message',
          'data': msg('original', 'original input', failed.requestId),
        }),
      );
      await settle();
      expect(await chat().retryFailed(failed, 'edited input'), isFalse);
      expect(client.prompts, hasLength(1));
      expect(state().pending, isEmpty);
    });

    for (final resync in [false, true]) {
      test('an aborted turn that canceled an unacknowledged steer allows explicit resend (resync: $resync)', () async {
        await chat().send('steer', mode: SendMode.steer, attachments: [image, file]);
        final id = client.prompts.single.requestId!;
        var seq = 0;
        Map<String, Object?> event(String type, Map<String, Object?> data) => {
          'seq': ++seq,
          'time': 1792700000000 + seq,
          'type': type,
          'data': data,
        };
        final events = [
          event('turn/start', {'turn': 1}),
          event('agent/inbox/spliced', {
            'target': 'next-step',
            'start': 0,
            'removedCount': 0,
            'inserted': [msg('s', 'steer', id)],
          }),
          event('agent/inbox/spliced', {
            'target': 'next-step',
            'start': 0,
            'removedCount': 1,
            'inserted': <Object?>[],
            'outcome': 'canceled',
          }),
          event('turn/end', {
            'turn': 1,
            'reason': {'kind': 'aborted'},
          }),
        ];
        if (resync) {
          client.events.add(
            SessionSnapshotEvent.fromJson('s1', {
              'cursor': seq,
              'records': [
                for (final e in events) {'type': 'event', 'event': e},
              ],
            }, isResync: true),
          );
        } else {
          for (final e in events.take(3)) {
            client.events.add(SessionLogEvent.fromJson(e));
          }
          await waitForChat((next) => next.pending.isEmpty);
          expect(state().pending, isEmpty, reason: 'A withdrawn steer no longer appears in the inbox.');
          client.events.add(SessionLogEvent.fromJson(events.last));
        }
        await waitForChat((next) => next.pending.any((p) => p.failed));
        final failed = state().pending.single;
        expect(failed.requestId, id);
        expect(failed.failed, isTrue);
        expect(failed.attachments, [image, file]);
        expect(client.prompts, hasLength(1));
        expect(await chat().retryFailed(failed, 'steer'), isTrue);
        expect(client.prompts.last.requestId, isNot(id));
      });
    }

    test('an explicitly cancelled queue item is not a failed claim', () async {
      await chat().send('cancel this', mode: SendMode.queue);
      final requestId = client.prompts.single.requestId!;
      client.events.add(
        SessionLogEvent.fromJson({
          'seq': 1,
          'time': 1792700000001,
          'type': 'agent/inbox/spliced',
          'data': {
            'target': 'next-turn',
            'start': 0,
            'removedCount': 0,
            'inserted': [msg('cancelled', 'cancel this', requestId)],
          },
        }),
      );
      client.events.add(
        SessionLogEvent.fromJson({
          'seq': 2,
          'time': 1792700000002,
          'type': 'agent/inbox/spliced',
          'data': {
            'target': 'next-turn',
            'start': 0,
            'removedCount': 1,
            'inserted': <Object?>[],
            'outcome': 'canceled',
          },
        }),
      );
      client.events.add(
        SessionLogEvent.fromJson({
          'seq': 3,
          'time': 1792700000003,
          'type': 'turn/end',
          'data': {
            'turn': 1,
            'reason': {'kind': 'aborted'},
          },
        }),
      );
      await settle();
      expect(state().pending, isEmpty);
    });

    test('pending prompts take their slot; prompts from elsewhere show too', () async {
      client.events.add(const SessionStatusEvent('s1', true));
      await settle();
      await chat().send('之后再说', mode: SendMode.queue);
      final mine = client.prompts.single.requestId!;

      client.events.add(
        SessionLogEvent.fromJson({
          'seq': 1,
          'time': 1792700000000,
          'type': 'agent/inbox/spliced',
          'data': {
            'target': 'next-turn',
            'start': 0,
            'removedCount': 0,
            'inserted': [msg('q1', '之后再说', mine), msg('q2', '电脑上发的', 'other-device')],
          },
        }),
      );
      await settle();

      final pending = state().pending;
      expect(
        [for (final p in pending) (p.text, p.inboxId, p.slot)],
        [('之后再说', 'q1', InboxSlot.nextTurn), ('电脑上发的', 'q2', InboxSlot.nextTurn)],
      );

      expect(await chat().steerQueued(pending.first), isTrue);
      expect(await chat().withdrawQueued(pending.last), isTrue);
      expect(client.queue, [('q1', false, true), ('q2', true, false)]);
    });

    // Withdrawn elsewhere (canceled), turned into a steer (canceled, then
    // re-added to next-step) or claimed by the agent (no outcome).
    for (final outcome in ['canceled', 'steered', 'claimed']) {
      test('an inbox $outcome keeps the bubble only while it is due', () async {
        client.events.add(const SessionStatusEvent('s1', true));
        await settle();
        await chat().send('图片', attachments: [image], mode: SendMode.queue);
        final id = client.prompts.single.requestId!;
        var seq = 0;
        void splice(
          String target, {
          int removed = 0,
          List<Map<String, Object?>> inserted = const [],
          bool canceled = false,
        }) => client.events.add(
          SessionLogEvent.fromJson({
            'seq': ++seq,
            'time': 1792700000000 + seq,
            'type': 'agent/inbox/spliced',
            'data': {
              'target': target,
              'start': 0,
              'removedCount': removed,
              'inserted': inserted,
              if (canceled) 'outcome': 'canceled',
            },
          }),
        );
        splice('next-turn', inserted: [msg('q1', '图片', id)]);
        await settle();
        splice('next-turn', removed: 1, canceled: outcome != 'claimed');
        if (outcome == 'steered') {
          splice('next-step', inserted: [msg('q1', '图片', id)]);
        }
        await settle();
        if (outcome == 'canceled') {
          expect(state().pending, isEmpty);
          return;
        }
        expect(state().pending.single.attachments, [image]);
        if (outcome == 'steered') {
          expect(state().pending.single.slot, InboxSlot.nextStep);
          splice('next-step', removed: 1);
        }
        client.events.add(
          SessionLogEvent.fromJson({
            'seq': ++seq,
            'time': 1792700000000 + seq,
            'type': 'user/message',
            'data': msg('u', '图片', id),
          }),
        );
        await settle();
        expect(state().pending, isEmpty);
      });
    }

    test('nothing to act on before the Host reports the item', () async {
      await chat().send('你好');
      final p = state().pending.single;
      expect(p.inboxId, isNull);
      expect(await chat().steerQueued(p), isFalse);
      expect(await chat().withdrawQueued(p), isFalse);
      expect(client.queue, isEmpty);
    });
  });

  // DSH keeps the inbox across a stop but starts no turn for it: what waits
  // goes again under its own request id, which wakes the agent.
  group('sending what waits right away', () {
    var seq = 0;
    Map<String, Object?> msg(String id, String text, String rpcId, {bool file = false}) => {
      'id': id,
      'role': 'user',
      'content': [
        {'type': 'text', 'text': text},
        if (file)
          {
            'type': 'file',
            'attachment': {'name': 'a.pdf'},
          },
      ],
      'source': {'kind': 'user', 'rpcId': rpcId},
    };
    void log(String type, Map<String, Object?> data) => client.events.add(
      SessionLogEvent.fromJson({'seq': ++seq, 'time': 1792700000000 + seq, 'type': type, 'data': data}),
    );
    void splice(
      String target, {
      int start = 0,
      int removed = 0,
      List<Map<String, Object?>> inserted = const [],
      bool canceled = false,
    }) => log('agent/inbox/spliced', {
      'target': target,
      'start': start,
      'removedCount': removed,
      'inserted': inserted,
      if (canceled) 'outcome': 'canceled',
    });
    PendingPrompt bubble(String text) => state().pending.firstWhere((p) => p.text == text);

    setUp(() => seq = 0);

    /// A running turn with [steps] (interjections) and [turns] (queued)
    /// sent from here and placed in the inbox as `i-<text>`; their request
    /// ids in that order.
    Future<List<String>> waiting(List<String> steps, [List<String> turns = const []]) async {
      client.events.add(const SessionStatusEvent('s1', true));
      await waitForChat((next) => next.running);
      final ids = <String, String>{};
      for (final text in [...steps, ...turns]) {
        await chat().send(text, mode: steps.contains(text) ? SendMode.now : SendMode.queue);
        ids[text] = client.prompts.last.requestId!;
      }
      splice('next-step', inserted: [for (final t in steps) msg('i-$t', t, ids[t]!)]);
      splice('next-turn', inserted: [for (final t in turns) msg('i-$t', t, ids[t]!)]);
      await waitForChat(
        (next) => ids.entries.every(
          (entry) => next.pending.any(
            (prompt) =>
                prompt.requestId == entry.value &&
                prompt.inboxId == 'i-${entry.key}' &&
                prompt.slot == (steps.contains(entry.key) ? InboxSlot.nextStep : InboxSlot.nextTurn),
          ),
        ),
      );
      client.calls.clear();
      return ids.values.toList();
    }

    for (final fate in ['withdrawn', 'restored', 'echoed', 'completed']) {
      test('canceling a steer does not leave a failed copy when $fate', () async {
        final id = (await waiting(['steer'])).single;
        if (fate == 'withdrawn') expect(await chat().withdrawQueued(bubble('steer')), isTrue);
        splice('next-step', removed: 1, canceled: true);
        await settle();
        final input = msg('i-steer', 'steer', id);
        if (fate == 'restored') splice('next-turn', inserted: [input]);
        if (fate == 'echoed') log('user/message', input);
        log('turn/end', {
          'turn': 1,
          'reason': {'kind': fate == 'completed' ? 'completed' : 'aborted'},
        });
        await settle();
        if (fate == 'restored') {
          expect(state().pending.single.inboxId, 'i-steer');
          expect(state().pending.single.failed, isFalse);
        } else {
          expect(state().pending, isEmpty);
        }
      });
    }

    Future<List<PendingPrompt>> sendNowAfterStop(PendingPrompt prompt) async {
      final sending = chat().sendNow(prompt);
      await waitForChat((next) => next.stopping);
      client.events.add(const SessionStatusEvent('s1', false));
      return sending;
    }

    testWidgets('waiting waits for a delayed inbox publication before send-now', (tester) async {
      var publishes = 0;
      await runZoned(
        () async {
          await inTestClock(tester);
          try {
            var prepared = false;
            final waitingReady = waiting(['插话一', '插话二'], ['排队']).then((ids) {
              prepared = true;
              return ids;
            });
            await tester.pump();
            await tester.pump(const Duration(milliseconds: 60));
            await tester.pump(const Duration(milliseconds: 60));
            expect(state().running, isTrue);
            expect(state().pending.map((p) => p.inboxId), [null, null, null]);
            final returnedBeforePublication = prepared;
            final callsBefore = [...client.calls];
            expect(await chat().sendNow(bubble('插话一')), isEmpty);
            expect(client.calls, callsBefore, reason: 'An unpublished inbox item cannot be acted on.');

            await tester.pump(const Duration(milliseconds: 120));
            await waitingReady;
            expect(returnedBeforePublication, isFalse, reason: 'waiting must observe the public inbox, not a delay.');
            expect(bubble('插话一').inboxId, 'i-插话一');
            final sending = sendNowAfterStop(bubble('插话一'));
            await tester.pump();
            await tester.pump(const Duration(milliseconds: 32));
            expect(await sending, isEmpty);
            expect(client.calls, ['remove:i-插话一', 'cancel', 'remove:i-排队', 'prompt:steer:插话一', 'prompt:queue:排队']);
          } finally {
            container.dispose();
          }
        },
        zoneSpecification: ZoneSpecification(
          createTimer: (self, parent, zone, duration, callback) {
            // Running is published normally; only the following inbox batch
            // arrives after the old fixture's fixed 60ms wait has elapsed.
            if (duration == const Duration(milliseconds: 32) && ++publishes == 2) {
              duration = const Duration(milliseconds: 120);
            }
            return parent.createTimer(zone, duration, callback);
          },
        ),
      );
    });

    test('立即发送: cancel acknowledgement alone cannot start the next turn', () async {
      log('turn/start', {'turn': 1});
      final ids = await waiting(['用中文']);
      final sending = chat().sendNow(bubble('用中文'));
      await waitForChat((next) => next.stopping);
      await container.pump();
      expect(client.calls, ['remove:i-用中文', 'cancel']);

      log('turn/end', {
        'turn': 1,
        'reason': {
          'kind': 'aborted',
          'reason': {'kind': 'user'},
        },
      });
      log('turn/start', {'turn': 2});
      await container.pump();
      expect(client.calls, ['remove:i-用中文', 'cancel'], reason: 'The Host is still busy after the earlier turn ends.');
      client.events.add(const SessionStatusEvent('s1', false));
      expect(await sending, isEmpty);
      expect(client.calls, ['remove:i-用中文', 'cancel', 'prompt:steer:用中文']);
      // Back in under a new request id: the Host would only acknowledge the old one.
      expect(client.prompts.last.requestId, isNot(ids.single));
      expect(state().stopping, isFalse);
    });

    test('立即发送: the bubble stays put while it is out', () async {
      final ids = await waiting(['用中文']);
      client.promptResult = Completer<String>();
      final sending = chat().sendNow(bubble('用中文'));
      await settle();
      // The removal comes back as a canceled splice, like a withdrawal.
      splice('next-step', removed: 1, canceled: true);
      await settle();
      final out = state().pending.single;
      expect(out.requestId, ids.single);
      expect(out.inboxId, isNull);
      expect(out.mode, SendMode.now);
      // Back before the inbox says so: still there.
      client.events.add(const SessionStatusEvent('s1', false));
      await settle();
      // Back in under a new request id: the Host would only acknowledge the old one.
      final reissued = client.prompts.last.requestId!;
      expect(reissued, isNot(ids.single));
      client.promptResult!.complete(reissued);
      expect(await sending, isEmpty);
      await settle();
      // The bubble follows it, and its echo lands there.
      expect(state().pending.single.requestId, reissued);
      splice('next-step', inserted: [msg('i2', '用中文', reissued)]);
      await settle();
      expect(state().pending.single.inboxId, 'i2');
      expect(state().pending.single.slot, InboxSlot.nextStep);
    });

    test('立即发送: already read by the agent, nothing is stopped', () async {
      await waiting(['用中文']);
      client.gone.add('i-用中文');
      expect(await chat().sendNow(bubble('用中文')), isEmpty);
      expect(client.calls, ['remove:i-用中文']);
      expect(state().stopping, isFalse);
      expect(state().error, isNull);
      expect(state().pending.single.inboxId, 'i-用中文');
    });

    test('立即发送: files go up again, images inline', () async {
      client.events.add(const SessionStatusEvent('s1', true));
      await settle();
      await chat().send('看看这个', attachments: [file, image]);
      final id = client.prompts.single.requestId!;
      splice('next-step', inserted: [msg('i1', '看看这个', id)]);
      await settle();
      client.calls.clear();
      expect(await sendNowAfterStop(bubble('看看这个')), isEmpty);
      // Taking it out retired the receipt of the first upload.
      expect(client.calls, ['remove:i1', 'cancel', 'upload:notes.md', 'prompt:steer:看看这个']);
      expect(client.prompts.last.receipts, ['receipt-notes.md']);
      expect(client.prompts.last.images, 1);
      // Back in under a new request id: the Host would only acknowledge the old one.
      expect(client.prompts.last.requestId, isNot(id));
    });

    test('立即发送: the queue behind it goes back after it', () async {
      await waiting(['插话'], ['先排的', '后排的']);
      expect(await sendNowAfterStop(bubble('先排的')), isEmpty);
      expect(client.calls, ['remove:i-先排的', 'cancel', 'remove:i-后排的', 'prompt:queue:先排的', 'prompt:queue:后排的']);
    });

    test('立即发送 on an interjection: the whole queue goes after it', () async {
      await waiting(['插话一', '插话二'], ['排队']);
      expect(await sendNowAfterStop(bubble('插话一')), isEmpty);
      expect(client.calls, ['remove:i-插话一', 'cancel', 'remove:i-排队', 'prompt:steer:插话一', 'prompt:queue:排队']);
    });

    test('立即发送: a failed stop keeps a retry card even if the removal event is late', () async {
      final ids = await waiting(['用中文'], ['后排的']);
      client.cancelError = StateError('raw');
      expect(await chat().sendNow(bubble('用中文')), isEmpty);
      expect(client.calls, ['remove:i-用中文', 'cancel']);
      expect(state().stopping, isFalse);
      expect(state().error, '没能停下，再试一次');
      splice('next-turn', start: 1, inserted: [msg('new', '另一条', 'new-request')]);
      await waitForChat((next) => next.pending.any((p) => p.inboxId == 'new'));
      splice('next-step', removed: 1, canceled: true);
      await waitForChat((next) => next.pending.every((p) => p.inboxId != 'i-用中文'));
      final failed = bubble('用中文');
      expect(failed.failed, isTrue);
      expect(failed.requestId, ids.first);
      expect(bubble('后排的').inboxId, 'i-后排的');
    });

    test('立即发送: replacing the same Host follow during stop retains the removed message', () async {
      final ids = await waiting(['用中文']);
      final sending = chat().sendNow(bubble('用中文'));
      await waitForChat((next) => next.stopping);
      await container.pump();
      splice('next-step', removed: 1, canceled: true);
      client.events.add(SessionSyncEvent(SessionFollowEpoch()));
      expect(await sending, isEmpty);
      expect(client.calls, ['remove:i-用中文', 'cancel']);
      expect(state().controlReady, isFalse);
      expect(bubble('用中文').failed, isTrue);
      expect(bubble('用中文').requestId, ids.single);
    });

    test('立即发送: recovery retains the message after the old card was pruned', () async {
      final ids = await waiting(['用中文']);
      client.cancelResult = Completer<void>();
      final sending = chat().sendNow(bubble('用中文'));
      await waitForChat((next) => next.stopping);
      splice('next-step', removed: 1, canceled: true);
      client.events.add(SessionSyncEvent(SessionFollowEpoch()));
      await waitForChat((next) => !next.controlReady && next.pending.isEmpty);
      client.cancelResult!.complete();
      expect(await sending, isEmpty);
      expect(client.calls, ['remove:i-用中文', 'cancel']);
      expect(bubble('用中文').failed, isTrue);
      expect(bubble('用中文').requestId, ids.single);
    });

    testWidgets('立即发送: a stop timeout never resends the message', (tester) async {
      await inTestClock(tester);
      try {
        final ready = waiting(['用中文']);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 32));
        await tester.pump(const Duration(milliseconds: 32));
        final ids = await ready;
        final sending = chat().sendNow(bubble('用中文'));
        await tester.pump();
        splice('next-step', removed: 1, canceled: true);
        await tester.pump(const Duration(milliseconds: 32));
        expect(state().stopping, isTrue);

        await tester.pump(const Duration(seconds: 10));
        expect(await sending, isEmpty);
        expect(client.calls, ['remove:i-用中文', 'cancel']);
        expect(state().stopping, isFalse);
        expect(state().error, '没能停下，再试一次');
        expect(bubble('用中文').failed, isTrue);
        expect(bubble('用中文').requestId, ids.single);
      } finally {
        container.dispose();
      }
    });

    test('立即发送: not back in goes to the caller, bubble gone', () async {
      await waiting(['用中文']);
      client.promptError = const DshRemoteException('session/agent-busy', 'busy', {'reason': 'x'});
      final prompt = bubble('用中文');
      // What DSH reports for the removal.
      splice('next-step', removed: 1, canceled: true);
      final lost = await sendNowAfterStop(prompt);
      expect([for (final p in lost) p.text], ['用中文']);
      await settle();
      expect(state().pending, isEmpty);
      expect(state().error, '发送失败：AI 正忙，稍后再试');
    });

    test('multiple put-back failures keep the extra messages out of the single composer', () async {
      await waiting([], ['第一', '第二', '第三']);
      client.promptError = const DshRemoteException('session/agent-busy', 'busy');
      final prompt = bubble('第一');
      splice('next-turn', removed: 3, canceled: true);
      final lost = await sendNowAfterStop(prompt);
      await settle();
      expect(lost.map((p) => p.text), ['第一']);
      expect(client.calls.where((call) => call.startsWith('prompt:')), ['prompt:queue:第一']);
      expect(state().pending.map((p) => p.text), ['第二', '第三']);
      expect(state().pending.every((p) => p.failed), isTrue);
    });

    test('立即发送: an unknown outcome keeps the request id for a retry', () async {
      final ids = await waiting(['用中文']);
      client.promptError = const DshCarrierLostException('gone');
      expect(await sendNowAfterStop(bubble('用中文')), hasLength(1));
      // It went back in under a new id; that one may have landed, so the retry keeps it.
      final reissued = client.prompts.last.requestId;
      expect(reissued, isNot(ids.single));
      client.promptError = null;
      await chat().send('用中文');
      expect(client.prompts.last.requestId, reissued);
    });

    testWidgets('plain text from elsewhere can go now; attachments cannot', (tester) async {
      await inTestClock(tester);
      Future<void> publish() async {
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 32));
      }

      client.events.add(const SessionStatusEvent('s1', true));
      await publish();
      splice('next-turn', inserted: [msg('i1', '电脑上发的', 'other'), msg('i2', '带附件的', 'other-file', file: true)]);
      await publish();
      expect(bubble('电脑上发的').resendable, isTrue);
      expect(bubble('带附件的').resendable, isFalse);
      expect(await chat().sendNow(bubble('带附件的')), isEmpty);
      expect(client.calls, isEmpty);

      client.promptResult = Completer<String>();
      final sending = chat().sendNow(bubble('电脑上发的'));
      await publish();
      splice('next-turn', removed: 1, canceled: true);
      await publish();
      // Ours while it is out: the bubble stays.
      expect(bubble('电脑上发的').requestId, 'other');
      client.events.add(const SessionStatusEvent('s1', false));
      await publish();
      client.promptResult!.complete('other');
      await sending;
      expect(client.calls, ['remove:i1', 'cancel', 'prompt:queue:电脑上发的']);
      // Back in under a new request id: the Host would only acknowledge the old one.
      expect(client.prompts.last.requestId, isNot('other'));
      // testWidgets checks pending timers before the outer tearDown runs.
      container.dispose();
    });

    test('发送 with no turn running wakes it without a stop', () async {
      splice('next-turn', inserted: [msg('i1', '卡住的', 'r-old')]);
      await settle();
      expect(state().running, isFalse);
      expect(await chat().sendNow(bubble('卡住的')), isEmpty);
      expect(client.calls, ['remove:i1', 'prompt:queue:卡住的']);
    });

    test('a late stop acknowledgement never wakes the replacement inbox item', () async {
      await waiting([], ['original']);
      final result = client.cancelResult = Completer<void>();
      final stopped = chat().cancel();
      await waitForChat((next) => next.stopping);
      client.events.add(const SessionStatusEvent('s1', false));
      splice('next-turn', removed: 1, inserted: [msg('other', 'new prompt', 'other-request')]);
      await waitForChat((next) => !next.running && next.pending.any((p) => p.inboxId == 'other'));
      result.complete();
      expect(await stopped, isEmpty);
      expect(client.calls, ['cancel']);
      expect(bubble('new prompt').inboxId, 'other');
    });

    test('a prompt sent before stop can still receive its inbox slot during cancellation', () async {
      client.events.add(const SessionStatusEvent('s1', true));
      await waitForChat((next) => next.running);
      await chat().send('before stop', mode: SendMode.queue);
      final request = client.prompts.last.requestId!;
      expect(bubble('before stop').inboxId, isNull);
      client.calls.clear();
      final result = client.cancelResult = Completer<void>();
      final stopped = chat().cancel();
      await waitForChat((next) => next.stopping);
      splice('next-turn', inserted: [msg('placed', 'before stop', request)]);
      client.events.add(const SessionStatusEvent('s1', false));
      await waitForChat((next) => !next.running && next.pending.any((p) => p.inboxId == 'placed'));
      result.complete();
      expect(await stopped, isEmpty);
      expect(client.calls, ['cancel', 'remove:placed', 'prompt:queue:before stop']);
    });

    test('stop: the last waiting prompt goes out and back, order kept', () async {
      final ids = await waiting(['插话一', '插话二'], ['排队一', '排队二']);
      final stopped = chat().cancel();
      await settle();
      expect(client.calls, ['cancel']);
      client.events.add(const SessionStatusEvent('s1', false));
      expect(await stopped, isEmpty);
      expect(client.calls, ['cancel', 'remove:i-排队二', 'prompt:queue:排队二']);
      // Back in under a new request id: the Host would only acknowledge the old one.
      expect(client.prompts.last.requestId, isNot(ids.last));
    });

    test('stop: interjections only, the last one goes back as one', () async {
      await waiting(['插话一', '插话二']);
      final stopped = chat().cancel();
      await settle();
      expect(client.calls, ['cancel']);
      client.events.add(const SessionStatusEvent('s1', false));
      expect(await stopped, isEmpty);
      expect(client.calls, ['cancel', 'remove:i-插话二', 'prompt:steer:插话二']);
    });

    test('stop: an empty inbox, or a failed stop, just stops', () async {
      client.events.add(const SessionStatusEvent('s1', true));
      await settle();
      await chat().cancel();
      expect(client.calls, ['cancel']);

      client.events.add(const SessionStatusEvent('s1', false));
      await settle();
      await waiting(['插话']);
      client.cancelError = StateError('raw');
      await chat().cancel();
      expect(client.calls, ['cancel']);
      expect(state().error, '没能停下，再试一次');
    });

    test('stop: a last prompt that cannot go again stays put', () async {
      client.events.add(const SessionStatusEvent('s1', true));
      await settle();
      splice('next-turn', inserted: [msg('i1', '带附件的', 'other', file: true)]);
      await settle();
      await chat().cancel();
      expect(client.calls, ['cancel']);
    });

    test('stopping ends with the turn, even when the next starts at once', () async {
      client.events.add(const SessionStatusEvent('s1', true));
      await settle();
      await chat().cancel();
      expect(state().stopping, isTrue);
      log('turn/end', {
        'turn': 1,
        'reason': {
          'kind': 'aborted',
          'reason': {'kind': 'user'},
        },
      });
      log('turn/start', {'turn': 2});
      await settle();
      expect(state().running, isTrue);
      expect(state().stopping, isFalse);
    });
  });
}
