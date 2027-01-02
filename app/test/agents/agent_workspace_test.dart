import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dsh_app/state/agent_backend_state.dart';
import 'package:dsh_app/state/agent_workspace.dart';
import 'package:dsh_app/state/artifact_files.dart';
import 'package:dsh_app/state/artifacts.dart';
import 'package:dsh_app/state/hosts_state.dart';
import 'package:dsh_app/state/workspace_state.dart';
import 'package:dsh_app/ui/chat/agent_chat_list.dart';
import 'package:dsh_app/ui/chat/artifact_preview.dart';
import 'package:dsh_app/ui/chat/turn_summary.dart' show agentReplyArtifacts;
import 'package:dsh_app/ui/chat/widgets/artifact_card.dart';
import 'package:dsh_app/ui/features/all_features_page.dart';
import 'package:dsh_app/ui/features/feature_catalog.dart';
import 'package:dsh_app/ui/files/files_page.dart';
import 'package:dsh_app/ui/files/recent_workspace_files.dart' show RecentWorkspaceFiles;
import 'package:dsh_app/ui/files/workspace_browser.dart' show WorkspaceBrowser;
import 'package:dsh_app/ui/session/agent_conversation_panel.dart';
import 'package:dsh_app/ui/session/session_artifacts.dart';
import 'package:dsh_app/ui/session/session_detail_page.dart' show AgentTrajectoryTab;
import 'package:dsh_app/ui/session/workspace_files.dart' show WorkspaceFilesTab;
import 'package:dsh_app/ui/session/workspace_upload.dart' show WorkspaceUploadRow;
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gpt_markdown/gpt_markdown.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../chat/support/harness.dart';

class _Host extends ActiveHostController {
  @override
  HostRef build() => HostRef.local;
  @override
  void select(HostRef host) => state = host;
}

class _Agent extends AgentChatController {
  bool supported = true;
  String root = '/work', file = 'report.pdf';
  AgentTranscript? transcript;
  Completer<Object?>? hold;
  final calls = <(String, String, Map<String, Object?>)>[];

  @override
  AgentChatView build() => _view('one');

  AgentChatView _view(String id) => AgentChatView(
    backendId: 'codex',
    transcript: transcript,
    session: AgentAttachment.fromJson({
      'key': 'codex/$id',
      'sessionId': id,
      'instanceId': 'proc-$id',
      'backendId': 'codex',
      'title': 'Current agent',
      'status': 'idle',
      'cwd': root,
      if (supported) 'workspaceFiles': true,
    }).session,
  );

  void select(String id) => state = _view(id);

  @override
  Future<Object?> workspaceFile(String key, String instance, Map<String, Object?> args) async {
    calls.add((key, instance, args));
    if (hold != null) return hold!.future;
    final folder = root.startsWith('/') ? '$root/out' : '$root\\out';
    if (args['method'] == 'read' && args['path'] == folder) {
      throw const DshRemoteException('agent-backends/workspace-file/is-directory', 'directory');
    }
    final meta = {'absolutePath': '$root/$file', 'version': 'v1', 'bytes': 6};
    return switch (args['method']) {
      'list' => {
        'path': '',
        'entries': [
          {'name': file, 'type': 'file', 'size': 6, 'mtimeMs': 1720000000000},
        ],
      },
      'stat' => meta,
      'read' => {...meta, 'lines': 1, 'text': 'abcdef', 'offset': 1, 'eof': true},
      'readBytes' => {...meta, 'data': base64Encode(utf8.encode('abcdef')), 'offset': 0, 'eof': true},
      'search' => [
        {'path': file, 'kind': 'file'},
      ],
      _ => throw StateError('Unexpected Agent file operation'),
    };
  }
}

