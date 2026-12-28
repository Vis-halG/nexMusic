import 'music_data.dart';
import 'music_recommendations.dart';

/// Songs from one film, grouped from the songs' own metadata.
class MusicMovie {
  MusicMovie(this.name, this.tracks);
  final String name;
  final List<Song> tracks;

  /// A song to open the film's album from, named after the film. A JioSaavn
  /// song from the film's own album keeps that album's id; otherwise the
  /// album is looked up by the film's name.
  Song get seed {
    final key = normalizeMusicText(name);
    for (final song in tracks) {
      if (song.providerId == 'jiosaavn' &&
          song.albumId.isNotEmpty &&
          normalizeMusicText(_albumName(song.album)) == key) {
        return song.copyWith(album: name);
      }
    }
    return tracks.first.copyWith(album: name, albumId: '');
  }

  String get artworkUrl => tracks
      .map((s) => s.artworkUrl)
      .firstWhere((url) => url.isNotEmpty, orElse: () => '');
}

/// `Song (From "Film")`: how labels name the film on singles released before
/// it and on compilations. Straight and curly quotes both occur.
final _fromFilm = RegExp(
  r'''\(\s*from\s+(?:["“”](.+?)["“”]|['‘](.+?)['’])''',
  caseSensitive: false,
);

/// "(Original Motion Picture Soundtrack)", "- OST" and similar endings.
final _soundtrackLabel = RegExp(
  r'\s*(?:[(\[]|-)\s*(?:original\s+)?(?:motion\s+picture\s+)?(?:sound\s*track|ost)\s*[)\]]?\s*$',
  caseSensitive: false,
);
final _mentionsSoundtrack = RegExp(
  r'\b(?:sound\s*track|motion\s+picture|ost)\b',
  caseSensitive: false,
);

/// Album names of compilations and playlists rather than films.
final _compilation = RegExp(
  r'\b(?:best\s+of|greatest|hits|superhits?|top\s+\d+|collection|essentials|jukebox|mashups?|non[\s-]?stop|playlist|songs|lo-?fi|remix(?:es)?|unplugged|reprised?|vol(?:ume)?\.?\s*\d+|chartbusters|world\s+music\s+day|all\s+time|evergreen)\b',
  caseSensitive: false,
);

const _unknownAlbums = {'unknown', 'unknown album', '<unknown>'};

String _albumName(String album) =>
    album.replaceFirst(_soundtrackLabel, '').trim();

/// The song's album when it may be a film: not a compilation and, for
/// English songs, only an album that says it is a soundtrack.
String _filmAlbum(Song song) {
  final album = song.album.trim();
  if (album.isEmpty ||
      _unknownAlbums.contains(album.toLowerCase()) ||
      _compilation.hasMatch(album)) {
    return '';
  }
  if (song.language.trim().toLowerCase() == 'english' &&
      !_mentionsSoundtrack.hasMatch(album)) {
    return '';
  }
  return _albumName(album);
}

/// The film [song] comes from, or '' when its metadata names none. A song
/// whose album has its own name may be a single, so it only joins a film
/// that other songs name (see [groupSongsByMovie]).
String movieNameOf(Song song) {
  if (song.isVideo || song.isLongform) return '';
  final quoted = _fromFilm.firstMatch(song.title);
  final named = (quoted?.group(1) ?? quoted?.group(2) ?? '').trim();
  if (named.isNotEmpty) return named;
  final album = _filmAlbum(song);
  if (album.isEmpty || recordingTitle(album) == recordingTitle(song.title)) {
    return '';
  }
  return album;
}

/// Films named by [songs], those with the most songs first. A title track,
/// named like its album, joins its film when another song names that film.
List<MusicMovie> groupSongsByMovie(Iterable<Song> songs) {
  final groups = <String, MusicMovie>{};
  final titleTracks = <Song>[];
  final seen = <String>{};
  for (final song in songs) {
    if (!seen.add(song.id)) continue;
    final name = movieNameOf(song);
    if (name.isNotEmpty) {
      groups
          .putIfAbsent(normalizeMusicText(name), () => MusicMovie(name, []))
          .tracks
          .add(song);
    } else if (!song.isVideo && !song.isLongform) {
      titleTracks.add(song);
    }
  }
  for (final song in titleTracks) {
    final album = _filmAlbum(song);
    if (album.isEmpty) continue;
    groups[normalizeMusicText(album)]?.tracks.add(song);
  }
  final movies = groups.values.toList();
  final order = {for (var i = 0; i < movies.length; i++) movies[i]: i};
  movies.sort((a, b) {
    final bySize = b.tracks.length.compareTo(a.tracks.length);
    return bySize != 0 ? bySize : order[a]!.compareTo(order[b]!);
  });
  return movies;
}
