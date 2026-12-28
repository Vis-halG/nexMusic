import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nex_music/main.dart';
import 'package:nex_music/music_controller.dart';
import 'package:nex_music/music_data.dart';
import 'package:nex_music/music_provider.dart';
import 'package:nex_music/music_ui.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'support/playback_test_player.dart';

class _ArtistProvider extends Fake implements MusicProvider {
  final pages = <int>[];
  int? failPage;
  Completer<void>? secondPage;
  Completer<void>? firstPage;
  bool repeatPage = false;
  Map<int, List<Song>>? pageSongs;
  @override
  final String id = 'jiosaavn';
  @override
  String get displayName => 'Test catalogue';
  Song song(String id, {String artist = 'Singer'}) => Song(
    id: id,
    title: 'Artist song $id',
    artist: artist,
    kind: 'audio',
    providerId: this.id,
    sourceId: id,
    url: '',
  );
  @override
  Future<List<Song>> searchSongs(
    String query, {
    int limit = 20,
    int page = 1,
  }) async {
    pages.add(page);
    if (page == 1) await firstPage?.future;
    if (failPage == page) {
      failPage = null;
      throw StateError('Offline');
    }
    if (page == 2) await secondPage?.future;
    if (pageSongs != null) return pageSongs![page] ?? [];
    if (repeatPage) return [song('a'), song('b')];
    return switch (page) {
      1 => [song('a'), song('b'), song('unrelated', artist: 'Other singer')],
      2 => [song('b'), song('c')],
      _ => [],
    };
  }
}

