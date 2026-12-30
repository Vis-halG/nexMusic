part of 'music_controller.dart';

extension CloudCleanup on MusicController {
  Future<void> _queueCloudCleanup(Iterable<String> ids) async {
    final owner = uid;
    if (owner == null) return;
    final key = 'user:$owner:cloud_cleanup_v1';
    await _state.setStringList(
      key,
      {...?_state.getStringList(key), ...ids}.toList(),
    );
  }

  Future<void> _flushCloudCleanup() async {
    final account = _auth?.currentUser;
    if (account == null ||
        account.uid != _accountUid ||
        _cleaningCloud ||
        _uploadsDisposed) {
      return;
    }
    final key = 'user:${account.uid}:cloud_cleanup_v1';
    _cleaningCloud = true;
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 15);
    try {
      for (final id in _state.getStringList(key) ?? <String>[]) {
        if (uid != account.uid) break;
        final token = await account.getIdToken();
        if (token == null || uid != account.uid) break;
        final request = await client.postUrl(
          Uri.parse('$pushWorkerUrl/cloudinary/delete'),
        );
        request.headers.set(HttpHeaders.authorizationHeader, 'Bearer $token');
        request.headers.contentType = ContentType.json;
        request.write(jsonEncode({'songId': id}));
        final result = await request.close().timeout(
          const Duration(seconds: 30),
        );
        await result.drain<void>();
        if (result.statusCode == 409) continue;
        if (result.statusCode != 200) break;
        final remaining = _state.getStringList(key) ?? <String>[];
        remaining.remove(id);
        await _state.setStringList(key, remaining);
      }
    } catch (error) {
      debugPrint('Cloud cleanup will retry: $error');
    } finally {
      client.close(force: true);
      _cleaningCloud = false;
      _cloudCleanupTimer?.cancel();
      if (!_uploadsDisposed && uid != null && uid != account.uid) {
        scheduleMicrotask(() => unawaited(_flushCloudCleanup()));
      }
      if (!_uploadsDisposed &&
          uid == account.uid &&
          (_state.getStringList(key)?.isNotEmpty ?? false)) {
        _cloudCleanupTimer = Timer(
          const Duration(minutes: 1),
          () => unawaited(_flushCloudCleanup()),
        );
      }
    }
  }
}
