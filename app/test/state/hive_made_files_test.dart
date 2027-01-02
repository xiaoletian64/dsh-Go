// A made file on its way from the Host to the preview: windows, the cache, what a page may
// ask for, older Hosts, and what still runs once the page is closed.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dsh_app/state/artifact_files.dart';
import 'package:dsh_app/state/artifacts.dart';
import 'package:dsh_app/state/hive_made_files.dart';
import 'package:dsh_app/ui/chat/preview/page_server.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/painting.dart' show FileImage;
import 'package:flutter_test/flutter_test.dart';

const _window = 512 * 1024;

/// A Host with the files of one room, as `room-made-read` answers for them.
class _Watch extends HiveWatch {
  _Watch() : super(AgentChannel(() => throw const DshClosedException('a test')));

  /// By path, or `path>asset`.
  final hostFiles = <String, ({List<int> bytes, int version})>{};
  final asked = <({String path, String? asset, int offset, int length})>[];
  bool old = false;
  bool offline = false;
  bool changed = false;
  Completer<void>? gate;

  /// Runs before the read with this number (from 1) is answered.
  final before = <int, void Function()>{};

  void put(String path, List<int> bytes, {int version = 1}) => hostFiles[path] = (bytes: bytes, version: version);

  int get downloads => asked.where((each) => each.offset == 0 && each.length > 0).length;

  @override
  Future<HiveMadeWindow?> readMade(
    String room,
    String task,
    String path, {
    String? asset,
    int offset = 0,
    required int length,
  }) async {
    if (old) return null;
    asked.add((path: path, asset: asset, offset: offset, length: length));
    before.remove(asked.length)?.call();
    // As the Host had it when asked, also when the answer is held back.
    final file = hostFiles[asset == null ? path : '$path>$asset'];
    await gate?.future;
    if (offline) throw const DshTransportException('offline');
    if (file == null) throw const DshRemoteException('agent-backends/not-found', 'this file is not on this host');
    final size = file.bytes.length, from = offset.clamp(0, size), to = (offset + length).clamp(from, size);
    return (
      data: Uint8List.fromList(file.bytes.sublist(from, to)),
      offset: offset,
      size: size,
      mtimeMs: file.version,
      version: '$size-${file.version}',
      changed: changed && asset == null,
    );
  }

  @override
  Future<HiveMadePreview> roomMadePreview(String room, String task, String path) async {
    final file = hostFiles[path];
    if (file == null) throw const DshRemoteException('agent-backends/not-found', 'this file is not on this host');
    final size = file.bytes.length;
    return (
      bytes: size > 2 << 20 ? null : Uint8List.fromList(file.bytes),
      size: size,
      mtimeMs: file.version,
      changed: changed,
    );
  }
}

class _Channel extends FilesChannel {
  final saved = <(String, List<int>)>[];

  @override
  Future<String> saveToDownloads(String hostPath, {required String name, required String mime}) async {
    saved.add((name, await File(hostPath).readAsBytes()));
    return 'Download/DSH-Go/$name';
  }
}

RoomTask _task(List<String> made) {
  final records = [
    {
      'id': '1.pc.1',
      'at': [1, 'pc'],
      'time': 1,
      'by': 'codex',
      'add': {'id': 't1', 'title': '写调研'},
    },
    {
      'id': '2.pc.2',
      'at': [2, 'pc'],
      'time': 2,
      'by': 'codex',
      'task': 't1',
      'on': '1.pc.1',
      'change': {
        'state': 'done',
        'who': 'codex',
        'made': [
          for (final path in made) {'path': path, 'size': 3, 'host': 'pc'},
        ],
      },
    },
  ];
  final log = RoomLog();
  for (final record in records) {
    log.know(RoomRecord.fromJson(record, host: () => 'pc')!);
  }
  return log.view().tasks['t1']!;
}

Matcher _code(String code) => throwsA(isA<ArtifactError>().having((e) => e.code, 'code', code));