void main() {
  testWidgets(
    'artist songs show only a quiet loading row until the catalogue answers',
    (tester) async {
      SharedPreferences.setMockInitialValues({});
      final pending = Completer<void>();
      final provider = _ArtistProvider()..firstPage = pending;
      final music = MusicController(
        await SharedPreferences.getInstance(),
        player: PlaybackTestPlayer(),
        musicProvider: provider,
      );
      await tester.pumpWidget(
        ChangeNotifierProvider.value(
          value: music,
          child: MaterialApp(
            home: ArtistAlbumScreen(song: provider.song('seed')),
          ),
        ),
      );
      await tester.pump();
      await tester.pump();
      expect(find.text('Artist song a'), findsNothing);
      expect(find.byKey(const ValueKey('artist-loading')), findsOneWidget);
      expect(find.byType(LinearProgressIndicator), findsNothing);
      expect(find.byType(CircularProgressIndicator), findsNothing);
      pending.complete();
      await tester.pumpAndSettle();
      expect(find.text('Artist song a'), findsOneWidget);
      expect(provider.pages, [1, 2, 3]);
      await tester.pumpWidget(const SizedBox.shrink());
      music.dispose();
    },
  );
  testWidgets(
    'artist songs paginate beyond first results and keep existing songs on failure',
    (tester) async {
      SharedPreferences.setMockInitialValues({});
      final provider = _ArtistProvider()..failPage = 2;
      final music = MusicController(
        await SharedPreferences.getInstance(),
        player: PlaybackTestPlayer(),
        musicProvider: provider,
      );
      await tester.pumpWidget(
        ChangeNotifierProvider.value(
          value: music,
          child: MaterialApp(
            theme: NexMusic.theme(Brightness.light),
            home: ArtistAlbumScreen(song: provider.song('seed')),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Artist song a'), findsOneWidget);
      expect(find.text('Artist song unrelated'), findsNothing);
      expect(find.text('Artist song a'), findsOneWidget);
      expect(find.textContaining('Tap to retry'), findsOneWidget);
      await tester.tap(find.textContaining('Tap to retry'));
      await tester.pumpAndSettle();
      expect(find.text('Artist song c'), findsOneWidget);
      expect(find.text('Artist song b'), findsOneWidget);
      expect(find.text('Load more songs'), findsNothing);
      expect(provider.pages, [1, 2, 2, 3]);
      await tester.pumpWidget(const SizedBox.shrink());
      music.dispose();
    },
  );

  testWidgets(
    'opening an artist automatically loads every page without scrolling or displaying counts',
    (tester) async {
      SharedPreferences.setMockInitialValues({});
      final provider = _ArtistProvider();
      final music = MusicController(
        await SharedPreferences.getInstance(),
        player: PlaybackTestPlayer(),
        musicProvider: provider,
      );
      await tester.pumpWidget(
        ChangeNotifierProvider.value(
          value: music,
          child: MaterialApp(
            home: ArtistAlbumScreen(song: provider.song('seed')),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(provider.pages, [1, 2, 3]);
      expect(find.text('Artist song a'), findsOneWidget);
      expect(find.text('Artist song b'), findsOneWidget);
      expect(find.text('Artist song c'), findsOneWidget);
      expect(find.text('Artist song unrelated'), findsNothing);
      expect(find.text('Load more songs'), findsNothing);
      expect(find.textContaining(RegExp(r'^\d+ songs')), findsNothing);
      expect(find.byType(LinearProgressIndicator), findsNothing);
      expect(find.byKey(const ValueKey('artist-loading')), findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());
      music.dispose();
    },
  );

  testWidgets('repeated provider pages stop automatic loading', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final provider = _ArtistProvider()..repeatPage = true;
    final music = MusicController(
      await SharedPreferences.getInstance(),
      player: PlaybackTestPlayer(),
      musicProvider: provider,
    );
    await tester.pumpWidget(
      ChangeNotifierProvider.value(
        value: music,
        child: MaterialApp(
          home: ArtistAlbumScreen(song: provider.song('seed')),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(provider.pages, [1, 2]);
    expect(find.text('Artist song a'), findsOneWidget);
    expect(find.byType(LinearProgressIndicator), findsNothing);
    expect(find.byKey(const ValueKey('artist-loading')), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
    music.dispose();
  });

  testWidgets(
    'leaving the artist page stops pagination after an in-flight request',
    (tester) async {
      SharedPreferences.setMockInitialValues({});
      final pending = Completer<void>();
      final provider = _ArtistProvider()..secondPage = pending;
      final music = MusicController(
        await SharedPreferences.getInstance(),
        player: PlaybackTestPlayer(),
        musicProvider: provider,
      );
      await tester.pumpWidget(
        ChangeNotifierProvider.value(
          value: music,
          child: MaterialApp(
            home: ArtistAlbumScreen(song: provider.song('seed')),
          ),
        ),
      );
      await tester.pump();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 1));
      expect(find.text('Artist song a'), findsOneWidget);
      expect(provider.pages, [1, 2]);
      await tester.pumpWidget(const SizedBox.shrink());
      pending.complete();
      await tester.pump();
      await tester.pump();
      expect(provider.pages, [1, 2]);
      expect(tester.takeException(), isNull);
      music.dispose();
    },
  );

  testWidgets('later pages append without moving visible artist rows', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    final laterPage = Completer<void>();
    final provider = _ArtistProvider()..secondPage = laterPage;
    final original = [for (var i = 0; i < 20; i++) provider.song('a$i')];
    provider.pageSongs = {
      1: original,
      2: [
        original[8],
        original[8].copyWith(id: 'duplicate-a8'),
        provider.song('next-page'),
        provider.song('another-page'),
      ],
    };
    final music = MusicController(
      await SharedPreferences.getInstance(),
      player: PlaybackTestPlayer(),
      musicProvider: provider,
    );
    await tester.pumpWidget(
      ChangeNotifierProvider.value(
        value: music,
        child: MaterialApp(
          home: ArtistAlbumScreen(song: provider.song('seed')),
        ),
      ),
    );
    await tester.pump();
    await tester.pump();
    final list = find.byKey(const ValueKey('artist-tracks'));
    final scroll = tester.state<ScrollableState>(
      find.descendant(of: list, matching: find.byType(Scrollable)),
    );
    scroll.position.jumpTo(400);
    await tester.pump();
    final anchor = find.byKey(const ValueKey('artist-track:a8'));
    final anchorElement = tester.element(anchor);
    final anchorBounds = tester.getRect(anchor);
    // The next page is requested after a short yield to rendering.
    await tester.pump(const Duration(milliseconds: 1));
    expect(provider.pages, [1, 2]);
    expect(tester.getRect(anchor), anchorBounds);

    laterPage.complete();
    await tester.pumpAndSettle();
    expect(scroll.position.pixels, 400);
    expect(tester.getRect(anchor), anchorBounds);
    expect(tester.element(anchor), same(anchorElement));
    expect(find.text('Artist song a8'), findsOneWidget);
    expect(provider.pages, [1, 2, 3]);

    scroll.position.jumpTo(scroll.position.maxScrollExtent);
    await tester.pumpAndSettle();
    final oldLast = tester.getTopLeft(find.text('Artist song a19')).dy;
    final next = tester.getTopLeft(find.text('Artist song next-page')).dy;
    final finalTrack = tester
        .getTopLeft(find.text('Artist song another-page'))
        .dy;
    expect(oldLast, lessThan(next));
    expect(next, lessThan(finalTrack));
    expect(find.byKey(const ValueKey('artist-loading')), findsNothing);
    expect(find.byType(LinearProgressIndicator), findsNothing);
    expect(find.byType(CircularProgressIndicator), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
    music.dispose();
  });
}
