import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nex_music/main.dart';
import 'package:nex_music/music_controller.dart';
import 'package:nex_music/music_data.dart';
import 'package:nex_music/music_ui.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/playback_test_player.dart';

class _Auth extends Fake implements FirebaseAuth {
  _Auth(this.user);
  final User user;
  @override
  User get currentUser => user;
  @override
  Stream<User?> authStateChanges() => const Stream.empty();
}

class _User extends Fake implements User {
  _User(this.uid, this.email, {this.emailVerified = true});
  @override
  final String uid;
  @override
  final String email;
  @override
  final bool emailVerified;
  @override
  String get displayName => 'Tester';
}

const _song = Song(
  id: 'upload-1',
  title: 'Uploaded song',
  kind: 'audio',
  url: 'https://res.cloudinary.com/demo/video/upload/v1/nexmusic/a.mp3',
  categoryId: 'c1',
  ownerUid: 'uploader',
);

Future<MusicController> _music(User user) async {
  SharedPreferences.setMockInitialValues({});
  return MusicController(
    await SharedPreferences.getInstance(),
    auth: _Auth(user),
    player: PlaybackTestPlayer(),
  )..songs = const [_song];
}

Future<List<String>> _menu(WidgetTester tester, MusicController music) async {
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
  await tester.tap(find.byTooltip('More').first);
  await tester.pumpAndSettle();
  final shown = [
    for (final label in ['Edit or move', 'Delete'])
      if (find.text(label).evaluate().isNotEmpty) label,
  ];
  await tester.pumpWidget(const SizedBox.shrink());
  music.dispose();
  return shown;
}

void main() {
  testWidgets('the uploader may edit a song but only the admin deletes it', (
    tester,
  ) async {
    final uploader = await _music(_User('uploader', 'someone@example.com'));
    expect(uploader.canDeleteSong(_song), isFalse);
    expect(await _menu(tester, uploader), ['Edit or move']);

    final admin = await _music(_User('admin', 'vishalgupta25980@gmail.com'));
    expect(admin.canDeleteSong(_song), isTrue);
    expect(await _menu(tester, admin), ['Edit or move', 'Delete']);

    // The admin address alone is not enough without a verified email.
    final impostor = await _music(
      _User('x', 'vishalgupta25980@gmail.com', emailVerified: false),
    );
    expect(impostor.canDeleteSong(_song), isFalse);
    expect(await _menu(tester, impostor), isEmpty);
  });

  test(
    'a song deleted on another phone leaves likes and playlists here',
    () async {
      final music = await _music(_User('listener', 'listener@example.com'));
      addTearDown(music.dispose);
      const kept = Song(
        id: 'upload-2',
        title: 'Kept song',
        kind: 'audio',
        url: 'https://res.cloudinary.com/demo/video/upload/v1/nexmusic/b.mp3',
        categoryId: 'c1',
        ownerUid: 'uploader',
      );
      music.toggleLike(_song);
      music.toggleLike(kept);
      final playlist = music.personal.createPlaylist(
        'Mine',
        tracks: const [_song, kept],
      );

      await music.forgetDeletedSongs({_song.id, 'never-listed-here'});

      expect(music.isLiked(_song), isFalse);
      expect(music.isLiked(kept), isTrue);
      expect(playlist.tracks.map((s) => s.id), [kept.id]);
    },
  );
}
