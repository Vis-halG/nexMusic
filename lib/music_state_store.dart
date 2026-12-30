import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as path;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite/sqflite.dart';
import 'music_state_database_stub.dart'
    if (dart.library.io) 'music_state_database_native.dart'
    as ffi;

/// Keeps durable library and transfer records in SQLite. UI preferences stay
/// in SharedPreferences, as do records on web and in lightweight unit tests.
class MusicStateStore {
  MusicStateStore(this.preferences);

  final SharedPreferences preferences;
  Database? _database;
  bool get hasDatabase => _database != null;
  final Map<String, Object?> _records = {};

  static bool _isRecord(String key) {
    final name = key.startsWith('user:')
        ? key.split(':').skip(2).join(':')
        : key;
    return name.startsWith('offlineSongs') ||
        name.startsWith('lyrics:') ||
        const {
          'personal_music_v1',
          'media_library_v1',
          'likedSongIds',
          'recentSongIds',
          'recent_stream_history',
          'playback_queue_v1',
          'community_pending_v1',
          'community_seeded_v1',
          'offlineMedia',
          'upload_queue_v1',
          'liked_uploads_v1',
          'cloud_cleanup_v1',
          'download_records_v1',
          'musicLegacyOwner',
        }.contains(name);
  }

  static Future<MusicStateStore> open(SharedPreferences preferences) async {
    final store = MusicStateStore(preferences);
    if (kIsWeb) return store;
    final directory = await getApplicationSupportDirectory();
    final desktop =
        defaultTargetPlatform == TargetPlatform.windows ||
        defaultTargetPlatform == TargetPlatform.linux;
    final factory = desktop ? ffi.desktopDatabaseFactory() : databaseFactory;
    final database = await factory.openDatabase(
      path.join(directory.path, 'music_state.sqlite'),
      options: OpenDatabaseOptions(
        version: 1,
        onCreate: (db, _) => db.execute(
          'CREATE TABLE records (key TEXT PRIMARY KEY, value TEXT NOT NULL)',
        ),
      ),
    );
    try {
      await database.transaction((txn) async {
        if ((await txn.query(
          'records',
          where: 'key = ?',
          whereArgs: ['migration:v1'],
        )).isEmpty) {
          for (final key in preferences.getKeys().where(_isRecord)) {
            await txn.insert('records', {
              'key': key,
              'value': jsonEncode(preferences.get(key)),
            }, conflictAlgorithm: ConflictAlgorithm.ignore);
          }
          await txn.insert('records', {'key': 'migration:v1', 'value': 'true'});
        }
      });
      for (final row in await database.query('records')) {
        store._records[row['key'] as String] = jsonDecode(
          row['value'] as String,
        );
      }
      store._database = database;
      return store;
    } catch (_) {
      await database.close();
      rethrow;
    }
  }

  bool _usesDatabase(String key) => _database != null && _isRecord(key);
  String? getString(String key) => _usesDatabase(key)
      ? _records[key] as String?
      : preferences.getString(key);
  List<String>? getStringList(String key) => _usesDatabase(key)
      ? (_records[key] as List?)?.cast<String>().toList()
      : preferences.getStringList(key);

  Future<bool> setString(String key, String value) => _usesDatabase(key)
      ? _write(key, value)
      : preferences.setString(key, value);
  Future<bool> setStringList(String key, List<String> value) =>
      _usesDatabase(key)
      ? _write(key, List<String>.of(value))
      : preferences.setStringList(key, value);

  Future<bool> _write(String key, Object value) async {
    _records[key] = value;
    await _database!.insert('records', {
      'key': key,
      'value': jsonEncode(value),
    }, conflictAlgorithm: ConflictAlgorithm.replace);
    return true;
  }

  Future<bool> remove(String key) async {
    if (!_usesDatabase(key)) return preferences.remove(key);
    await _database!.delete('records', where: 'key = ?', whereArgs: [key]);
    _records.remove(key);
    return true;
  }

  bool otherDownloadReferences(String storageKey, String location) {
    final keys = _database == null ? preferences.getKeys() : _records.keys;
    for (final key in keys) {
      if (!key.endsWith('offlineSongs') || key == storageKey) continue;
      try {
        final paths = jsonDecode(getString(key) ?? '{}') as Map;
        if (paths.values.contains(location)) return true;
      } catch (_) {}
    }
    return false;
  }
}
