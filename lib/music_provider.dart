import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:pointycastle/api.dart';
import 'package:pointycastle/block/desede_engine.dart';

import 'music_data.dart';
import 'music_transfer.dart';

typedef ProviderJsonFetcher = Future<Map<String, dynamic>> Function(Uri uri);

/// Songs saved from YouTube Music or YouTube Videos before those sources were
/// removed. They play through their JioSaavn recording instead.
bool isRetiredYouTubeSong(Song song) =>
    song.providerId == 'ytmusic' || song.providerId == 'ytvideo';

/// A searchable music source whose final playback URL may be resolved lazily.
abstract class MusicProvider {
  String get id;
  String get displayName;

  Map<String, String> playbackHeaders(Song song);
  Future<List<Song>> loadFeatured({int limit = 20, int page = 1});
  Future<List<Song>> searchSongs(String query, {int limit = 20, int page = 1});
  Future<String> resolveStreamUrl(Song song);
  Future<List<Song>> loadRadio(String sourceId, {int limit = 25});
}

/// JioSaavn catalogue and song radio source.
///
/// Search results do not contain a directly playable URL. The service returns
/// an encrypted media address, so it is resolved only when playback/download
/// starts. No account credentials or API keys are stored by this class.
class JioSaavnProvider implements MusicProvider {
  int quality = 320;
  JioSaavnProvider({ProviderJsonFetcher? fetchJson})
    : _fetchJson = fetchJson ?? _httpGetJson;

  static const _api = 'https://www.jiosaavn.com/api.php';
  final ProviderJsonFetcher _fetchJson;

  @override
  String get id => 'jiosaavn';

  @override
  String get displayName => 'JioSaavn';

  @override
  Map<String, String> playbackHeaders(Song song) => const {};

  @override
  Future<List<Song>> loadFeatured({int limit = 20, int page = 1}) async {
    final data = await _fetchJson(_uri({'__call': 'webapi.getLaunchData'}));
    final items = data['new_trending'];
    if (items is! List) return const [];
    return items
        .whereType<Map>()
        .where((item) => _string(item['type']) == 'song')
        .map((item) => _songFrom(Map<String, dynamic>.from(item)))
        .whereType<Song>()
        .take(limit)
        .toList(growable: false);
  }

  @override
  Future<List<Song>> searchSongs(
    String query, {
    int limit = 20,
    int page = 1,
  }) async {
    final value = query.trim();
    if (value.isEmpty) return const [];
    final data = await _fetchJson(
      _uri({
        '__call': 'search.getResults',
        'q': value,
        'p': '$page',
        'n': '${limit.clamp(1, 50)}',
      }),
    );
    final raw = data['results'];
    if (raw is! List) return const [];

    return raw
        .whereType<Map>()
        .map((item) => _songFrom(Map<String, dynamic>.from(item)))
        .whereType<Song>()
        .take(limit)
        .toList(growable: false);
  }

  @override
  Future<String> resolveStreamUrl(Song song) async {
    if (song.providerId != id || song.sourceId.isEmpty) {
      throw const FormatException('This song does not belong to JioSaavn.');
    }
    final data = await _fetchJson(
      _uri({'__call': 'song.getDetails', 'pids': song.sourceId}),
    );
    Map<String, dynamic>? detail;
    final songs = data['songs'];
    if (songs is List && songs.isNotEmpty && songs.first is Map) {
      detail = Map<String, dynamic>.from(songs.first as Map);
    } else if (data[song.sourceId] is Map) {
      detail = Map<String, dynamic>.from(data[song.sourceId] as Map);
    }
    if (detail == null) throw const FormatException('Song was not found.');

    final more = _map(detail['more_info']);
    final encrypted = _string(
      more?['encrypted_media_url'] ?? detail['encrypted_media_url'],
    );
    if (encrypted.isEmpty) {
      throw const FormatException('No playable source is available.');
    }
    final decoded = decodeJioSaavnMediaUrl(encrypted);
    final hasHighQuality = _string(more?['320kbps']).toLowerCase() == 'true';
    return _withQuality(
      decoded,
      quality <= 96
          ? '96'
          : quality <= 160 || !hasHighQuality
          ? '160'
          : '320',
    );
  }

  @override
  Future<List<Song>> loadRadio(String sourceId, {int limit = 25}) async {
    if (sourceId.trim().isEmpty) return const [];
    final station = await _fetchJson(
      _uri({
        '__call': 'webradio.createEntityStation',
        'ctx': 'android',
        'entity_id': jsonEncode([sourceId]),
        'entity_type': 'queue',
      }),
    );
    final stationId = _string(station['stationid']);
    if (stationId.isEmpty) return const [];
    final data = await _fetchJson(
      _uri({
        '__call': 'webradio.getSong',
        'ctx': 'android',
        'stationid': stationId,
        'k': '${limit.clamp(1, 50)}',
        'next': '1',
      }),
    );
    final songs = <Song>[];
    final seen = <String>{sourceId};
    for (final value in [
      if (data['song'] is Map) data,
      ...data.values.whereType<Map>(),
    ]) {
      final raw = value['song'];
      if (raw is! Map) continue;
      final song = _songFrom(Map<String, dynamic>.from(raw));
      if (song != null && seen.add(song.sourceId)) songs.add(song);
    }
    return songs.take(limit).toList();
  }

