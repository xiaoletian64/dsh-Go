// Results of a task for the preview's tests and pictures: files in memory behind a
// [HiveMadeOrigin], and a room whose task made them.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dsh_app/state/artifact_files.dart';
import 'package:dsh_app/state/artifacts.dart';
import 'package:dsh_app/state/hive_made_files.dart';
import 'package:dsh_app/state/hive_state.dart';
import 'package:dsh_app/state/workspace_state.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/misc.dart' show Override;

import '../../files/support/memory_workspace.dart';
import '../hive_sample.dart';

/// The room 登录重做 with its first task having made [files] (`here: false`: on another device).
({HiveRoom room, RoomTask task}) madeRoom(List<({String path, int size, bool here})> files, {String? title}) {
  final source = hiveSample()[1];
  final log = source.view.rooms['r1']!;
  final view = log.view(), task = view.tasks['t1']!;
  final shown = _Made(task, files, title);
  view.tasks['t1'] = shown;
  return (room: HiveRoom(id: 'r1', source: source, log: log, view: view, cells: const {}), task: shown);
}

class _Made implements RoomTask {
  _Made(this._task, this.made, String? title) : title = title ?? _task.title;

  final RoomTask _task;
  @override
  final List<RoomMade> made;
  @override
  String title;

  @override
  String get id => _task.id;
  @override
  RoomTaskState get state => RoomTaskState.done;
  @override
  int get time => _task.time;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// What one Host holds, whoever asks: [contents] by the path the task listed.
class MadeHost {
  MadeHost(Map<String, Object> contents, {this.folder}) {
    for (final MapEntry(:key, :value) in contents.entries) {
      put(key, value);
    }
  }

  /// Where [MadeFiles.materialize] puts real files; null: the test needs none.
  final Directory? folder;
  final workspace = MadeWorkspace();
  final opened = <FakeMadeOrigin>[];

  void put(String path, Object content) {
    workspace.write(path, content);
    if (folder case final folder?) {
      final file = File('${folder.path}/$path')..parent.createSync(recursive: true);
      file.writeAsBytesSync(content is Uint8List ? content : utf8.encode('$content'));
    }
  }

  late final Override override = hiveMadeOpenerProvider.overrideWithValue(({
    required watch,
    required host,
    required room,
    required task,
    required made,
  }) {
    final origin = FakeMadeOrigin(this, watch: watch, host: host, room: room, task: task, made: made);
    opened.add(origin);
    return origin;
  });
}

class MadeWorkspace extends MemoryWorkspace {
  MadeWorkspace() : super(root: '');

  /// Reads wait for it.
  Completer<void>? hold;

  @override
  Future<DshWorkspaceText> read(String path, {int offset = 1, int limit = 500}) async {
    await hold?.future;
    return super.read(path, offset: offset, limit: limit);
  }
}

class FakeMadeOrigin implements HiveMadeOrigin {
  FakeMadeOrigin(
    this._host, {
    required this.watch,
    required this.host,
    required this.room,
    required this.task,
    required this.made,
  });

  final MadeHost _host;
  @override
  final HiveWatch watch;
  @override
  final String host;
  @override
  final String room;
  @override
  final RoomTask task;
  @override
  final RoomMade made;

  int refreshes = 0, closes = 0;

  /// What [refresh] does; null: finds nothing new.
  FutureOr<void> Function()? onRefresh;

  @override
  String get sessionId => 'hive-made:$host/$room/${task.id}/${made.path}';

  @override
  Artifact get artifact => Artifact(
    path: made.path.startsWith('/') ? made.path : '/${made.path}',
    origin: ArtifactOrigin.linked,
    turn: 0,
    description: task.title,
    bytes: made.size,
  );

  @override
  RoomMade? listedAt(String path) =>
      path == artifact.path ? null : task.made.where((each) => '/${each.path}' == path).firstOrNull;

  @override
  late final MadeFiles files = MadeFiles(_host);
  @override
  WorkspaceSource get source => _host.workspace;

  @override
  final ValueNotifier<({bool changed, int? mtimeMs})> state = ValueNotifier((changed: false, mtimeMs: null));
  @override
  final ValueNotifier<int?> size = ValueNotifier(null);

  @override
  Future<void> refresh() async {
    refreshes++;
    await onRefresh?.call();
  }

  @override
  void close() => closes++;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// Records what is asked of it. Files are read from [MadeHost.folder].
class MadeFiles extends ArtifactFiles {
  MadeFiles(this._host) : super(connection: null, channel: const FilesChannel());

  final MadeHost _host;

  /// `materialize /out/a.html`, `save …`, `share …`, `open …`.
  final calls = <String>[];

  @override
  bool get canFetch => true;

  @override
  Future<File> materialize(
    String sessionId,
    Artifact artifact, {
    void Function(double? progress)? onProgress,
    int maxBytes = maxRemoteArtifactBytes,
    bool asked = false,
  }) async {
    calls.add('materialize ${artifact.path}');
    final folder = _host.folder;
    if (folder == null) throw const ArtifactError('workspace-file/not-found');
    final file = File('${folder.path}${artifact.path}');
    if (!file.existsSync()) throw const ArtifactError('workspace-file/not-found');
    return file;
  }

  @override
  Future<void> open(
    String sessionId,
    Artifact artifact, {
    bool chooser = false,
    void Function(double?)? onProgress,
  }) async => calls.add('open ${artifact.path}');

  @override
  Future<void> share(String sessionId, Artifact artifact, {void Function(double?)? onProgress}) async =>
      calls.add('share ${artifact.path}');

  @override
  Future<String> saveToDownloads(String sessionId, Artifact artifact, {void Function(double?)? onProgress}) async {
    calls.add('save ${artifact.path}');
    return 'Download/${artifact.name}';
  }

  @override
  Future<Never> thumbnail(String sessionId, String path, {int? turn}) async => throw const ArtifactError('missing');
}
