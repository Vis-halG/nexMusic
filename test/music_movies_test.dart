import 'package:flutter_test/flutter_test.dart';
import 'package:nex_music/music_catalog.dart';
import 'package:nex_music/music_data.dart';
import 'package:nex_music/music_movies.dart';

Song song(
  String id, {
  required String title,
  String album = '',
  String albumId = '',
  String language = 'hindi',
  String kind = 'audio',
}) => Song(
  id: 'provider:jiosaavn:$id',
  title: title,
  kind: kind,
  url: '',
  providerId: 'jiosaavn',
  sourceId: id,
  artist: 'Artist',
  album: album,
  albumId: albumId,
  language: language,
);

void main() {
  test('a film comes from the album or a (From "Film") title', () {
    expect(
      movieNameOf(song('1', title: 'Tum Hi Ho', album: 'Aashiqui 2')),
      'Aashiqui 2',
    );
    expect(
      movieNameOf(
        song(
          '2',
          title: 'Tum Hi Ho (From "Aashiqui 2")',
          album: 'Best Of Arijit Singh - Collection Of Romantic Songs',
        ),
      ),
      'Aashiqui 2',
    );
    expect(
      movieNameOf(
        song(
          '3',
          title:
              'Vailiyaan de Sardaar (From "Avengers: Doomsday”/Hindi Single Version)',
          album: 'Vailiyaan de Sardaar',
        ),
      ),
      'Avengers: Doomsday',
    );
    expect(
      movieNameOf(song('4', title: "Ishq (From 'Dil Se')", album: 'Ishq')),
      'Dil Se',
    );
    expect(
      movieNameOf(
        song(
          '5',
          title: 'Barbaad',
          album: 'Saiyaara (Original Motion Picture Soundtrack)',
        ),
      ),
      'Saiyaara',
    );
  });

  test('singles, compilations and pop albums are not films', () {
    expect(movieNameOf(song('1', title: 'Hass Hass', album: 'Hass Hass')), '');
    expect(
      movieNameOf(
        song(
          '2',
          title: 'Kesariya',
          album: 'Arijit Singh All Time Best Hindi Hit Love Songs Collection',
        ),
      ),
      '',
    );
    expect(
      movieNameOf(song('3', title: 'Raataan Lambiyan', album: '90s Hits')),
      '',
    );
    expect(
      movieNameOf(
        song('4', title: 'Blank Space', album: '1989', language: 'english'),
      ),
      '',
    );
    expect(
      movieNameOf(
        song(
          '5',
          title: 'Paint The Town',
          album: 'Dune (Original Motion Picture Soundtrack)',
          language: 'english',
        ),
      ),
      'Dune',
    );
    expect(movieNameOf(song('6', title: 'Song', album: '<unknown>')), '');
    expect(
      movieNameOf(song('7', title: 'Clip', album: 'Aashiqui 2', kind: 'video')),
      '',
    );
  });

  test('songs group by film, the biggest first, with title tracks', () {
    final movies = groupSongsByMovie([
      song('a', title: 'Tum Hi Ho', album: 'Aashiqui 2', albumId: '1139549'),
      song('b', title: 'Kesariya', album: 'Brahmastra'),
      song(
        'c',
        title: 'Sun Raha Hai (From "Aashiqui 2")',
        album: 'Romantic Hits',
      ),
      // A title track is named like its film, as a single is.
      song('d', title: 'Aashiqui 2', album: 'Aashiqui 2'),
      song('e', title: 'Hass Hass', album: 'Hass Hass'),
      song('a', title: 'Tum Hi Ho', album: 'Aashiqui 2', albumId: '1139549'),
    ]);
    expect(movies.map((m) => m.name), ['Aashiqui 2', 'Brahmastra']);
    expect(movies.first.tracks.map((s) => s.sourceId), ['a', 'c', 'd']);
    expect(movies.first.seed.albumId, '1139549');
    expect(movies.first.seed.album, 'Aashiqui 2');
    expect(movies.last.seed.albumId, isEmpty);
    expect(movies.last.seed.album, 'Brahmastra');
  });

  test('a film album is the exact title with the most songs', () async {
    final queries = <String>[];
    final catalog = MusicCatalog(
      fetch: (uri) async {
        expect(uri.queryParameters['__call'], 'search.getAlbumResults');
        queries.add(uri.queryParameters['q']!);
        return {
          'results': [
            {
              'id': '9',
              'title': 'Aashiqui 2 (Reprise)',
              'more_info': {'song_count': '20'},
            },
            {
              'id': '1',
              'title': 'Aashiqui 2',
              'more_info': {'song_count': '2'},
            },
            {
              'id': '2',
              'title': 'Aashiqui 2',
              'more_info': {'song_count': '10'},
            },
            {
              'id': '3',
              'title': 'Aashiqui 2',
              'more_info': {'song_count': '4'},
            },
          ],
        };
      },
    );
    expect(await catalog.findAlbumId('Aashiqui 2'), '2');
    expect(await catalog.findAlbumId('Saiyaara'), isNull);
    expect(await catalog.findAlbumId('  '), isNull);
    expect(queries, ['Aashiqui 2', 'Saiyaara']);
  });
}
