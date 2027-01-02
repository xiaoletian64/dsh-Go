import 'dart:io';

import 'package:dsh_app/state/hive_room_cache.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late Directory root;
  late HiveRoomFileCache cache;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('hive-room-');
    cache = HiveRoomFileCache(() => 'owner', directory: () async => root);
  });
  tearDown(() => root.delete(recursive: true));

  test('#4533 last-room writes are serialized and a stale delete cannot clear another owner', () async {
    expect(await cache.read('owner/h'), isNull);
    final previous = cache.write('owner/h', {'room': 'gone'});
    final latest = cache.write('new/h', {'room': 'kept'});
    final drop = cache.write('owner/h', null);
    expect(await cache.read('new/h'), {'room': 'kept'});
    await Future.wait([previous, latest, drop]);
    expect(await cache.read('owner/h'), isNull);
    expect(await cache.read('new/other-node'), isNull);
    final file = (await root.list().toList()).single as File;
    expect(await file.readAsString(), isNot(contains('gone')));
    expect(file.path, isNot(endsWith('.part')));
    await cache.write('new/h', null);
    expect(await root.list().toList(), isEmpty);
  });

  test('#4533 failed replacement or clearing after a crash leaves no plaintext part', () async {
    final path = '${root.path}/hive-last-room.json';
    final part = File('$path.part');
    await Directory(path).create(); // Force rename to fail after the body was written.
    await cache.write('owner/h', {'room': 'private'});
    expect(await part.exists(), isFalse);

    await Directory(path).delete();
    await part.writeAsString('interrupted');
    await cache.write('owner/h', null);
    expect(await root.list().toList(), isEmpty);
    await cache.write('owner/h', {'room': 'again'});
    expect(await cache.read('owner/h'), {'room': 'again'});
  });

  test('#4533 corrupt or missing cache is a cold start, next write replaces it', () async {
    await cache.write('owner/h', {'room': 'before'});
    final file = (await root.list().toList()).single as File;
    await file.writeAsString('{"source":"owner/h",');
    expect(await cache.read('owner/h'), isNull);
    await cache.write('owner/h', {'room': 'after'});
    expect(await cache.read('owner/h'), {'room': 'after'});
    final unavailable = HiveRoomFileCache(() => null, directory: () async => throw const FileSystemException());
    await unavailable.write('k', {'room': 'ignored'});
    expect(await unavailable.read('k'), isNull);
    expect(unavailable.identity, isNull);
  });
}
