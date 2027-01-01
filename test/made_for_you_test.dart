import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nex_music/main.dart';
import 'package:nex_music/music_controller.dart';
import 'package:nex_music/music_data.dart';
import 'package:nex_music/music_recommendations.dart';
import 'package:nex_music/music_ui.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'music_discovery_test.dart' show FakeMusicProvider;
import 'support/playback_test_player.dart';

Song _online(String id, {String artist = 'Arijit Singh', int seconds = 240}) =>
    Song(
      id: 'provider:jiosaavn:$id',
      title: 'Online $id',
      artist: artist,
      kind: 'audio',
      url: '',
      providerId: 'jiosaavn',
      sourceId: id,
      language: 'hindi',
      durationMs: seconds * 1000,
    );

Song _upload(
  String id, {
  String artist = 'Arijit Singh',
  String recordingId = '',
  String title = '',
}) => Song(
  id: id,
  title: title.isEmpty ? 'Upload $id' : title,
  artist: artist,
  kind: 'audio',
  url: 'https://res.cloudinary.com/demo/video/upload/v1/nexmusic/$id.mp3',
  categoryId: 'c1',
  recordingId: recordingId,
  language: artist.isEmpty ? '' : 'hindi',
);

Future<(MusicController, FakeMusicProvider)> _music(List<Song> online) async {
  SharedPreferences.setMockInitialValues({});
  final provider = FakeMusicProvider('jiosaavn', online);
  final music = MusicController(
    await SharedPreferences.getInstance(),
    player: PlaybackTestPlayer(),
    musicProvider: provider,
  );
  return (music, provider);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('a Library upload keeps its matched recording when saved', () {
    final song = _upload('u1', recordingId: 'mB4sJKrB');
    expect(Song.fromJson(song.toJson())!.recordingId, 'mB4sJKrB');
    expect(_upload('u2').toJson().containsKey('recordingId'), isFalse);
  });

  test('mixes count an upload and its JioSaavn recording once', () {
    final online = _online('same');
    final upload = _upload('u1', recordingId: 'same');
    expect(
      withoutRepeatedRecordings([
        online,
        upload,
        _upload('u2'),
      ]).map((s) => s.id),
      [online.id, 'u2'],
    );
  });

  test('favourite artists come from what the listener likes and plays', () {
    final taste = MusicTaste([
      MusicPreference(_online('a'), liked: true),
      MusicPreference(_online('b', artist: 'Shreya Ghoshal'), plays: 1),
    ]);
    expect(taste.favouriteArtists(limit: 2).first, 'Arijit Singh');
    expect(taste.likesArtistOf(_upload('u1')), isTrue);
    expect(taste.likesArtistOf(_upload('u2', artist: 'Someone Else')), isFalse);
  });

  test(
    'a Library song starts its radio from its recording, no search',
    () async {
      final (music, provider) = await _music([
        _online('r1'),
        _online('r2'),
        _online('r3'),
      ]);
      addTearDown(music.dispose);
      final seed = _upload('seed', recordingId: 'rec-1');
      music.songs = [seed, _upload('mate-1'), _upload('mate-2')];
      final radio = await music.fetchRadioForSong(seed, limit: 6);
      expect(provider.radioSeed, 'rec-1');
      expect(provider.calls, 0);
      // Uploads by the same artist join the radio.
      expect(radio.any((s) => s.id.startsWith('mate-')), isTrue);
      expect(radio.any((s) => s.id == seed.id), isFalse);
    },
  );

  test('Home builds personal rows, Library uploads included', () async {
    final online = [for (var i = 0; i < 6; i++) _online('o$i')];
    final (music, _) = await _music(online);
    addTearDown(music.dispose);
    music.songs = [
      for (var i = 0; i < 4; i++) _upload('lib$i'),
      // Already in the mix as its JioSaavn recording.
      _upload('dup', recordingId: 'o0'),
      _upload('other', artist: 'Someone Else'),
    ];
    music.toggleLike(online.first);
    music.toggleLike(online[1]);

    await music.loadMadeForYou();
    final rows = {for (final mix in music.madeForYou) mix.title: mix.songs};
    expect(rows.keys, containsAll(['From your Library', 'Arijit Singh Mix']));
    expect(
      rows['From your Library']!.every((s) => !s.isProvider && s.id != 'other'),
      isTrue,
    );
    final mix = rows['Arijit Singh Mix']!;
    expect(mix.any((s) => s.isProvider), isTrue);
    expect(mix.any((s) => s.id.startsWith('lib')), isTrue);
    expect(mix.where((s) => s.id == 'dup' || s.sourceId == 'o0'), hasLength(1));
    expect(music.madeForYouLoading, isFalse);
  });

  testWidgets('songs without a cover show their own initials', (tester) async {
    final (music, _) = await _music(const []);
    music.songs = [
      _upload('u1', title: 'Tum Ho - A.R. Rahman', artist: ''),
      _upload('u2', title: 'Kesariya', artist: ''),
    ];
    await tester.pumpWidget(
      ChangeNotifierProvider.value(
        value: music,
        child: MaterialApp(
          theme: NexMusic.theme(Brightness.light),
          home: SongListScreen(
            title: 'Songs',
            emptyText: 'None',
            select: (m) => m.songs,
          ),
        ),
      ),
    );
    await tester.pump();
    expect(find.text('TH'), findsOneWidget);
    expect(find.text('K'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    music.dispose();
  });
}