void main() {
  late _Watch watch;
  late _Channel channel;
  late Directory root;
  final origins = <HiveMadeOrigin>[];

  setUp(() async {
    watch = _Watch();
    channel = _Channel();
    root = await Directory.systemTemp.createTemp('hive-made-');
  });
  tearDown(() async {
    for (final origin in origins) {
      origin.close();
    }
    origins.clear();
    await root.delete(recursive: true);
  });

  HiveMadeOrigin open(List<String> made, {int at = 0}) {
    final task = _task(made);
    final origin = HiveMadeOrigin(
      watch: watch,
      host: 'pc',
      room: 'r1',
      task: task,
      made: task.made[at],
      channel: channel,
      cacheRoot: () async => root,
      operatingSystem: 'android',
    );
    origins.add(origin);
    return origin;
  }

  Future<File> fetch(HiveMadeOrigin origin, [String? path, int maxBytes = maxRemoteArtifactBytes]) =>
      origin.files.materialize(
        origin.sessionId,
        path == null ? origin.artifact : Artifact(path: path, origin: ArtifactOrigin.linked, turn: 0),
        maxBytes: maxBytes,
      );

  Future<List<int>> bytes(Future<File> file) async => (await file).readAsBytes();

  List<String> leftovers() => [
    for (final each in root.listSync(recursive: true))
      if (each.path.contains('.part-')) each.path,
  ];

  test('what the preview is shown: an absolute path, the task, the listed size', () {
    final origin = open(['out/a.md']);
    expect(origin.artifact.path, '/out/a.md');
    expect((origin.artifact.description, origin.artifact.bytes, origin.artifact.turn), ('写调研', 3, 0));
    expect((origin.files.canFetch, origin.files.canConvertOffice, origin.files.isLocal), (true, false, false));
    expect(origin.files.canReveal(origin.artifact), isFalse);
    expect(open(['/x/b.md']).artifact.path, '/x/b.md');
    expect(open([r'C:\w\b.md']).artifact.path, r'C:\w\b.md');
  });

  test('windows are put together, with no describing read first; the cache then costs one', () async {
    final content = List.generate(_window * 2 + 7, (i) => i % 251);
    watch.put('a.bin', content);
    final origin = open(['a.bin']);
    final progress = <double?>[];
    final file = await origin.files.materialize(origin.sessionId, origin.artifact, onProgress: progress.add);
    expect(await file.readAsBytes(), content);
    expect(
      [for (final each in watch.asked) (each.offset, each.length)],
      [(0, _window), (_window, _window), (_window * 2, _window)],
    );
    expect(progress.last, 1);
    expect(baseName(file.path), 'a.bin');
    expect(leftovers(), isEmpty);

    watch.asked.clear();
    expect((await fetch(origin)).path, file.path);
    // Another visit finds it too.
    expect((await fetch(open(['a.bin']))).path, file.path);
    expect([for (final each in watch.asked) each.length], [0, 0]);
  });

  test('a file that changes on the way is read again from the top, once', () async {
    final first = List.filled(_window + 1, 1), next = List.filled(_window + 1, 2);
    watch
      ..put('a.bin', first)
      ..before[2] = () => watch.put('a.bin', next, version: 2);
    expect(await bytes(fetch(open(['a.bin']))), next);
    expect(watch.asked.length, 4);

    watch.asked.clear();
    watch.before[2] = () => watch.put('b.bin', next, version: 2);
    watch.before[4] = () => watch.put('b.bin', first, version: 3);
    watch.put('b.bin', first);
    await expectLater(fetch(open(['b.bin'])), _code('workspace-file/changed'));
    expect(leftovers(), isEmpty);
  });

  test('over the limit is refused after one window, cached or not', () async {
    watch.put('a.bin', List.filled(_window * 3, 1));
    final origin = open(['a.bin']);
    await expectLater(fetch(origin, null, _window), _code('workspace-file/too-large'));
    expect(watch.asked.length, 1);
    await fetch(origin);
    await expectLater(fetch(origin, null, _window), _code('workspace-file/too-large'));
  });

  test('asked for twice at once, it is fetched once; the limits stay their own', () async {
    watch
      ..put('a.bin', List.filled(100, 1))
      ..gate = Completer();
    final origin = open(['a.bin']);
    final small = expectLater(fetch(origin, null, 10), _code('workspace-file/too-large'));
    final large = fetch(origin, null, 1000);
    watch.gate!.complete();
    await small;
    expect(await (await large).length(), 100);
    expect(watch.downloads, 1);
  });

  test('a new version has a path of its own; the one before stays, older ones go', () async {
    final origin = open(['a.txt']);
    final files = <File>[];
    for (var version = 1; version <= 3; version++) {
      watch.put('a.txt', utf8.encode('v$version'), version: version);
      files.add(await fetch(origin));
      // Directory times are what orders the versions.
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect({for (final file in files) file.path}, hasLength(3));
    expect([for (final file in files) file.existsSync()], [false, true, true]);
    expect(await files[1].readAsString(), 'v2');
    // Going back to a version that was dropped fetches it again.
    watch.put('a.txt', utf8.encode('v1'));
    expect(await (await fetch(origin)).readAsString(), 'v1');
  });

  test('a page reads its folder, another listed file as listed, and nothing else', () async {
    watch
      ..put('site/index.html', utf8.encode('page'))
      ..put('site/index.html>css/a b.css', utf8.encode('css'))
      ..put('site/data.json', utf8.encode('listed'))
      ..put('notes.md', utf8.encode('notes'));
    final origin = open(['site/index.html', 'site/data.json', 'notes.md']);
    expect(await bytes(fetch(origin)), utf8.encode('page'));
    expect(await bytes(fetch(origin, '/site/css/a b.css')), utf8.encode('css'));
    expect(await bytes(fetch(origin, '/site/data.json')), utf8.encode('listed'));
    expect(await bytes(fetch(origin, '/notes.md')), utf8.encode('notes'));
    expect(
      [for (final each in watch.asked) (each.path, each.asset)],
      [('site/index.html', null), ('site/index.html', 'css/a b.css'), ('site/data.json', null), ('notes.md', null)],
    );
    watch.asked.clear();
    for (final path in ['/other/a.css', '/etc/passwd', '/siteX/a.css']) {
      await expectLater(fetch(origin, path), _code('workspace-file/not-found'), reason: path);
    }
    // Only a page has files around it.
    await expectLater(fetch(open(['notes.md']), '/a.css'), _code('workspace-file/not-found'));
    expect(watch.asked, isEmpty);
    await expectLater(fetch(origin, '/site/missing.css'), _code('workspace-file/not-found'));
  });

  test('a page on a Windows computer: its address, what it asks for, its listed neighbour', () async {
    const page = r'C:\work\site\index.html';
    watch
      ..put(page, utf8.encode('page'))
      ..put('$page>css/a.css', utf8.encode('css'))
      ..put(r'C:\work\site\data.json', utf8.encode('listed'));
    final origin = open([page, r'C:\work\site\data.json']);
    // As the web preview wires it.
    final server = await PageServer.start((path) => fetch(origin, path), siteRoot: r'C:\work\site');
    addTearDown(server.close);
    final client = HttpClient();
    addTearDown(client.close);
    Future<String> get(Uri url, [String? referer]) async {
      final request = await client.getUrl(url);
      if (referer != null) request.headers.set(HttpHeaders.refererHeader, referer);
      final response = await request.close();
      expect(response.statusCode, 200, reason: '$url');
      return utf8.decodeStream(response);
    }

    final url = server.urlOf(origin.artifact.path);
    expect(await get(url), 'page');
    expect(await get(url.resolve('css/a.css')), 'css');
    expect(await get(url.resolve('/css/a.css'), url.toString()), 'css');
    expect(await get(url.resolve('data.json')), 'listed');
    expect(watch.asked.where((each) => each.asset != null).map((each) => each.asset).toSet(), {'css/a.css'});
    expect((await origin.source.stat(page)).absolutePath, page);
  });

  test('an older Host: whole files up to 2 MiB, nothing next to a page', () async {
    watch
      ..old = true
      ..put('index.html', utf8.encode('page'))
      ..put('index.html>a.css', utf8.encode('css'));
    final origin = open(['index.html']);
    final file = await fetch(origin);
    expect(await file.readAsString(), 'page');
    expect((await fetch(origin)).path, file.path);
    await expectLater(fetch(origin, '/a.css'), _code('workspace-file/not-found'));
    expect((await origin.source.readWindow('/index.html', offset: 1, length: 2)).data, utf8.encode('ag'));

    // Same size and time, other content: the bytes tell.
    watch.put('index.html', utf8.encode('PAGE'));
    expect(await (await fetch(origin)).readAsString(), 'PAGE');

    watch.put('big.bin', Uint8List((2 << 20) + 1));
    final big = open(['big.bin']);
    expect((await big.source.stat('/big.bin')).bytes, (2 << 20) + 1);
    await expectLater(fetch(big), _code('workspace-file/too-large'));
  });

  group('text', () {
    Future<DshWorkspaceText> read(List<int> content, {int offset = 1, int limit = 500}) {
      watch.put('a.txt', content, version: content.hashCode);
      return open(['a.txt']).source.read('/a.txt', offset: offset, limit: limit);
    }

    test('pages of lines, as the Host cuts them', () async {
      final content = utf8.encode('one\r\ntwo\n\nfour');
      var page = await read(content, limit: 2);
      expect((page.text, page.lines, page.eof), ('one\r\ntwo', 2, false));
      page = await read(content, offset: 3, limit: 2);
      expect((page.text, page.lines, page.eof, page.offset), ('\nfour', 2, true, 3));
      page = await read(content, offset: 9);
      expect((page.text, page.lines, page.eof), ('', 0, true));
      // A closing newline ends the last line; it does not start another.
      page = await read(utf8.encode('one\ntwo\n'), limit: 2);
      expect((page.text, page.lines, page.eof), ('one\ntwo', 2, true));
      page = await read(const []);
      expect((page.text, page.lines, page.eof, page.bytes), ('', 0, true, 0));
    });

    test('a character across two windows stays whole; later pages need no download', () async {
      final text = '${'a' * (_window - 1)}\u6587\n${List.generate(9, (i) => 'line $i').join('\n')}';
      watch.put('a.txt', utf8.encode(text));
      final source = open(['a.txt']).source;
      final first = await source.read('/a.txt', limit: 1);
      expect(first.text.endsWith('a\u6587'), isTrue);
      final rest = await source.read('/a.txt', offset: 2);
      expect((rest.lines, rest.eof, rest.version), (9, true, first.version));
      expect(watch.downloads, 1);
    });

    test('not text, too large, one endless line', () async {
      await expectLater(read([65, 0, 66]), _code('workspace-file/not-text'));
      await expectLater(read(Uint8List((8 << 20) + 1)), _code('workspace-file/too-large'));
      await expectLater(read(List.filled((2 << 20) + 1, 65)), _code('workspace-file/too-large'));
    });
  });

  test('a byte window is filled across the Host\u2019s own, and says when the file ends', () async {
    final content = List.generate(_window * 3, (i) => i % 253);
    watch.put('a.zip', content);
    final source = open(['a.zip']).source;
    final part = await source.readWindow('/a.zip', offset: 5, length: _window + 10);
    expect(part.data, content.sublist(5, _window + 15));
    expect((part.eof, part.bytes, part.offset), (false, content.length, 5));
    final tail = await source.readWindow('/a.zip', offset: content.length - 4, length: 2 << 20);
    expect((tail.data.length, tail.eof), (4, true));
  });

  group('refresh', () {
    late HiveMadeOrigin origin;
    late List<DshWorkspaceWatchFrame> frames;

    Future<void> follow(List<String> made) async {
      origin = open(made);
      frames = [];
      final following = origin.source.watch(origin.artifact.path).listen(frames.add);
      addTearDown(following.cancel);
      await pumpEventQueue();
      expect(frames.single, isA<DshWorkspaceWatchReady>());
      frames.clear();
    }

    Future<void> refresh() async {
      await origin.refresh();
      await pumpEventQueue();
    }

    test('unchanged says nothing; changed and gone are told', () async {
      watch.put('a.txt', [1, 2, 3]);
      await follow(['a.txt']);
      expect((origin.size.value, origin.state.value), (null, (changed: false, mtimeMs: null)));
      await fetch(origin);
      expect((origin.size.value, origin.state.value), (3, (changed: false, mtimeMs: 1)));
      await refresh();
      expect(frames, isEmpty);

      watch
        ..put('a.txt', [1, 2, 3, 4], version: 2)
        ..changed = true;
      await refresh();
      expect((frames.single as DshWorkspaceWatchChange).absent, isFalse);
      expect((origin.size.value, origin.state.value), (4, (changed: true, mtimeMs: 2)));
      await refresh();
      expect(frames, hasLength(1));

      watch.hostFiles.clear();
      await refresh();
      expect((frames.last as DshWorkspaceWatchChange).absent, isTrue);
      expect(origin.size.value, isNull);
      await refresh();
      expect(frames, hasLength(2));
      watch.put('a.txt', [1], version: 3);
      await refresh();
      expect((frames.last as DshWorkspaceWatchChange).absent, isFalse);
      expect(frames, hasLength(3));
    });

    test('a failed read is tried again, also when the file is the same; out of reach throws', () async {
      watch
        ..put('a.txt', [1])
        ..offline = true;
      await follow(['a.txt']);
      await expectLater(fetch(origin), throwsA(isA<DshTransportException>()));
      await expectLater(origin.refresh(), throwsA(isA<DshTransportException>()));
      expect(frames, isEmpty);
      watch.offline = false;
      await refresh();
      expect(frames, hasLength(1));
      await fetch(origin);
      watch.offline = true;
      await expectLater(fetch(origin), throwsA(isA<DshTransportException>()));
      watch.offline = false;
      await refresh();
      expect(frames, hasLength(2));
    });

    test('a page changes with its styles, not for what was never there', () async {
      watch
        ..put('index.html', [1])
        ..put('index.html>a.css', [1]);
      await follow(['index.html']);
      await fetch(origin);
      await fetch(origin, '/a.css');
      await expectLater(fetch(origin, '/favicon.ico'), _code('workspace-file/not-found'));
      await refresh();
      expect(frames, isEmpty);
      watch.put('index.html>a.css', [2], version: 2);
      await refresh();
      expect((frames.single as DshWorkspaceWatchChange).absent, isFalse);
      await fetch(origin);
      await fetch(origin, '/a.css');
      await refresh();
      expect(frames, hasLength(1));
    });
  });

  test('a change found while the older version is on its way is not answered with it', () async {
    watch.put('a.md', utf8.encode('one'));
    final origin = open(['a.md']);
    final gate = watch.gate = Completer<void>();
    final older = origin.files.materialize('s', origin.artifact);
    await pumpEventQueue();
    watch.gate = null;
    final newer = <File>[];
    for (final (i, text) in ['two', 'three'].indexed) {
      watch.put('a.md', utf8.encode(text), version: i + 2);
      await origin.refresh();
      newer.add(await origin.files.materialize('s', origin.artifact));
      expect(await newer.last.readAsString(), text);
    }
    gate.complete();
    expect(await (await older).readAsString(), 'one', reason: 'whoever waited for it still gets it');
    for (final file in newer) {
      expect(await file.exists(), isTrue, reason: 'an overtaken download clears nothing');
    }
  });

  test('a check under way asks for no more once the page is closed', () async {
    final page = utf8.encode('<p>');
    watch.put('site/index.html', page);
    for (var i = 0; i < 13; i++) {
      watch.put('site/index.html>$i.css', utf8.encode('$i'));
    }
    final origin = open(['site/index.html']);
    await origin.source.stat('/site/index.html');
    for (var i = 0; i < 13; i++) {
      await origin.source.stat('/site/$i.css');
    }
    watch.asked.clear();
    final gate = watch.gate = Completer<void>();
    final check = origin.refresh();
    await pumpEventQueue();
    watch.gate = Completer<void>();
    gate.complete();
    await pumpEventQueue();
    expect(watch.asked, hasLength(7), reason: 'the page and a first handful');
    origin.close();
    watch.gate!.complete();
    await check;
    expect(watch.asked, hasLength(7));
  });

  test('closing ends the preview\u2019s reads; a save under way finishes, also one it had joined', () async {
    final content = List.filled(_window * 2, 7);
    for (final name in ['a.bin', 'b.bin']) {
      watch.put(name, content);
    }
    final read = open(['a.bin']);
    watch.gate = Completer();
    final reading = expectLater(fetch(read), throwsA(isA<DshClosedException>()));
    await pumpEventQueue();
    read.close();
    watch.gate!.complete();
    await reading;
    expect(watch.asked, hasLength(1));
    expect(leftovers(), isEmpty);

    final saved = open(['b.bin']);
    watch.gate = Completer();
    final joined = fetch(saved);
    final saving = saved.files.saveToDownloads(saved.sessionId, saved.artifact);
    await pumpEventQueue();
    saved.close();
    watch.gate!.complete();
    expect(await saving, 'Download/DSH-Go/b.bin');
    await joined;
    expect(channel.saved.single.$1, 'b.bin');
    expect(channel.saved.single.$2, content);
    // One the person starts from a menu that outlives the page works too.
    await saved.files.saveToDownloads(saved.sessionId, saved.artifact);
    expect(channel.saved, hasLength(2));
  });

  test('a picture for the share card; drawings and other files have none', () async {
    watch
      ..put('a.png', [1, 2])
      ..put('a.svg', [1])
      ..put('a.pdf', [1]);
    final picture = open(['a.png']);
    expect(await picture.files.thumbnail(picture.sessionId, picture.artifact.path), isA<FileImage>());
    for (final name in ['a.svg', 'a.pdf']) {
      final other = open([name]);
      expect(await other.files.thumbnail(other.sessionId, other.artifact.path), isNull);
    }
  });
}