  Song? _songFrom(Map<String, dynamic> item) {
    final sourceId = _string(item['id']);
    final title = decodeHtmlText(item['title'] ?? item['name']);
    if (sourceId.isEmpty || title.isEmpty) return null;
    final more = _map(item['more_info']);
    final artists = _map(more?['artistMap'] ?? more?['artist_map']);
    final primary = artists?['primary_artists'];
    final artistNames = <String>[];
    if (primary is List) {
      for (final value in primary.whereType<Map>()) {
        final name = decodeHtmlText(value['name']);
        if (name.isNotEmpty) artistNames.add(name);
      }
    }
    if (artistNames.isEmpty) {
      final fallback = decodeHtmlText(more?['music'] ?? item['subtitle']);
      if (fallback.isNotEmpty) artistNames.add(fallback);
    }
    final durationSeconds = int.tryParse(_string(more?['duration'])) ?? 0;
    return Song(
      id: 'provider:$id:$sourceId',
      title: title,
      kind: 'audio',
      url: '',
      categoryId: 'provider:$id',
      providerId: id,
      sourceId: sourceId,
      artist: artistNames.join(', '),
      album: decodeHtmlText(more?['album']),
      albumId: _string(more?['album_id']),
      artistId: primary is List && primary.isNotEmpty && primary.first is Map
          ? _string((primary.first as Map)['id'])
          : '',
      language: _string(more?['language'] ?? item['language']),
      artworkUrl: _highResolutionArtwork(_string(item['image'])),
      durationMs: durationSeconds * 1000,
    );
  }

  static Uri _uri(Map<String, String> operation) => Uri.parse(_api).replace(
    queryParameters: {
      '_format': 'json',
      '_marker': '0',
      'ctx': 'web6dot0',
      'api_version': '4',
      ...operation,
    },
  );

  static Future<Map<String, dynamic>> _httpGetJson(Uri uri) async {
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 20);
    try {
      final request = await client.getUrl(uri);
      request.headers
        ..set(HttpHeaders.acceptHeader, 'application/json')
        ..set(
          HttpHeaders.userAgentHeader,
          'Mozilla/5.0 (Linux; Android 13) AppleWebKit/537.36 Chrome/124 Mobile Safari/537.36',
        );
      final response = await request.close().timeout(
        const Duration(seconds: 30),
      );
      if (response.statusCode != HttpStatus.ok) {
        throw TransferHttpException(
          response.statusCode,
          message: 'JioSaavn returned HTTP ${response.statusCode}.',
          uri: uri,
        );
      }
      final body = await utf8.decoder.bind(response).join();
      final decoded = jsonDecode(body);
      if (decoded is! Map) {
        throw const FormatException('JioSaavn returned an invalid response.');
      }
      return Map<String, dynamic>.from(decoded);
    } finally {
      client.close(force: true);
    }
  }
}

/// Decodes the DES-ECB media address returned by JioSaavn.
String decodeJioSaavnMediaUrl(String encryptedUrl) {
  final encrypted = base64Decode(encryptedUrl.trim());
  if (encrypted.isEmpty || encrypted.length % 8 != 0) {
    throw const FormatException('Invalid encrypted media URL.');
  }

  // DES-EDE with K1=K2=K3 is mathematically equivalent to single DES. This
  // lets us use PointyCastle's maintained DESede primitive for the legacy URL
  // format without implementing cryptography in the app.
  final key = utf8.encode('38346591');
  final repeatedKey = Uint8List.fromList([...key, ...key, ...key]);
  final cipher = DESedeEngine()..init(false, KeyParameter(repeatedKey));
  final decrypted = Uint8List(encrypted.length);
  for (var offset = 0; offset < encrypted.length; offset += cipher.blockSize) {
    cipher.processBlock(encrypted, offset, decrypted, offset);
  }

  var length = decrypted.length;
  final padding = decrypted.last;
  if (padding > 0 && padding <= 8 && padding <= length) {
    final valid = decrypted
        .sublist(length - padding)
        .every((value) => value == padding);
    if (valid) length -= padding;
  }
  var url = utf8.decode(decrypted.sublist(0, length));
  url = url.replaceFirst(RegExp(r'\.mp4.*$'), '.mp4');
  url = url.replaceFirst(RegExp(r'\.m4a.*$'), '.m4a');
  return url.replaceFirst(RegExp(r'^http:'), 'https:');
}

String _withQuality(String url, String quality) =>
    url.replaceFirst(RegExp(r'_(?:96|160|320)\.'), '_$quality.');

String _highResolutionArtwork(String url) =>
    url.replaceFirst('50x50', '500x500').replaceFirst('150x150', '500x500');

Map<String, dynamic>? _map(Object? value) =>
    value is Map ? Map<String, dynamic>.from(value) : null;

String _string(Object? value) => value?.toString().trim() ?? '';

/// Decodes the small HTML entity subset used in JioSaavn metadata.
String decodeHtmlText(Object? value) {
  var text = _string(value);
  text = text.replaceAllMapped(RegExp(r'&#(x?[0-9a-fA-F]+);'), (match) {
    final raw = match.group(1)!;
    final radix = raw.startsWith('x') || raw.startsWith('X') ? 16 : 10;
    final digits = radix == 16 ? raw.substring(1) : raw;
    final code = int.tryParse(digits, radix: radix);
    return code == null ? match.group(0)! : String.fromCharCode(code);
  });
  const entities = {
    '&amp;': '&',
    '&quot;': '"',
    '&#39;': "'",
    '&apos;': "'",
    '&lt;': '<',
    '&gt;': '>',
    '&nbsp;': ' ',
  };
  for (final entry in entities.entries) {
    text = text.replaceAll(entry.key, entry.value);
  }
  return text.trim();
}
