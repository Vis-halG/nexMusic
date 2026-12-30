part of 'music_controller.dart';

extension LikedUploadActions on MusicController {
  bool _eligibleLikedUpload(Song song) =>
      song.isLocal &&
      !song.isLongform &&
      song.localFolder == 'Imported files' &&
      song.url.startsWith('file:');

  Future<void> _updateLikedUploads(Iterable<Song> songs, bool liked) async {
    if (kIsWeb ||
        uid == null ||
        uid != _accountUid ||
        !personal.settings.flag('autoUploadLikedLocal')) {
      return;
    }
    final key = _accountKey('liked_uploads_v1');
    final pending = {...?_state.getStringList(key)};
    for (final song in songs.where(_eligibleLikedUpload)) {
      if (liked) {
        pending.add(song.id);
      } else {
        pending.remove(song.id);
      }
    }
    await _state.setStringList(key, pending.toList());
    if (liked) unawaited(_drainLikedUploads());
  }

  Future<void> _drainLikedUploads() async {
    if (kIsWeb ||
        _drainingLikedUploads ||
        _uploadsDisposed ||
        _uploadSwitching ||
        uploads.isNotEmpty ||
        uid == null ||
        uid != _accountUid ||
        !personal.settings.flag('autoUploadLikedLocal')) {
      return;
    }
    final account = personal;
    final key = _accountKey('liked_uploads_v1');
    final pending = _state.getStringList(key) ?? [];
    if (pending.isEmpty) return;
    _drainingLikedUploads = true;
    try {
      final items = <UploadItem>[];
      final ids = <String>[];
      for (final id in pending) {
        final song = account.localTracks[id];
        if (song == null || !isLiked(song) || !_eligibleLikedUpload(song)) {
          ids.add(id);
          continue;
        }
        final file = File.fromUri(Uri.parse(song.url));
        if (!await file.exists()) {
          ids.add(id);
          continue;
        }
        final size = await file.length();
        if (size <= 0 ||
            size >= maxUploadBytes ||
            uploadKindFor(file.path) != 'audio') {
          ids.add(id);
          continue;
        }
        items.add(
          UploadItem(
              path: file.path,
              name: path.basename(file.path),
              sizeBytes: size,
              title: song.title,
            )
            ..artist = song.artist
            ..artistRead = true,
        );
        ids.add(id);
      }
      if (account != personal ||
          uid != account.uid ||
          !account.settings.flag('autoUploadLikedLocal')) {
        return;
      }
      if (items.isNotEmpty) {
        const name = 'Liked uploads';
        final category =
            categories.where((c) => c.name == name).firstOrNull ??
            await createCategory(name);
        if (category == null ||
            account != personal ||
            uid != account.uid ||
            uploads.isNotEmpty) {
          return;
        }
        final transfer = startUploads(items, categoryId: category.id);
        if (!items.every(uploads.contains)) return;
        final remaining = (_state.getStringList(key) ?? [])
            .where((id) => !ids.contains(id))
            .toList();
        await _state.setStringList(key, remaining);
        await transfer;
      } else {
        await _state.setStringList(
          key,
          (_state.getStringList(key) ?? [])
              .where((id) => !ids.contains(id))
              .toList(),
        );
      }
    } catch (error) {
      debugPrint('Liked upload queue: $error');
    } finally {
      _drainingLikedUploads = false;
    }
  }
}
