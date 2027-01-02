import 'dart:convert';
import 'dart:io';

import 'package:dsh_client/dsh_client.dart';
import 'package:path_provider/path_provider.dart';

/// A single disposable snapshot, shared across watches. Replace the file in
/// place so a crash cannot pair yesterday's records with today's cursor.
class HiveRoomFileCache implements HiveRoomCache {
  HiveRoomFileCache(this._identity, {Future<Directory> Function()? directory})
    : _directory = directory ?? getApplicationCacheDirectory;

  final String? Function() _identity;
  final Future<Directory> Function() _directory;
  static Future<void> _tail = Future.value();

  @override
  String? get identity => _identity();

  Future<File> _file() async => File('${(await _directory()).path}/hive-last-room.json');

  Future<Map<String, Object?>?> _read(File file, String key) async {
    if (!await file.exists()) return null;
    final value = jsonDecode(await file.readAsString());
    if (value case {'source': final String source, 'snapshot': final Map<String, Object?> room} when source == key) {
      return room;
    }
    return null;
  }

  @override
  Future<Map<String, Object?>?> read(String key) async {
    await _tail;
    try {
      return await _read(await _file(), key);
    } on Exception {
      // A reclaimed cache or an unavailable platform directory is a cold open.
      return null;
    }
  }

  @override
  Future<void> write(String key, Map<String, Object?>? snapshot) => _tail = _tail.then((_) async {
    try {
      final file = await _file();
      final part = File('${file.path}.part');
      if (snapshot == null) {
        // This serialized writer never restores an interrupted replacement.
        if (await part.exists()) await part.delete();
        if (await _read(file, key) != null) await file.delete();
        return;
      }
      await file.parent.create(recursive: true);
      try {
        await part.writeAsString(jsonEncode({'source': key, 'snapshot': snapshot}), flush: true);
        await part.rename(file.path);
      } on FileSystemException {
        await part.delete();
      }
    } on Exception {
      // A cache miss must not take down the live feed.
    }
  });
}
