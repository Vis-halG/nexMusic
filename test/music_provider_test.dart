import 'package:flutter_test/flutter_test.dart';
import 'package:nex_music/music_data.dart';
import 'package:nex_music/music_provider.dart';

void main() {
  group('JioSaavnProvider', () {
    test('loads playable songs from the trending feed', () async {
      final provider = JioSaavnProvider(
        fetchJson: (_) async => {
          'new_trending': [
            {'id': 'playlist-1', 'title': 'Mix', 'type': 'playlist'},
            {
              'id': 'track-1',
              'title': 'Trending Song',
              'type': 'song',
              'more_info': {'duration': '180', 'music': 'Singer'},
            },
          ],
        },
      );

      final results = await provider.loadFeatured();

      expect(results, hasLength(1));
      expect(results.single.title, 'Trending Song');
    });

    test('maps search metadata without exposing a stream URL', () async {
      late Uri requested;
      final provider = JioSaavnProvider(
        fetchJson: (uri) async {
          requested = uri;
          return {
            'results': [
              {
                'id': 'track-1',
                'title': 'Rock &amp; Roll',
                'image': 'https://img.example/150x150.jpg',
                'more_info': {
                  'duration': '123',
                  'artistMap': {
                    'primary_artists': [
                      {'name': 'A &amp; B'},
                    ],
                  },
                },
              },
            ],
          };
        },
      );

      final results = await provider.searchSongs('test query');

      expect(requested.queryParameters['__call'], 'search.getResults');
      expect(requested.queryParameters['q'], 'test query');
      expect(results, hasLength(1));
      expect(results.single.id, 'provider:jiosaavn:track-1');
      expect(results.single.title, 'Rock & Roll');
      expect(results.single.artist, 'A & B');
      expect(results.single.artworkUrl, contains('500x500'));
      expect(results.single.durationMs, 123000);
      expect(results.single.url, isEmpty);
      expect(results.single.isProvider, isTrue);
    });

    test('resolves the encrypted URL and selects high quality', () async {
      final provider = JioSaavnProvider(
        fetchJson: (_) async => {
          'songs': [
            {
              'more_info': {
                'encrypted_media_url':
                    'ID2ieOjCrwfgWvL5sXl4B1ImC5QfbsDySan+n+AW12BvOaQj7cuGfg8Ed085rYUtqDj8DQY3nIMQdr42ScGdtRw7tS9a8Gtq',
                '320kbps': 'true',
              },
            },
          ],
        },
      );
      // Use a direct provider item because this fetcher serves the details
      // endpoint in this test.
      const providerSong = _ProviderSong.song;

      expect(
        await provider.resolveStreamUrl(providerSong),
        'https://aac.saavncdn.com/450/f467e05e2825cec2203546333e0d0550_320.mp4',
      );
    });

    test('does not require custom playback headers', () {
      final provider = JioSaavnProvider();

      expect(provider.playbackHeaders(_ProviderSong.song), isEmpty);
    });
  });

  test('provider songs survive local JSON serialization with an empty URL', () {
    const original = _ProviderSong.song;
    final copy = Song.fromJson(original.toJson());

    expect(copy, isNotNull);
    expect(copy!.providerId, 'jiosaavn');
    expect(copy.sourceId, 'track-1');
  });
}

abstract final class _ProviderSong {
  static const song = Song(
    id: 'provider:jiosaavn:track-1',
    title: 'Song',
    kind: 'audio',
    url: '',
    providerId: 'jiosaavn',
    sourceId: 'track-1',
  );
}
