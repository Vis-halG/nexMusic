import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio/just_audio.dart';
import 'package:nex_music/music_controller.dart';
import 'package:nex_music/music_data.dart';
import 'package:nex_music/music_recommendations.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'music_discovery_test.dart' show FakeMusicProvider;
import 'support/playback_test_player.dart';

/// A Library upload whose Cloudinary file was deleted.
const _upload = Song(
  id: 'upload-tum-ho',
  title: 'Tum Ho - A.R. Rahman, Suzanne D\'Mello, Mohit Chauhan',
  kind: 'audio',
  url: 'https://res.cloudinary.com/demo/video/upload/v1/nexmusic/gone.mp4',
  durationMs: 318187,
);

const _saavn = Song(
  id: 'provider:jiosaavn:mB4sJKrB',
  title: 'Tum Ho',
  artist: 'A.R. Rahman, Suzanne D\'Mello, Mohit Chauhan',
  kind: 'audio',
  url: '',
  providerId: 'jiosaavn',
  sourceId: 'mB4sJKrB',
  durationMs: 319000,
);

Future<
  ({
    MusicController music,
    PlaybackTestPlayer player,
    FakeMusicProvider provider,
  })
>
_setup({List<Song> jioSaavn = const [_saavn], int? fileStatus = 404}) async {
  SharedPreferences.setMockInitialValues({});
  final player = PlaybackTestPlayer()..brokenUris.add(Uri.parse(_upload.url));
  final provider = FakeMusicProvider('jiosaavn', jioSaavn);
  final music = MusicController(
    await SharedPreferences.getInstance(),
    player: player,
    musicProvider: provider,
  )..uploadFileStatus = (_) async => fileStatus;
  music.personal.settings.values['gapless'] = false;
  addTearDown(music.dispose);
  return (music: music, player: player, provider: provider);
}

String? _loadedUrl(PlaybackTestPlayer player) =>
    (player.sources.singleOrNull as UriAudioSource?)?.uri.toString();

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test(
    'a Library upload whose file is gone plays its JioSaavn recording',
    () async {
      final state = await _setup();
      await state.music.play(_upload, from: [_upload]);
      expect(_loadedUrl(state.player), 'https://example.com/audio.mp3');
      // The Library entry stays what the listener chose.
      expect(state.music.current?.id, _upload.id);
      expect(state.music.playing, true);
      expect(state.music.notice, isNull);

      // Later plays go straight to the recording without another check.
      final searches = state.provider.calls;
      await state.music.play(_upload, from: [_upload]);
      expect(_loadedUrl(state.player), 'https://example.com/audio.mp3');
      expect(state.provider.calls, searches);
    },
  );

  test('a gone upload not on JioSaavn says its file was removed', () async {
    final state = await _setup(jioSaavn: const []);
    await state.music.play(_upload, from: [_upload]);
    expect(state.music.notice, contains('removed from the Library'));
    expect(state.music.playing, false);
  });

  test(
    'a network failure keeps the usual message and never searches',
    () async {
      final state = await _setup(fileStatus: null);
      await state.music.play(_upload, from: [_upload]);
      expect(state.music.notice, contains('Check the connection'));
      expect(state.provider.calls, 0);
    },
  );

  test('uploads match their recording from the artist kept in the title', () {
    Song upload(String title, {int durationMs = 318187}) => Song(
      id: 'u',
      title: title,
      kind: 'audio',
      url: 'https://example.test/u.mp4',
      durationMs: durationMs,
    );
    const other = Song(
      id: 'provider:jiosaavn:other',
      title: 'Tum Hi Ho',
      artist: 'Arijit Singh',
      kind: 'audio',
      url: '',
      providerId: 'jiosaavn',
      sourceId: 'other',
      durationMs: 262000,
    );
    const candidates = [other, _saavn];
    expect(matchUploadedSong(_upload, candidates)?.id, _saavn.id);
    expect(
      matchUploadedSong(
        upload('Arijit Singh - Tum Hi Ho', durationMs: 262000),
        candidates,
      )?.id,
      other.id,
    );
    expect(
      matchUploadedSong(upload('Tum Ho - Reprise - Mohit Chauhan'), candidates),
      isNull,
    );
    // Another singer's song or a very different length is not the recording.
    expect(
      matchUploadedSong(upload('Tum Ho - Kishore Kumar'), candidates),
      isNull,
    );
    expect(
      matchUploadedSong(
        upload('Tum Ho - Mohit Chauhan', durationMs: 120000),
        candidates,
      ),
      isNull,
    );

    // A title alone must also match the length to the second, since covers
    // share it; an unknown length proves nothing.
    expect(
      matchUploadedSong(upload('Tum Ho', durationMs: 319400), candidates)?.id,
      _saavn.id,
    );
    expect(
      matchUploadedSong(upload('Tum Ho', durationMs: 325000), candidates),
      isNull,
    );
    expect(
      matchUploadedSong(upload('Tum Ho', durationMs: 0), candidates),
      isNull,
    );
  });
}
