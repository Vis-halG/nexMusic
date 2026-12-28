import 'package:flutter_test/flutter_test.dart';
import 'package:nex_music/music_data.dart';
import 'package:nex_music/music_discovery.dart';
import 'package:nex_music/music_provider.dart';

Song track(
  String provider,
  String id, {
  String? title,
  String kind = 'audio',
}) => Song(
  id: '$provider:$id',
  providerId: provider,
  sourceId: id,
  title: title ?? id,
  artist: 'Artist',
  kind: kind,
  url: '',
);

class FakeMusicProvider implements MusicProvider {
  FakeMusicProvider(this.id, this.songs, {this.fail = false});
  @override
  final String id;
  final List<Song> songs;
  bool fail;
  int calls = 0;
  String? radioSeed;
  @override
  String get displayName => id;
  @override
  Future<List<Song>> loadFeatured({int limit = 20, int page = 1}) async {
    calls++;
    if (fail) throw StateError('offline');
    return songs.take(limit).toList();
  }

  @override
  Future<List<Song>> searchSongs(
    String query, {
    int limit = 20,
    int page = 1,
  }) => loadFeatured(limit: limit, page: page);
  @override
  Future<List<Song>> loadRadio(String sourceId, {int limit = 25}) async {
    radioSeed = sourceId;
    if (fail) throw StateError('offline');
    return songs;
  }

  @override
  Map<String, String> playbackHeaders(Song song) => {};
  @override
  Future<String> resolveStreamUrl(Song song) async =>
      'https://example.com/audio.mp3';
}

void main() {
  test(
    'balances providers and removes duplicate recordings without dropping videos',
    () {
      final merged = mergeMusicResults([
        [track('jiosaavn', 'one'), track('jiosaavn', 'two')],
        [
          track('ytmusic', 'three'),
          track('ytmusic', 'duplicate', title: 'one'),
          track('ytvideo', 'video', title: 'one', kind: 'video'),
        ],
      ]);
      expect(merged.map((s) => s.id), [
        'jiosaavn:one',
        'ytmusic:three',
        'jiosaavn:two',
        'ytvideo:video',
      ]);
    },
  );
  test(
    'an unavailable catalogue is reported and its failure is not cached',
    () async {
      final jio = FakeMusicProvider('jiosaavn', [
        track('jiosaavn', 'ok'),
      ], fail: true);
      final discovery = MusicDiscovery([jio]);
      final result = await discovery.browse();
      expect(result.songs, isEmpty);
      expect(result.unavailable, ['jiosaavn']);
      jio.fail = false;
      expect((await discovery.browse()).songs.single.sourceId, 'ok');
      await discovery.browse();
      expect(jio.calls, 2); // failed responses are not cached, others are
    },
  );
  test('only JioSaavn feeds browsing and there is no video feed', () async {
    final retired = FakeMusicProvider('ytmusic', [track('ytmusic', 'old')]);
    final discovery = MusicDiscovery([
      FakeMusicProvider('jiosaavn', [track('jiosaavn', 'audio')]),
      retired,
    ]);
    expect((await discovery.browse()).songs.single.id, 'jiosaavn:audio');
    expect((await discovery.browse(videos: true)).songs, isEmpty);
    expect(retired.calls, 0);
  });
  test('radio excludes the seed and keeps JioSaavn recommendations', () async {
    final seed = track('jiosaavn', 'seed');
    final jio = FakeMusicProvider('jiosaavn', [
      seed,
      track('jiosaavn', 'jio-radio'),
    ]);
    final songs = await MusicDiscovery([jio]).radio(seed);
    expect(jio.radioSeed, 'seed');
    expect(songs.map((s) => s.id), ['jiosaavn:jio-radio']);
  });
  test(
    'radio for a song saved from YouTube starts from its JioSaavn recording',
    () async {
      final seed = track('ytmusic', 'seed');
      final jio = FakeMusicProvider('jiosaavn', [
        track('jiosaavn', 'jio-match', title: 'seed'),
        track('jiosaavn', 'jio-radio'),
      ]);
      final songs = await MusicDiscovery([jio]).radio(seed);
      expect(jio.radioSeed, 'jio-match');
      expect(songs.map((s) => s.id), ['jiosaavn:jio-radio']);
    },
  );
  test(
    'JioSaavn radio creates a station from the song rather than returning global trending',
    () async {
      final provider = JioSaavnProvider(
        fetchJson: (uri) async {
          switch (uri.queryParameters['__call']) {
            case 'webradio.createEntityStation':
              expect(uri.queryParameters['entity_id'], '["seed"]');
              return {'stationid': 'station'};
            case 'webradio.getSong':
              expect(uri.queryParameters['stationid'], 'station');
              return {
                '0': {
                  'song': {'id': 'seed', 'title': 'Seed'},
                },
                '1': {
                  'song': {'id': 'similar', 'title': 'Similar'},
                },
              };
            default:
              fail('Unexpected call');
          }
        },
      );
      expect((await provider.loadRadio('seed')).single.sourceId, 'similar');
    },
  );
}
