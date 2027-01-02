import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:dsh_app/state/connection_state.dart';
import 'package:dsh_app/state/deepseek_import_state.dart';
import 'package:dsh_app/state/read_list_identity.dart';
import 'package:dsh_app/state/sessions_state.dart';
import 'package:dsh_app/state/workspaces_state.dart';
import 'package:dsh_app/ui/workspace/deepseek_import_pane.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../chat/support/harness.dart';

// A document URI returned by a phone picker need not have a local path.
final class _Archive extends PlatformFile {
  @override
  final uri = Uri.parse('content://documents/zip');
  int? size = 2;
  Completer<int?>? measuring;
  var reads = 0;

  @override
  Future<int?> length() => measuring?.future ?? Future.value(size);

  @override
  Stream<Uint8List> readAsByteStream() async* {
    reads++;
    yield Uint8List.fromList([80, 75]);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Picker extends FilePickerPlatform {
  var result = Completer<PlatformFile?>();

  @override
  Future<PlatformFile?> pickFile({
    String? dialogTitle,
    String? initialDirectory,
    FileType type = FileType.any,
    List<String>? allowedExtensions,
    Function(FilePickerStatus)? onFileLoading,
    int compressionQuality = 0,
    AndroidOptions androidOptions = const AndroidOptions(),
    DarwinOptions darwinOptions = const DarwinOptions(),
    WindowsOptions windowsOptions = const WindowsOptions(),
    LinuxOptions linuxOptions = const LinuxOptions(),
    WebOptions webOptions = const WebOptions(),
  }) => result.future;
}

class _Upload extends DshConnection {
  _Upload() : super(Uri.parse('http://127.0.0.1'));

  final workspaces = <String?>[];
  final replies = <Future<DshHttpStreamResponse>>[];

  @override
  Future<DshHttpStreamResponse> postStream(
    String path,
    Stream<List<int>> bytes, {
    required int length,
    required DshHttpAbort abort,
    Map<String, String>? query,
    String contentType = 'application/octet-stream',
    Duration? headerTimeout,
    Duration? uploadIdleTimeout,
    Duration? idleTimeout,
  }) async {
    workspaces.add(query?['workspaceId']);
    expect(await bytes.expand((chunk) => chunk).toList(), [80, 75]);
    return _imported('fresh');
  }

  @override
  Future<DshHttpStreamResponse> postJsonStream(
    String path,
    Object? body, {
    required DshHttpAbort abort,
    Duration? headerTimeout,
    Duration? idleTimeout,
  }) async {
    expect(path, '/api/deepseek-chat-import/account');
    expect((body as Map)['workspaceId'], 'ws');
    if (replies.isNotEmpty) return replies.removeAt(0);
    return _imported('account');
  }

  DshHttpStreamResponse _imported(String id) {
    final line = jsonEncode({
      'type': 'outcome',
      'outcome': {
        'ok': true,
        'value': {
          'workspaceId': 'ws',
          'workspacePath': '/ws',
          'sessionIds': [id],
          'conversationCount': 1,
          'omittedByLimit': 0,
          'skipped': [],
        },
      },
    });
    return DshHttpStreamResponse(200, 'application/x-ndjson', Stream.value(utf8.encode('$line\n')), () async {});
  }
}

class _Sessions extends FakeSessions {
  @override
  Future<void> refresh() async {}
}

class _Selection extends FixedSession {
  _Selection() : super('current');
  @override
  void select(String? sessionId) => state = sessionId;
}

class _Workspace extends WorkspacePrefsController {
  @override
  WorkspacePrefs build() => const WorkspacePrefs(loaded: true);
  @override
  Future<void> select(String? workspaceId) async => state = state.copyWith(selected: () => workspaceId);
}

void main() {
  late _Picker picker;
  late _Upload first;
  late HostConnection connection;
  late ProviderContainer container;
  late _Archive archive;

  HostConnection connect(_Upload upload) {
    final client = DshClient(upload);
    addTearDown(client.close);
    return HostConnection(client: client, isLocal: true);
  }

  Future<void> begin(WidgetTester tester) async {
    final original = FilePickerPlatform.instance;
    FilePickerPlatform.instance = picker = _Picker();
    addTearDown(() => FilePickerPlatform.instance = original);
    archive = _Archive();
    connection = connect(first = _Upload());
    await tester.pumpWidget(
      testApp(
        const Scaffold(body: DeepSeekImportPane(workspaceId: 'ws')),
        overrides: [
          readListLiveConnectionProvider.overrideWith((ref) => connection),
          sessionsProvider.overrideWith(_Sessions.new),
          currentSessionProvider.overrideWith(_Selection.new),
          workspacePrefsProvider.overrideWith(_Workspace.new),
          deepSeekImportLimitsProvider.overrideWith(
            (ref) async => const DeepSeekImportLimits(maxUploadBytes: 10, maxSessions: 10, account: true),
          ),
        ],
      ),
    );
    container = ProviderScope.containerOf(tester.element(find.byType(DeepSeekImportPane)));
    await tester.pumpAndSettle();
    await tester.tap(find.text('选择导出的 ZIP'));
    await tester.pump();
  }

  Future<void> finishPick(WidgetTester tester) async {
    picker.result.complete(archive);
    await tester.pumpAndSettle();
  }

  testWidgets('a selected ZIP imports and opens the first session in the same workspace', (tester) async {
    await begin(tester);
    await finishPick(tester);
    expect(first.workspaces, ['ws']);
    expect(archive.reads, 1);
    await tester.tap(find.text('打开第一段'));
    await tester.pump();
    expect(container.read(currentSessionProvider), 'fresh');
    expect(container.read(workspacePrefsProvider).selected, 'ws');
  });

  testWidgets('switching connections while the picker is open never uploads to either host', (tester) async {
    await begin(tester);
    final other = _Upload();
    connection = connect(other);
    container.invalidate(readListLiveConnectionProvider);
    await tester.pump();
    await finishPick(tester);
    expect(first.workspaces, isEmpty);
    expect(other.workspaces, isEmpty);
    expect(archive.reads, 0);
  });

  testWidgets('switching while the document provider measures the file does not start an upload', (tester) async {
    await begin(tester);
    final measuring = archive.measuring = Completer<int?>();
    picker.result.complete(archive);
    await tester.pump();
    connection = connect(_Upload());
    container.invalidate(readListLiveConnectionProvider);
    await tester.pump();
    measuring.complete(2);
    await tester.pumpAndSettle();
    expect(first.workspaces, isEmpty);
    expect(archive.reads, 0);
  });

  testWidgets('an account import supersedes a ZIP still being measured', (tester) async {
    await begin(tester);
    final length = archive.measuring = Completer<int?>();
    picker.result.complete(archive);
    await tester.pumpAndSettle();
    await tester.tap(find.text('从主机登录的 DeepSeek 账号导入'));
    await tester.pumpAndSettle();
    expect(find.text('打开第一段'), findsOneWidget);
    length.complete(2);
    await tester.pumpAndSettle();
    expect(first.workspaces, isEmpty);
    expect(archive.reads, 0);
    await tester.tap(find.text('打开第一段'));
    await tester.pump();
    expect(container.read(currentSessionProvider), 'account');
  });

  testWidgets('a retry supersedes the delayed close of a failed import', (tester) async {
    await begin(tester);
    picker.result.complete(null);
    await tester.pumpAndSettle();
    const failure = '{"type":"outcome","outcome":{"ok":false,"error":{"reason":"failed","message":"failed"}}}\n';
    final closing = Completer<void>();
    final retry = Completer<DshHttpStreamResponse>();
    first.replies.addAll([
      Future.value(
        DshHttpStreamResponse(200, 'application/x-ndjson', Stream.value(utf8.encode(failure)), () => closing.future),
      ),
      retry.future,
    ]);
    final account = find.text('从主机登录的 DeepSeek 账号导入');
    await tester.tap(account);
    await tester.pumpAndSettle();
    expect(find.text('导入失败，请重试'), findsOneWidget);
    await tester.tap(account);
    await tester.pump();
    closing.complete();
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(find.text('取消'), findsOneWidget);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(find.text('已取消，已导入的对话会保留'), findsOneWidget);
    retry.complete(first._imported('cancelled'));
    await tester.pumpAndSettle();
    expect(find.text('打开第一段'), findsNothing);
  });

  for (final cancel in [false, true]) {
    testWidgets('a newer file picker supersedes a delayed ZIP (cancel: $cancel)', (tester) async {
      await begin(tester);
      final length = archive.measuring = Completer<int?>();
      picker.result.complete(archive);
      await tester.pumpAndSettle();
      final next = _Archive();
      picker.result = Completer<PlatformFile?>();
      await tester.tap(find.text('选择导出的 ZIP'));
      picker.result.complete(cancel ? null : next);
      await tester.pumpAndSettle();
      length.complete(2);
      await tester.pumpAndSettle();
      expect(first.workspaces, cancel ? isEmpty : ['ws']);
      expect(next.reads, cancel ? 0 : 1);
      expect(archive.reads, 0);
      expect(find.text('打开第一段'), cancel ? findsNothing : findsOneWidget);
    });
  }

  testWidgets('a previous import result cannot open a same-id session on another connection', (tester) async {
    await begin(tester);
    await finishPick(tester);
    expect(find.text('打开第一段'), findsOneWidget);
    connection = connect(_Upload());
    container.invalidate(readListLiveConnectionProvider);
    await tester.pumpAndSettle();
    expect(find.text('打开第一段'), findsNothing);
    expect(container.read(currentSessionProvider), 'current');
  });

  testWidgets('an expired file picker path offers retry without starting an upload', (tester) async {
    await begin(tester);
    archive.size = null;
    await finishPick(tester);
    expect(first.workspaces, isEmpty);
    expect(find.text('导入失败，请重试'), findsOneWidget);
  });
}