void main() {
  late _Agent agent;
  ChatHarness harness() => ChatHarness(
    session: 'unrelated-dsh',
    extra: [
      activeHostProvider.overrideWith(_Host.new),
      activeAgentBackendProvider.overrideWithValue('codex'),
      agentChatProvider.overrideWith(() => agent),
    ],
  );

  setUp(() {
    agent = _Agent();
    SharedPreferences.setMockInitialValues({});
  });

  test('a live Agent reads and downloads through its own instance on a local or SSH Host', () async {
    final container = ProviderContainer.test(overrides: harness().overrides);
    final root = await Directory.systemTemp.createTemp('agent-preview');
    addTearDown(() => root.delete(recursive: true));
    for (final host in [HostRef.local, const HostRef.ssh('workstation')]) {
      container.read(activeHostProvider.notifier).select(host);
      final workspace = container.read(activeAgentWorkspaceProvider)!;
      final id = workspace.id;
      expect(container.read(workspaceRootProvider(id)), '/work');
      expect(await container.read(workspaceFolderTargetProvider((id, '')).future), isNull);
      final source = container.read(workspaceSourceProvider(id))!;
      final entry = (await source.list('')).entries.single;
      expect(entry.name, 'report.pdf');
      expect(entry.modifiedAt?.millisecondsSinceEpoch, 1720000000000);
      expect((await source.search('report')).single.name, 'report.pdf');
      expect((await source.read('notes.txt', limit: 20)).text, 'abcdef');
      expect(agent.calls.last.$3['range'], {'offset': 1, 'limit': 20});
      final files = ArtifactFiles(
        connection: workspace.connection,
        channel: const FilesChannel(),
        cacheRoot: () async => root,
      );
      expect(files.canConvertOffice, isFalse);
      const report = Artifact(path: '/work/report.pdf', turn: 1, origin: ArtifactOrigin.linked);
      final copy = await files.materialize(id, report);
      expect(await copy.readAsString(), 'abcdef');
      expect(agent.calls.last.$3['method'], 'readBytes');
      expect(agent.calls.last.$3['range'], containsPair('offset', 0));
      expect(agent.calls.every((e) => e.$1 == 'codex/one' && e.$2 == 'proc-one'), isTrue);
      agent.calls.clear();
    }
  });

  for (final changeHost in [false, true]) {
    test('old workspace rejects pending and subsequent calls after changing ${changeHost ? 'host' : 'chat'}', () async {
      final container = ProviderContainer.test(overrides: harness().overrides);
      final current = container.read(activeAgentWorkspaceProvider)!;
      agent.select('one');
      expect(container.read(activeAgentWorkspaceProvider)?.connection, same(current.connection));
      final source = container.read(workspaceSourceProvider(current.id))!;
      final oldFiles = container.read(artifactFilesFor(current.id));
      agent.hold = Completer();
      final listing = source.list('');
      if (changeHost) {
        container.read(activeHostProvider.notifier).select(const HostRef.ssh('new'));
      } else {
        agent.select('two');
      }
      expect(container.read(workspaceSourceProvider(current.id)), isNull);
      agent.hold!.complete({'entries': []});
      await expectLater(listing, throwsA(isA<DshClosedException>()));
      await expectLater(source.list(''), throwsA(isA<DshClosedException>()));
      const report = Artifact(path: '/work/report.pdf', turn: 1, origin: ArtifactOrigin.linked);
      await expectLater(oldFiles.materialize(current.id, report), throwsA(isA<ArtifactError>()));
      expect(agent.calls, hasLength(1));
    });
  }

  for (final supported in [true, false]) {
    testWidgets('files entry uses the active Agent with workspace support = $supported', (tester) async {
      agent.supported = supported;
      final files = featureSections.expand((s) => s.items).singleWhere((item) => item.id == 'files');
      await tester.pumpWidget(
        testApp(
          AllFeaturesPage(
            sections: [
              FeatureSection('Work', [files]),
            ],
          ),
          overrides: harness().overrides,
        ),
      );
      await pumpFrames(tester);
      expect(find.text('Current agent'), findsOneWidget);
      await tester.tap(find.text('文件'));
      await pumpFrames(tester);
      if (supported) {
        expect(find.byType(WorkspaceFilesPage), findsOneWidget);
        expect(find.byType(WorkspaceUploadRow, skipOffstage: false), findsNothing);
        expect(find.byType(RecentWorkspaceFiles, skipOffstage: false), findsNothing);
        expect(find.text('report.pdf'), findsOneWidget);
        expect(agent.calls.map((call) => call.$3['method']), ['list']);
        await tester.tap(find.byTooltip('排序与显示'));
        await pumpFrames(tester);
        expect(find.text('按名称'), findsOneWidget);
        expect(find.text('显示隐藏文件和文件夹'), findsNothing);
      } else {
        expect(find.text('这个连接不支持浏览文件'), findsOneWidget);
        expect(agent.calls, isEmpty);
      }
    });
  }

  for (final root in ['/work', r'C:\work']) {
    testWidgets('Agent folder links open their own workspace on $root', (tester) async {
      agent.root = root;
      agent.file = root.startsWith('/') ? 'report-16:30.txt' : 'report-1630.txt';
      await tester.pumpWidget(
        testApp(
          Consumer(
            builder: (context, ref, _) {
              final id = ref.watch(activeAgentWorkspaceProvider)!.id;
              return ArtifactPreviewPage(
                sessionId: id,
                artifact: Artifact(
                  path: root.startsWith('/') ? '$root/out' : r'C:\work\out',
                  origin: ArtifactOrigin.linked,
                  turn: 1,
                ),
              );
            },
          ),
          overrides: harness().overrides,
        ),
      );
      await pumpFrames(tester);
      expect(tester.widget<WorkspaceFilesPage>(find.byType(WorkspaceFilesPage)).initialPath, 'out');
      expect(find.byType(WorkspaceUploadRow, skipOffstage: false), findsNothing);
      expect(find.text(agent.file), findsOneWidget);
      await tester.tap(find.text(agent.file));
      await pumpFrames(tester);
      expect(agent.calls.last.$3['path'], '$root/out/${agent.file}');
      expect(agent.calls.every((e) => e.$1 == 'codex/one' && e.$2 == 'proc-one'), isTrue);
      expect(find.textContaining('abcdef', findRichText: true), findsOneWidget);
    });
  }

  testWidgets('switching chats retires the already loaded Agent preview and its file actions', (tester) async {
    agent.file = 'notes.txt';
    await tester.pumpWidget(
      testApp(
        Consumer(
          builder: (context, ref, _) {
            final id = ref.read(activeAgentWorkspaceProvider)!.id;
            return ArtifactPreviewPage(
              sessionId: id,
              artifact: const Artifact(path: '/work/notes.txt', origin: ArtifactOrigin.linked, turn: 1),
            );
          },
        ),
        overrides: harness().overrides,
      ),
    );
    await pumpFrames(tester);
    expect(find.textContaining('abcdef', findRichText: true), findsOneWidget);
    expect(find.byTooltip('分享'), findsOneWidget);
    agent.select('two');
    await pumpFrames(tester);
    expect(find.textContaining('abcdef', findRichText: true), findsNothing);
    expect(find.byTooltip('分享'), findsNothing);
    expect(find.text('对话已变化'), findsOneWidget);
    expect(agent.calls.every((e) => e.$1 == 'codex/one'), isTrue);
  });

  testWidgets('All features opens Agent deliveries and details without borrowing the DSH chat', (tester) async {
    agent.transcript = AgentTranscript()
      ..reset([
        {'type': 'turn.start', 'turn': 1, 'origin': 'user', 'time': 1},
        {'type': 'user.message', 'id': 'u', 'seq': 1, 'time': 1, 'source': 'user', 'text': 'PDF', 'blocks': []},
        {'type': 'assistant.attempt.start', 'attemptId': 'a', 'turn': 1, 'step': 1, 'time': 2},
        {
          'type': 'assistant.message',
          'seq': 2,
          'anchor': 'm',
          'attemptId': 'a',
          'time': 3,
          'canonical': true,
          'blocks': [
            {'type': 'text', 'text': '[Report](report.pdf)'},
          ],
        },
        {
          'type': 'turn.end',
          'turn': 1,
          'time': 4,
          'reason': {'kind': 'completed'},
        },
      ]);
    final items = featureSections.expand((s) => s.items).where((item) => item.agentFeature || item.id == 'jobs');
    await tester.pumpWidget(
      testApp(AllFeaturesPage(sections: [FeatureSection('Work', items.toList())]), overrides: harness().overrides),
    );
    await pumpFrames(tester);
    expect(find.text('此功能需要打开 DSH 对话'), findsOneWidget);
    await tester.tap(find.text('产出的文件'));
    await pumpFrames(tester);
    expect(find.byType(SessionArtifactsPage), findsOneWidget);
    final tile = tester.widget<ArtifactTile>(find.byType(ArtifactTile));
    expect(tile.artifact.path, '/work/report.pdf');
    expect(isAgentWorkspace(tile.sessionId), isTrue);
    agent.select('two');
    await pumpFrames(tester);
    expect(find.byType(ArtifactTile), findsNothing);
    await tester.binding.handlePopRoute();
    await pumpFrames(tester);
    await tester.tap(find.text('对话详情'));
    await pumpFrames(tester);
    expect(find.byType(AgentConversationPanel), findsOneWidget);
    final panel = find.byType(AgentConversationPanel);
    await tester.tap(find.descendant(of: panel, matching: find.text('轨迹')));
    await pumpFrames(tester);
    expect(find.byType(AgentTrajectoryTab), findsOneWidget);
    expect(find.text('PDF'), findsOneWidget);
    await tester.tap(find.descendant(of: panel, matching: find.text('文件')));
    await pumpFrames(tester);
    final files = tester.widget<WorkspaceFilesTab>(find.byType(WorkspaceFilesTab));
    expect(isAgentWorkspace(files.sessionId), isTrue);
    expect(files.sessionId, isNot(tile.sessionId));
    expect(find.byType(WorkspaceUploadRow, skipOffstage: false), findsNothing);
    expect(find.byType(RecentWorkspaceFiles, skipOffstage: false), findsNothing);
    expect(tester.widget<WorkspaceBrowser>(find.byType(WorkspaceBrowser)).backend, 'codex');
  });

  testWidgets('finished replies open workspace PDFs from both cards and Markdown links', (tester) async {
    final previews = <ArtifactPreviewPage>[];
    final time = DateTime(2026);
    final items = <ChatItem>[
      UserChatItem(seq: 1, time: time, text: 'PDF', images: const [], files: const []),
      const AssistantChatItem(
        id: 'r',
        seq: 3,
        text: '[报告](report.pdf)\n\n[外部](https://example.org/a.pdf)',
        reasoning: '',
      ),
    ];
    final turns = [TurnTrace(turn: 1, startSeq: 1, endSeq: 4, start: time, end: time, spans: const [])];
    expect(agentReplyArtifacts(items, turns, '/work').single.files.single.path, '/work/report.pdf');
    await tester.pumpWidget(
      testApp(
        PreviewHost(
          show: (page) => previews.add(page as ArtifactPreviewPage),
          child: Scaffold(
            body: Consumer(
              builder: (context, ref, _) => AgentChatList(
                items: items,
                turns: turns,
                running: false,
                backend: 'codex',
                sessionId: 'ext:codex:one',
                workspace: ref.watch(activeAgentWorkspaceProvider),
              ),
            ),
          ),
        ),
        overrides: harness().overrides,
      ),
    );
    await pumpFrames(tester);
    expect(find.byType(ArtifactCard), findsOneWidget);
    expect(find.textContaining('6 B'), findsOneWidget);
    await tester.tap(find.byType(ArtifactTile));
    await pumpFrames(tester);
    tester.widget<GptMarkdown>(find.byType(GptMarkdown).last).onLinkTap!('report.pdf', '报告');
    await pumpFrames(tester);
    expect(previews, hasLength(2));
    expect(previews.last.sessionId, previews.first.sessionId);
    expect(isAgentWorkspace(previews.first.sessionId), isTrue);
    expect(previews.last.artifact.path, '/work/report.pdf');
  });
}
