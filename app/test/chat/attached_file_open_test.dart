// A tap on an attached file shows it, wherever its card is: waiting in a composer, sent to DSH,
// sent to another agent, said in a room. The cards used to do nothing.

import 'dart:convert';
import 'dart:io';

import 'package:dsh_app/state/agent_backend_state.dart';
import 'package:dsh_app/state/agent_workspace.dart';
import 'package:dsh_app/state/attachments.dart';
import 'package:dsh_app/state/connection_state.dart';
import 'package:dsh_app/state/hosts_state.dart';
import 'package:dsh_app/ui/chat/agent_chat_list.dart';
import 'package:dsh_app/ui/chat/artifact_preview.dart';
import 'package:dsh_app/ui/chat/widgets/attachments.dart';
import 'package:dsh_app/ui/chat/widgets/open_file.dart';
import 'package:dsh_app/ui/hive/hive_files.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/composer_fakes.dart';
import 'support/harness.dart';

const _paths = MethodChannel('plugins.flutter.io/path_provider');

class _Host extends ActiveHostController {
  @override
  HostRef build() => HostRef.local;
}

class _Agent extends AgentChatController {
  @override
  AgentChatView build() => AgentChatView(
    backendId: 'codex',
    session: AgentAttachment.fromJson({
      'key': 'codex/one',
      'sessionId': 'one',
      'instanceId': 'proc',
      'backendId': 'codex',
      'title': 'Agent',
      'status': 'idle',
      'cwd': '/work',
      'workspaceFiles': true,
    }).session,
  );
}

class _Watch implements HiveWatch {
  final asked = <(String, String)>[];

  @override
  Future<Uint8List> roomFile(String room, String id) async {
    asked.add((room, id));
    return utf8.encode('said in the room');
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  late Directory cache;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    cache = Directory.systemTemp.createTempSync('attached-file-');
    TestWidgetsFlutterBinding.ensureInitialized().defaultBinaryMessenger.setMockMethodCallHandler(
      _paths,
      (_) async => cache.path,
    );
  });
  tearDown(() => cache.deleteSync(recursive: true));

  Future<void> tapAndRead(WidgetTester tester, String name, String words) async {
    await tester.tap(find.text(name));
    final shown = find.textContaining(words, findRichText: true);
    for (var i = 0; i < 20 || (i < 300 && shown.evaluate().isEmpty); i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
      await tester.pump(const Duration(milliseconds: 50));
    }
  }

  DraftAttachment draft(String name, String text) => DraftAttachment.sniff(name, utf8.encode(text));

  testWidgets('a file waiting in the composer, and the one on its way, show what they hold', (tester) async {
    usePhoneView(tester);
    final file = draft('notes.txt', 'not sent yet');
    for (final card in [
      ComposerTray(items: [file], onRemove: (_) {}),
      SentAttachments.pending([file]),
    ]) {
      await tester.pumpWidget(
        testApp(
          Scaffold(body: card),
          overrides: ChatHarness(session: 's').overrides,
        ),
      );
      await tapAndRead(tester, 'notes.txt', 'not sent yet');
      expect(find.byType(ArtifactPreviewPage), findsOneWidget);
      expect(find.textContaining('not sent yet', findRichText: true), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
    }
  });

  testWidgets('a file sent to DSH is read where the Host keeps it', (tester) async {
    usePhoneView(tester);
    final digest = 'ab${'0' * 62}', path = '/srv/dsh/attachments/v1/files/ab/$digest/notes.txt';
    final carrier = FakeRpcCarrier({
      'skills/list': (_) => {
        'skills': [
          {'name': 'dsh-go-ui', 'path': '/srv/dsh/skills/dsh-go-ui/SKILL.md'},
        ],
      },
      'workspaceFiles/stat': (args) => {'absolutePath': args['path'], 'version': 'v', 'bytes': 9},
      'workspaceFiles/read': (args) => {
        'absolutePath': args['path'],
        'version': 'v',
        'text': 'sent file',
        'lines': 1,
        'offset': 1,
        'eof': true,
      },
    });
    final client = DshClient.withCarrier(carrier);
    addTearDown(client.close);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          activeConnectionProvider.overrideWithValue(AsyncData(HostConnection(client: client, isLocal: false))),
        ],
        child: MaterialApp(
          theme: testTheme(Brightness.light),
          home: Scaffold(
            body: SentAttachments.echoed(
              sessionId: 's',
              images: const [],
              files: [FileAttachment(attachmentId: 'sha256:$digest', name: 'notes.txt', bytes: 9)],
            ),
          ),
        ),
      ),
    );
    await tapAndRead(tester, 'notes.txt', 'sent file');
    expect(find.textContaining('sent file', findRichText: true), findsOneWidget);
    expect(carrier.argsOf('workspaceFiles/read').single['path'], path);
  });

  test('a Windows Host keeps its own separators', () {
    const file = FileAttachment(attachmentId: 'sha256:abcd', name: 'a.txt');
    expect(storedAttachmentPath(r'C:\Users\me\.dsh', file), r'C:\Users\me\.dsh\attachments\v1\files\ab\abcd\a.txt');
  });

  testWidgets('a file sent to another agent opens in its workspace', (tester) async {
    final shown = <ArtifactPreviewPage>[];
    final item = UserChatItem(
      seq: 1,
      time: DateTime(2026),
      text: withUploadedFiles('look', ['/work/.dsh-go/uploads/notes.txt']),
      images: const [],
      files: const [],
    );
    await tester.pumpWidget(
      testApp(
        PreviewHost(
          show: (page) => shown.add(page as ArtifactPreviewPage),
          child: Scaffold(
            body: Consumer(
              builder: (context, ref, _) => AgentChatList(
                items: [item],
                turns: const [],
                running: false,
                backend: 'codex',
                sessionId: 'ext:codex:one',
                workspace: ref.watch(activeAgentWorkspaceProvider),
              ),
            ),
          ),
        ),
        overrides: ChatHarness(
          session: 'other',
          extra: [
            activeHostProvider.overrideWith(_Host.new),
            activeAgentBackendProvider.overrideWithValue('codex'),
            agentChatProvider.overrideWith(_Agent.new),
          ],
        ).overrides,
      ),
    );
    await pumpFrames(tester);
    await tester.tap(find.text('notes.txt'));
    await pumpFrames(tester);
    expect(isAgentWorkspace(shown.single.sessionId), isTrue);
    expect(shown.single.artifact.path, '/work/.dsh-go/uploads/notes.txt');
  });

  testWidgets('a file said in a room is fetched from the Host that holds it', (tester) async {
    usePhoneView(tester);
    final watch = _Watch();
    const file = (id: 'f1', name: 'plan.txt', mediaType: 'text/plain', size: 16, width: null, height: null, here: true);
    await tester.pumpWidget(
      testApp(
        Scaffold(
          body: HiveSaidFiles(room: 'r1', files: const [file], watch: watch),
        ),
        overrides: ChatHarness(session: 's').overrides,
      ),
    );
    await tapAndRead(tester, 'plan.txt', 'said in the room');
    expect(find.textContaining('said in the room', findRichText: true), findsOneWidget);
    expect(watch.asked, [('r1', 'f1')]);
  });
}
