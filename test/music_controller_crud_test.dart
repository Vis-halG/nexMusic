import 'package:flutter_test/flutter_test.dart';
import 'package:nex_music/music_controller.dart';
import 'package:nex_music/music_data.dart';
import 'package:nex_music/music_provider.dart';
import 'package:nex_music/media_library.dart';
import 'package:nex_music/phone_services.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('catalogue helpers resolve categories, likes and recents', () async {
    SharedPreferences.setMockInitialValues({
      'recentSongIds': ['deleted-song', 's1'],
      'likedSongIds': ['s2'],
    });
    final controller = MusicController(await SharedPreferences.getInstance())
      ..categories = const [
        MusicCategory(id: 'c1', name: 'Bollywood', ownerUid: 'u1'),
      ]
      ..songs = const [
        Song(id: 's1', title: 'One', kind: 'audio', url: 'u', categoryId: 'c1'),
        Song(id: 's2', title: 'Two', kind: 'video', url: 'u', categoryId: 'x'),
      ];
    addTearDown(controller.dispose);

    // Ids of songs that no longer exist are skipped instead of throwing.
    expect(controller.recentSongs.map((song) => song.id), ['s1']);
    expect(controller.likedSongs, isEmpty);
    expect(controller.librarySongs(MediaCollection.liked).map((s) => s.id), [
      's2',
    ]);
    expect(controller.songsIn('c1').map((song) => song.id), ['s1']);
    expect(controller.songsIn(null), hasLength(2));
    expect(controller.categoryName('x'), 'Uncategorized');
    expect(controller.myUploads, isEmpty);
  });

  test('catalogue writes require sign-in and valid input', () async {
    SharedPreferences.setMockInitialValues({});
    final controller = MusicController(await SharedPreferences.getInstance())
      ..categories = const [
        MusicCategory(id: 'c1', name: 'Bollywood', ownerUid: 'u1'),
      ];
    addTearDown(controller.dispose);

    expect(await controller.createCategory('   '), isNull);
    expect(await controller.createCategory('x' * 41), isNull);

    // An existing name is reused instead of creating a duplicate.
    final existing = await controller.createCategory('bollywood');
    expect(existing?.id, 'c1');

    expect(await controller.createCategory('Lo-fi'), isNull);
    expect(controller.notice, contains('Sign in'));

    final item = UploadItem(
      path: 'song.mp3',
      name: 'song.mp3',
      sizeBytes: 3000000,
      title: 'Song',
    );
    await controller.startUploads([item], categoryId: 'missing');
    expect(controller.uploads, isEmpty);
    expect(controller.notice, contains('Choose a category'));

    await controller.startUploads([item], categoryId: 'c1');
    expect(controller.uploads, isEmpty);
    expect(controller.notice, contains('Sign in'));
    expect(controller.uploading, isFalse);

    const song = Song(
      id: 's1',
      title: 'One',
      kind: 'audio',
      url: 'u',
      categoryId: 'c1',
      ownerUid: 'someone-else',
    );
    expect(
      await controller.updateSong(song, title: 'Two', categoryIds: ['c1']),
      isFalse,
    );
    expect(await controller.deleteSong(song), isFalse);

    // Anyone may rename or delete any category, but only while signed in.
    expect(
      await controller.deleteCategory(
        controller.categories.first,
        withSongs: true,
      ),
      isFalse,
    );
    expect(controller.notice, contains('Sign in'));
    expect(
      await controller.renameCategory(controller.categories.first, 'Pop'),
      isFalse,
    );
    expect(controller.notice, contains('Sign in'));
  });

  test('a song can be listed in several categories', () async {
    SharedPreferences.setMockInitialValues({});
    final controller = MusicController(await SharedPreferences.getInstance())
      ..categories = const [
        MusicCategory(id: 'c1', name: 'Bollywood', ownerUid: 'u1'),
        MusicCategory(id: 'c2', name: 'Rain', ownerUid: 'u2'),
      ]
      ..songs = const [
        Song(
          id: 'both',
          title: 'Both',
          kind: 'audio',
          url: 'u',
          categoryId: 'c1',
          extraCategoryIds: ['c2', 'c1'],
        ),
        Song(
          id: 'one',
          title: 'One',
          kind: 'audio',
          url: 'u',
          categoryId: 'c1',
        ),
      ];
    addTearDown(controller.dispose);

    expect(controller.songsIn('c1').map((s) => s.id), ['both', 'one']);
    expect(controller.songsIn('c2').map((s) => s.id), ['both']);
    expect(controller.songs.first.categoryIds, ['c1', 'c2']);
    expect(controller.songSource(controller.songs.first), 'Bollywood, Rain');
    // Deleting Bollywood would remove only the song listed nowhere else.
    expect(
      controller.songsOnlyIn(controller.categories.first).map((s) => s.id),
      ['one'],
    );
    final copy = Song.fromJson(controller.songs.first.toJson())!;
    expect(copy.categoryId, 'c1');
    expect(copy.categoryIds, ['c1', 'c2']);
    // Entries written by older app versions have only the main category.
    expect(
      Song.fromJson({'id': 'old', 'url': 'u', 'categoryId': 'c2'})!.categoryIds,
      ['c2'],
    );
  });

  test('upload batch progress counts finished and in-flight bytes', () async {
    SharedPreferences.setMockInitialValues({});
    final controller = MusicController(await SharedPreferences.getInstance());
    addTearDown(controller.dispose);

    UploadItem item(UploadStatus status, {double progress = 0}) =>
        UploadItem(path: 'a.mp3', name: 'a.mp3', sizeBytes: 1000, title: 'A')
          ..status = status
          ..progress = progress;

    controller.uploads = [
      item(UploadStatus.done),
      item(UploadStatus.uploading, progress: 0.5),
      item(UploadStatus.queued),
      item(UploadStatus.failed),
    ];
    expect(controller.uploading, isTrue);
    expect(controller.uploadsFinished, 2);
    expect(controller.uploadsFailed, 1);
    expect(controller.uploadFraction, closeTo(0.625, 0.0001));
  });

  test('songs survive the JSON round trip used by the device cache', () {
    final song = Song(
      id: 's1',
      title: 'Tum Hi Ho',
      kind: 'audio',
      url: 'https://res.cloudinary.com/demo/video/upload/nexmusic/a.mp3',
      categoryId: 'c1',
      ownerUid: 'u1',
      ownerName: 'Vishal',
      publicId: 'nexmusic/a',
      sizeBytes: 3100000,
      createdAt: DateTime.fromMillisecondsSinceEpoch(1726000000000),
    );
    final copy = Song.fromJson(song.toJson())!;
    expect(copy.id, song.id);
    expect(copy.title, song.title);
    expect(copy.url, song.url);
    expect(copy.categoryId, song.categoryId);
    expect(copy.publicId, song.publicId);
    expect(copy.sizeBytes, song.sizeBytes);
    expect(copy.createdAt, song.createdAt);
    expect(Song.fromJson({'id': '', 'url': 'x'}), isNull);
  });

  test('upload kinds follow the file extension', () {
    expect(uploadKindFor('Song.MP3'), 'audio');
    expect(uploadKindFor('voice.opus'), 'audio');
    expect(uploadKindFor('studio.AIFF'), 'audio');
    expect(uploadKindFor('clip.mp4'), 'video');
    expect(uploadKindFor('Live.MKV'), 'video');
    expect(uploadKindFor('old.avi'), 'video');
    expect(uploadKindFor('notes.txt'), isNull);
  });

  test('track numbers come off file-name titles, real titles stay', () async {
    for (final (title, clean) in [
      ('220200Aane Wali Hai Bahar', 'Aane Wali Hai Bahar'),
      ('16 Titli Lofi Mix - Vishal-Shekhar', 'Titli Lofi Mix - Vishal-Shekhar'),
      ('1 20 Mera Dil Bhi Kitna Pagal Hai', 'Mera Dil Bhi Kitna Pagal Hai'),
      ('07. Kesariya', 'Kesariya'),
      ('03 - Tum Hi Ho', 'Tum Hi Ho'),
      ('1942 A Love Story', '1942 A Love Story'),
      ('Zinda', 'Zinda'),
      ('12', '12'),
    ]) {
      expect(withoutTrackNumber(title), clean, reason: title);
    }
    SharedPreferences.setMockInitialValues({});
    final controller = MusicController(await SharedPreferences.getInstance())
      ..songs = const [
        Song(
          id: 'a',
          title: '05 Jodi',
          kind: 'audio',
          url: 'u',
          categoryId: 'c1',
          publicId: 'nexmusic/a',
        ),
        Song(
          id: 'b',
          title: 'Rukh',
          kind: 'audio',
          url: 'u',
          categoryId: 'c1',
          publicId: 'nexmusic/b',
        ),
        // Legacy catalogue entry without a Cloudinary public id can be cleaned.
        Song(id: 'c', title: '01 Stream', kind: 'audio', url: 'u'),
      ];
    addTearDown(controller.dispose);
    expect(controller.songsWithTrackNumbers.map((s) => s.id), ['a', 'c']);
    expect(controller.cloudinarySongs.map((s) => s.id), ['a', 'b']);
  });

  test(
    'admin cleanup removes all leading number lengths and preserves internal digits',
    () {
      for (final (title, expected) in [
        ('001 - Song', 'Song'),
        ('12345 Song', 'Song'),
        ('1234Song', 'Song'),
        ('220200Song', 'Song'),
        ('  01.02 - Song 2', 'Song 2'),
        ('1942 A Love Story', 'A Love Story'),
        ('Song 123', 'Song 123'),
        ('12', '12'),
        ('  12345  ', '12345'),
      ]) {
        final cleaned = withoutTrackNumber(title, allLeadingNumbers: true);
        expect(cleaned, expected, reason: title);
        expect(withoutTrackNumber(cleaned, allLeadingNumbers: true), cleaned);
      }
    },
  );

  test('formats phones cannot play are streamed as MP3 or MP4', () {
    const base = 'https://res.cloudinary.com/demo/video/upload/v1/nexmusic/abc';
    expect(playbackUrlFor('$base.mp3'), '$base.mp3');
    expect(playbackUrlFor('$base.flac'), '$base.flac');
    expect(playbackUrlFor('$base.mkv'), '$base.mkv');
    expect(playbackUrlFor('$base.aiff'), '$base.mp3');
    expect(playbackUrlFor('$base.AVI'), '$base.mp4');
    expect(playbackUrlFor('$base.wmv'), '$base.mp4');
  });

  test('YouTube links are found in shared text', () {
    expect(
      youtubeLinkIn('Watch this https://youtu.be/abc123?si=x'),
      'https://youtu.be/abc123?si=x',
    );
    expect(
      youtubeLinkIn('https://www.youtube.com/watch?v=abc123.'),
      'https://www.youtube.com/watch?v=abc123',
    );
    expect(
      youtubeLinkIn('https://music.youtube.com/watch?v=abc'),
      'https://music.youtube.com/watch?v=abc',
    );
    expect(youtubeLinkIn('https://example.com/youtube.com'), isNull);
    expect(youtubeLinkIn('no link here'), isNull);
  });

  test('activity notifications describe changes without names', () {
    expect(uploadActivity(['Tum Hi Ho'], 'Bollywood'), (
      title: 'New upload in Bollywood',
      body: 'Tum Hi Ho',
    ));
    expect(uploadActivity(['A', 'B'], 'Lo-fi').body, 'A and B');
    expect(uploadActivity(['A', 'B', 'C', 'D'], 'Lo-fi'), (
      title: '4 new uploads in Lo-fi',
      body: 'A, B and 2 more',
    ));
    expect(songEditActivity(oldTitle: 'A', newTitle: 'A'), isNull);
    expect(songEditActivity(oldTitle: 'A', newTitle: 'B'), (
      title: 'Song renamed',
      body: 'A → B',
    ));
    expect(songEditActivity(oldTitle: 'A', newTitle: 'A', movedTo: 'Old'), (
      title: 'Song moved to Old',
      body: 'A',
    ));
    expect(
      songEditActivity(oldTitle: 'A', newTitle: 'B', movedTo: 'Old')?.body,
      'A → B · moved to Old',
    );
    expect(categoryRenameActivity('Old', 'Retro').body, 'Old → Retro');
    expect(categoryDeleteActivity('Old').body, 'Old');
    expect(
      categoryDeleteActivity('Old', songs: 1).body,
      'Old · 1 song removed',
    );
    expect(
      categoryDeleteActivity('Old', songs: 12).body,
      'Old · 12 songs removed',
    );
  });

  test('streaming links are refused before they reach a player', () async {
    expect(isStreamingLink('https://cdn.example.com/live/index.m3u8'), isTrue);
    expect(
      isStreamingLink('https://cdn.example.com/a/Manifest.MPD?t=1'),
      isTrue,
    );
    expect(isStreamingLink('https://example.com/video.ism/Manifest'), isTrue);
    expect(isStreamingLink('rtsp://camera.local/stream'), isTrue);
    expect(
      isStreamingLink('https://res.cloudinary.com/demo/video/upload/one.mp3'),
      isFalse,
    );
    expect(isStreamingLink('file:///data/offline_songs/s1.m4a'), isFalse);

    SharedPreferences.setMockInitialValues({});
    final controller = MusicController(await SharedPreferences.getInstance());
    addTearDown(controller.dispose);
    await controller.play(
      const Song(
        id: 'live',
        title: 'Live',
        kind: 'audio',
        url: 'https://cdn.example.com/live/index.m3u8',
      ),
    );
    expect(controller.current, isNull);
    expect(controller.notice, contains('Streaming links'));
  });

  test('browser download names come from headers, URL and MIME type', () {
    expect(
      downloadFileName(
        Uri.parse('https://cdn.example.com/dl?id=1'),
        'attachment; filename="My Song (128 kbps).mp3"',
        'audio/mpeg',
      ),
      'My Song (128 kbps).mp3',
    );
    expect(
      downloadFileName(
        Uri.parse('https://cdn.example.com/dl'),
        "attachment; filename*=UTF-8''Tum%20Hi%20Ho.m4a",
        'application/octet-stream',
      ),
      'Tum Hi Ho.m4a',
    );
    expect(
      downloadFileName(
        Uri.parse('https://cdn.example.com/files/track.mp3'),
        null,
        'application/octet-stream',
      ),
      'track.mp3',
    );
    expect(
      downloadFileName(
        Uri.parse('https://cdn.example.com/get/abc123'),
        null,
        'audio/mpeg',
      ),
      'abc123.mp3',
    );
    expect(
      downloadFileName(
        Uri.parse('https://cdn.example.com/get'),
        'attachment; filename="a/b:c.mp3"',
        'audio/mpeg',
      ),
      'a b c.mp3',
    );
    expect(
      downloadFileName(
        Uri.parse('https://cdn.example.com/get/concert'),
        null,
        'video/x-matroska',
      ),
      'concert.mkv',
    );
  });

  test('trimming an upload keeps the original so it can be undone', () {
    final item = UploadItem(
      path: '/cache/file_picker/1/Song.mp3',
      name: 'Song.mp3',
      sizeBytes: 5000,
      title: 'Song',
    );

    item.applyTrim(
      trimmedPath: '/cache/nexmusic_exports/abc.m4a',
      trimmedSize: 2000,
      start: const Duration(seconds: 10),
      end: const Duration(seconds: 70),
    );
    expect(item.trimmed, isTrue);
    expect(item.path, '/cache/nexmusic_exports/abc.m4a');
    expect(item.name, 'Song.m4a');
    expect(item.sizeBytes, 2000);
    expect(item.title, 'Song');

    // Trimming again starts from the original file, not the first copy.
    item.applyTrim(
      trimmedPath: '/cache/nexmusic_exports/def.mp3',
      trimmedSize: 1500,
      start: Duration.zero,
      end: const Duration(seconds: 30),
    );
    expect(item.original?.path, '/cache/file_picker/1/Song.mp3');
    expect(item.name, 'Song.mp3');

    expect(item.undoTrim(), '/cache/nexmusic_exports/def.mp3');
    expect(item.path, '/cache/file_picker/1/Song.mp3');
    expect(item.sizeBytes, 5000);
    expect(item.trimmed, isFalse);
    expect(item.trimStart, isNull);
  });

  test('downloaded songs are remembered on this device', () async {
    SharedPreferences.setMockInitialValues({
      'offlineSongs': '{"s1":"/missing/offline_songs/s1.mp3"}',
    });
    final controller = MusicController(await SharedPreferences.getInstance())
      ..songs = const [
        Song(
          id: 's1',
          title: 'One',
          kind: 'audio',
          url: 'https://res.cloudinary.com/demo/video/upload/one.mp3',
        ),
        Song(
          id: 's2',
          title: 'Two',
          kind: 'audio',
          url: 'https://res.cloudinary.com/demo/video/upload/two.mp3',
        ),
      ];
    addTearDown(controller.dispose);

    expect(controller.isSongDownloaded(controller.songs.first), isFalse);
    expect(controller.downloadedSongs, isEmpty);
    // A download whose file is gone falls back to streaming.
    expect(
      controller.playableUrl(controller.songs.first),
      'https://res.cloudinary.com/demo/video/upload/one.mp3',
    );
  });

  test(
    'songs saved from YouTube play through their JioSaavn recording',
    () async {
      SharedPreferences.setMockInitialValues({});
      final jio = _JioSaavn(const [
        Song(
          id: 'provider:jiosaavn:cover',
          title: 'Tum Hi Ho',
          artist: 'Cover Singer',
          kind: 'audio',
          url: '',
          providerId: 'jiosaavn',
          sourceId: 'cover',
        ),
        Song(
          id: 'provider:jiosaavn:real',
          title: 'Tum Hi Ho',
          artist: 'Arijit Singh',
          kind: 'audio',
          url: '',
          providerId: 'jiosaavn',
          sourceId: 'real',
        ),
      ]);
      final controller = MusicController(
        await SharedPreferences.getInstance(),
        musicProvider: jio,
      );
      addTearDown(controller.dispose);
      const saved = Song(
        id: 'provider:ytmusic:abc',
        title: 'Tum Hi Ho (Official Audio)',
        artist: 'Arijit Singh',
        kind: 'audio',
        url: '',
        providerId: 'ytmusic',
        sourceId: 'abc',
      );
      expect(isRetiredYouTubeSong(saved), isTrue);
      expect(
        await controller.resolvedPlayableUrl(saved),
        'https://jiosaavn.test/real.mp4',
      );
      // The match is remembered for the next play.
      await controller.resolvedPlayableUrl(saved);
      expect(jio.searches, 1);
      await expectLater(
        controller.resolvedPlayableUrl(
          saved.copyWith(
            id: 'provider:ytmusic:missing',
            sourceId: 'missing',
            title: 'Not On JioSaavn',
          ),
        ),
        throwsA(isA<StateError>()),
      );
    },
  );

  test('songs from the removed private library stay hidden', () async {
    SharedPreferences.setMockInitialValues({});
    final controller = MusicController(await SharedPreferences.getInstance());
    addTearDown(controller.dispose);
    const private = Song(
      id: '${privateSongPrefix}old',
      title: 'Old private file',
      kind: 'audio',
      url: 'device:old',
    );
    expect(controller.allowsSong(private), isFalse);
    expect(controller.visibleSongs([private]), isEmpty);
    await expectLater(
      controller.resolvedPlayableUrl(private),
      throwsA(isA<StateError>()),
    );
  });
}

class _JioSaavn extends Fake implements MusicProvider {
  _JioSaavn(this.results);
  final List<Song> results;
  int searches = 0;
  @override
  String get id => 'jiosaavn';
  @override
  String get displayName => 'JioSaavn';
  @override
  Map<String, String> playbackHeaders(Song song) => const {};
  @override
  Future<List<Song>> searchSongs(
    String query, {
    int limit = 20,
    int page = 1,
  }) async {
    searches++;
    return results;
  }

  @override
  Future<String> resolveStreamUrl(Song song) async =>
      'https://jiosaavn.test/${song.sourceId}.mp4';
}
