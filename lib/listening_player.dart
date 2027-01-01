import 'dart:async';
import 'dart:math' as math;
import 'package:flutter/foundation.dart';
import 'package:just_audio/just_audio.dart';
import 'listening_models.dart';
import 'music_data.dart';

typedef MusicSourceResolver = Future<AudioSource> Function(Song song);

/// What [ListeningPlayer.repairSource] found for a song whose audio failed
/// to load: nothing to do, another source to resolve, or a file that is gone.
enum SourceRepair { none, replaced, missing }

/// A player tuned for quick track changes. Playback starts once one second
/// is buffered instead of ExoPlayer's default 2.5 seconds. Android sends the
/// provider request headers itself rather than streaming every byte through
/// just_audio's local proxy on the UI isolate.
AudioPlayer createMusicPlayer({bool handleAudioSessionActivation = true}) =>
    AudioPlayer(
      handleAudioSessionActivation: handleAudioSessionActivation,
      useProxyForRequestHeaders:
          kIsWeb || defaultTargetPlatform != TargetPlatform.android,
      audioLoadConfiguration: const AudioLoadConfiguration(
        androidLoadControl: AndroidLoadControl(
          bufferForPlaybackDuration: Duration(seconds: 1),
        ),
      ),
    );

/// Owns actual playback, preloading, transitions and traversal independently of UI.
class ListeningPlayer extends ChangeNotifier {
  ListeningPlayer({
    required this._player,
    required this.resolve,
    required this.settings,
    required this.onTrack,
    required this.onListening,
    required this.onError,
    this.onPlayerChanged,
    this.onQueueSaved,
    this.onQueueEnd,
    this.onAudioSession,
    this.canPlay,
    this.repairSource,
    AudioPlayer Function()? standbyPlayerFactory,
  }) : _createStandbyPlayer =
           standbyPlayerFactory ??
           (() => createMusicPlayer(handleAudioSessionActivation: false)) {
    _attach();
    _clock = Timer.periodic(const Duration(milliseconds: 500), (_) => _tick());
  }
  AudioPlayer _player;
  final AudioPlayer Function() _createStandbyPlayer;
  AudioPlayer get player => _player;
  final MusicSourceResolver resolve;
  final ListeningSettings Function() settings;
  final void Function(Song song) onTrack;
  final void Function(Song song, int ms, {bool skipped, bool completed})
  onListening;
  final void Function(String message) onError;
  final void Function(AudioPlayer player)? onPlayerChanged;
  final void Function()? onQueueSaved;
  final Future<void> Function()? onQueueEnd;
  final void Function(int)? onAudioSession;
  final bool Function(Song)? canPlay;

  /// Asked once when a song's audio fails to load. [SourceRepair.replaced]
  /// resolves the song again and retries within the same switch.
  final Future<SourceRepair> Function(Song song)? repairSource;

  /// Songs whose last load failed because their file is gone.
  final _missing = <String>{};
  bool _allowed(Song song) => canPlay?.call(song) ?? true;
  final ListeningQueue queue = ListeningQueue();
  final ValueNotifier<Duration> position = ValueNotifier(Duration.zero);
  Duration restoredPosition = Duration.zero;

  /// The song [restoredPosition] belongs to; another song starts at zero.
  /// Null applies the position to whichever song resumes.
  String? restoredSongId;
  final List<StreamSubscription<dynamic>> _subs = [];
  Timer? _clock;
  DateTime? sleepAt;
  bool sleepAfterTrack = false, sleepFade = true;
  double speed = 1;
  double _volume = 1, _fadeProgress = 0;
  double get volume => _volume;

  double get _sleepGain {
    final remaining = sleepAt?.difference(DateTime.now());
    if (!sleepFade || remaining == null) return 1;
    return (remaining.inMilliseconds / 5000).clamp(0.0, 1.0);
  }

  bool _disposed = false,
      _preparing = false,
      _fading = false,
      _advancing = false,
      _recovering = false,
      _playRequested = false;
  final _recoveryAttempts = <String, int>{};
  int _generation = 0, _listened = 0;
  int? _manualGeneration;
  Song? _requested;
  bool _reloadNeeded = false;
  Future<void> _nativeEdits = Future.value();
  Completer<void>? _advanceDone;
  DateTime _lastTick = DateTime.now();
  AudioPlayer? _standby;
  StreamSubscription<PlayerException>? _standbyErrors;
  String? _preparedId;
  final _sources = <String, ({DateTime at, AudioSource source})>{};
  final _resolving = <String, Future<AudioSource>>{};
  int _sourceEpoch = 0;
  bool get playing => _player.playing;

  /// Playing as the listener sees it: a manual change that will start audio
  /// counts as playing while its source loads, so play/pause icons do not
  /// flicker through the switch.
  bool get willPlay =>
      _manualGeneration != null ? _playRequested : _player.playing;

  /// The song a manual change is loading. Players show it at once, while
  /// [queue] keeps the song that is audible until the switch succeeds.
  Song? get requested => _manualGeneration == null ? null : _requested;
  bool get loading =>
      _manualGeneration != null ||
      _player.processingState == ProcessingState.loading ||
      _player.processingState == ProcessingState.buffering;
  Duration get duration => _player.duration ?? Duration.zero;
  bool get hasSleepTimer => sleepAt != null || sleepAfterTrack;
  Duration? get sleepRemaining => sleepAt?.difference(DateTime.now());

  void _attach() {
    final attached = _player;
    for (final sub in _subs) {
      unawaited(sub.cancel());
    }
    _subs.clear();
    _subs.add(
      _player.androidAudioSessionIdStream.listen((id) {
        if (!_disposed && id != null) onAudioSession?.call(id);
      }),
    );
    _subs.add(
      _player.playerStateStream.listen((state) {
        if (_disposed || attached != _player) return;
        notifyListeners();
        _advanceIfCompleted();
      }),
    );
    _subs.add(
      _player.positionStream.listen((value) {
        if (!_disposed) position.value = value;
      }),
    );
    _subs.add(
      _player.durationStream.listen((_) {
        if (!_disposed) notifyListeners();
      }),
    );
    _subs.add(
      _player.currentIndexStream.listen((_) {
        if (_disposed || _manualGeneration != null) return;
        final tag = _player.sequenceState.currentSource?.tag;
        if (tag is Song && tag.id != queue.currentId) {
          if (!_allowed(tag)) {
            unawaited(applyFilter(stopCurrent: true));
            return;
          }
          if (sleepAfterTrack) {
            clearSleep();
            unawaited(pause());
            return;
          }
          _flush(completed: true);
          queue.select(tag);
          _preparedId = null;
          onTrack(tag);
          onQueueSaved?.call();
          notifyListeners();
          unawaited(_prepareNext());
        }
      }),
    );
    _subs.add(
      _player.errorStream.listen((error) {
        if (!_disposed && attached == _player && _manualGeneration == null) {
          unawaited(_recoverPlayback(attached, _generation));
        }
      }),
    );
  }

  void _advanceIfCompleted() {
    if (_disposed ||
        !_player.playing ||
        _player.processingState != ProcessingState.completed ||
        _manualGeneration != null ||
        _fading ||
        _advancing) {
      return;
    }
    if (sleepAfterTrack) {
      clearSleep();
      unawaited(pause());
    } else {
      unawaited(next(completed: true));
    }
  }

  // play() completes when audio ends, so awaiting it would block transport
  // controls. Always consume errors from that long-running future.
  Future<void> _startPlayer(AudioPlayer player, int generation) async {
    try {
      await player.play();
    } on PlayerInterruptedException {
      // A newer source, pause or stop owns the transport now.
    } catch (_) {
      await Future<void>.delayed(Duration.zero);
      if (!_disposed && generation == _generation && player == _player) {
        await _recoverPlayback(player, generation);
      } else if (!_disposed &&
          generation == _generation &&
          player == _standby) {
        await _discardFailedStandby(player, generation);
      }
    }
  }

  void _cancelStandbyErrors() {
    unawaited(_standbyErrors?.cancel());
    _standbyErrors = null;
  }

  Future<void> _discardFailedStandby(AudioPlayer failed, int generation) async {
    if (_disposed || generation != _generation || failed != _standby) return;
    _cancelStandbyErrors();
    _sources.remove(_preparedId);
    _fading = false;
    _fadeProgress = 0;
    _preparedId = null;
    _standby = null;
    await failed.dispose();
    if (_disposed || generation != _generation) return;
    await _player.setVolume(_volume * _sleepGain);
    _advanceIfCompleted();
  }

  Future<void> _recoverPlayback(AudioPlayer failed, int generation) async {
    if (_disposed ||
        _recovering ||
        !_playRequested ||
        generation != _generation ||
        failed != _player ||
        _manualGeneration != null) {
      return;
    }
    final song = queue.current;
    if (song == null) return;
    _recovering = true;
    try {
      final attempt = _recoveryAttempts.update(
        song.id,
        (n) => n + 1,
        ifAbsent: () => 1,
      );
      if (attempt <= 1) {
        final at = failed.position;
        _reloadNeeded = true;
        _sources.remove(song.id);
        _resolving.remove(song.id);
        ++_sourceEpoch;
        final retryGeneration = _generation + 1;
        if (await play(song, initialPosition: at)) return;
        if (_disposed || !_playRequested || retryGeneration != _generation) {
          return;
        }
      }
      onError('This track is unavailable. Trying the next queued song.');
      await _advance(completed: true, skipCurrent: true);
    } finally {
      _recovering = false;
    }
  }

  Future<AudioSource> _source(Song song) async {
    // Provider links stay valid for hours. A link that has gone stale fails
    // like any network error and is resolved again by _recoverPlayback, so
    // adjacent songs resolved when a track starts still switch instantly
    // after it has played for a few minutes.
    final cached = _sources[song.id];
    if (cached != null &&
        DateTime.now().difference(cached.at) < const Duration(minutes: 20)) {
      final source = cached.source;
      return source is UriAudioSource
          ? AudioSource.uri(source.uri, headers: source.headers, tag: song)
          : source;
    }
    final epoch = _sourceEpoch;
    final pending = _resolving.putIfAbsent(song.id, () => resolve(song));
    try {
      final source = await pending;
      if (!_disposed && epoch == _sourceEpoch) {
        _sources[song.id] = (at: DateTime.now(), source: source);
        if (_sources.length > 10) _sources.remove(_sources.keys.first);
      }
      return source is UriAudioSource
          ? AudioSource.uri(source.uri, headers: source.headers, tag: song)
          : source;
    } finally {
      if (identical(_resolving[song.id], pending)) _resolving.remove(song.id);
    }
  }

  /// Resolve both directions before a swipe; the native player also buffers
  /// the next source for gapless playback. Sharing pending work avoids a
  /// second provider request when the user swipes during preparation.
  Future<void> warmAdjacent() async {
    if (_disposed) return;
    await Future.wait([
      for (final song in [
        queue.swipeTarget(next: true),
        queue.swipeTarget(next: false),
      ].whereType<Song>())
        if (_allowed(song))
          _source(song).then<void>((_) {}, onError: (Object _) {}),
    ]);
  }

  void invalidateSources() {
    ++_sourceEpoch;
    _resolving.clear();
    _sources.clear();
    _preparedId = null;
  }

  Future<T> _editSources<T>(Future<T> Function() edit) {
    final operation = _nativeEdits.then((_) => edit());
    _nativeEdits = operation.then<void>(
      (_) {},
      onError: (Object _, StackTrace _) {},
    );
    return operation;
  }

  // Buffering does not invalidate a loaded native playlist. Seeking its
  // prepared item keeps the decoder/buffer instead of pausing and reloading.
  bool get _canReuseSources =>
      !_reloadNeeded &&
      (_player.processingState == ProcessingState.ready ||
          _player.processingState == ProcessingState.buffering);

  Future<bool> play(
    Song song, {
    List<Song>? from,
    Duration initialPosition = Duration.zero,
    bool recordHistory = true,
    bool preservePlaybackState = false,
    bool Function()? isCurrent,
  }) async {
    if (song.isVideo ||
        _disposed ||
        !_allowed(song) ||
        !(isCurrent?.call() ?? true)) {
      return false;
    }
    // A switch still in flight may have paused its outgoing source. A newer
    // swipe keeps the listener's intent instead of that momentary pause.
    final wasPlaying = _manualGeneration != null
        ? _playRequested
        : _player.playing;
    _playRequested = preservePlaybackState ? wasPlaying : true;
    if (!_recovering) _recoveryAttempts.remove(song.id);
    from = from?.where(_allowed).toList();
    final generation = ++_generation;
    bool current() =>
        generation == _generation &&
        !_disposed &&
        _allowed(song) &&
        (isCurrent?.call() ?? true);
    _manualGeneration = generation;
    _requested = song;
    _fading = false;
    notifyListeners();
    Map<String, dynamic>? previousQueue;
    try {
      _cancelStandbyErrors();
      await _standby?.dispose();
      if (!current()) return false;
      _standby = null;
      _preparedId = null;
      final ready = _canReuseSources && from == null
          ? _player.audioSources
                .whereType<UriAudioSource>()
                .where((s) => s.tag is Song && (s.tag as Song).id == song.id)
                .firstOrNull
          : null;
      // A chosen song is shown at once, so the outgoing one stops now rather
      // than playing on under the new title while the source resolves.
      // Swipes keep it: a newer preview may still cancel them.
      if (ready == null && !preservePlaybackState && _player.playing) {
        await _editSources(() async {
          if (current()) await _player.pause();
        });
        if (!current()) return false;
      }
      final source = ready != null
          ? AudioSource.uri(ready.uri, headers: ready.headers, tag: song)
          : await _source(song);
      if (!current()) return false;
      final switched = await _editSources(() async {
        if (!current()) return false;
        final preparedIndex = _canReuseSources && from == null
            ? _player.audioSources.indexWhere(
                (s) =>
                    s is UriAudioSource &&
                    s.tag is Song &&
                    (s.tag as Song).id == song.id,
              )
            : -1;
        await _player.setVolume(_volume * _sleepGain);
        await _player.setSpeed(song.isLongform ? speed : 1);
        if (!current()) return false;
        previousQueue = queue.toJson();
        _flush(
          skipped:
              queue.currentId != null &&
              queue.currentId != song.id &&
              position.value.inSeconds < 30,
        );
        if (from != null || !queue.tracks.any((s) => s.id == song.id)) {
          queue.replace(from ?? [song], song);
        } else {
          queue.select(song, record: recordHistory);
        }
        if (preparedIndex >= 0) {
          await _player.seek(initialPosition, index: preparedIndex);
        } else {
          await _player.pause();
          try {
            await _player.setAudioSources([
              source,
            ], initialPosition: initialPosition);
          } on PlayerInterruptedException {
            rethrow;
          } catch (_) {
            // Retried here, not by calling play again, so the switch keeps
            // its generation and queue snapshot.
            final repaired = current() ? await _repairedSource(song) : null;
            if (repaired == null || !current()) rethrow;
            await _player.setAudioSources([
              repaired,
            ], initialPosition: initialPosition);
          }
        }
        if (!current()) return false;
        await _player.setLoopMode(
          queue.repeat == MusicRepeat.one ? LoopMode.one : LoopMode.off,
        );
        if (!current()) return false;
        onTrack(song);
        _reloadNeeded = false;
        onQueueSaved?.call();
        if (!current()) return false;
        if (_playRequested && !_player.playing) {
          unawaited(_startPlayer(_player, generation));
        }
        return true;
      });
      if (switched) {
        unawaited(_prepareNext());
        unawaited(warmAdjacent());
      } else if (generation == _generation && !_disposed) {
        await _restoreAfterFailedSwitch(generation, previousQueue);
      }
      return switched;
    } on PlayerInterruptedException {
      if (generation == _generation && !_disposed) {
        await _restoreAfterFailedSwitch(generation, previousQueue);
        if (isCurrent?.call() ?? true) {
          onError('Track change was interrupted. Please swipe again.');
        }
      }
      return false;
    } catch (_) {
      if (generation == _generation && !_disposed) {
        await _restoreAfterFailedSwitch(generation, previousQueue);
        final missing = _missing.remove(song.id);
        if (isCurrent?.call() ?? true) {
          onError(
            missing
                ? 'This song\'s file was removed from the Library, and it was not found on JioSaavn.'
                : 'This track could not play. Check the connection or local file, then retry.',
          );
        }
      }
      return false;
    } finally {
      final ownedLoading = _manualGeneration == generation;
      if (ownedLoading) _manualGeneration = null;
      if (!_disposed && (ownedLoading || generation == _generation)) {
        notifyListeners();
        _advanceIfCompleted();
      }
    }
  }

  /// Another source for [song] after its audio failed to load, when
  /// [repairSource] finds one.
  Future<AudioSource?> _repairedSource(Song song) async {
    final repair = repairSource;
    if (repair == null) return null;
    SourceRepair result;
    try {
      result = await repair(song);
    } catch (_) {
      return null;
    }
    if (result == SourceRepair.missing) _missing.add(song.id);
    if (result != SourceRepair.replaced || _disposed) return null;
    _sources.remove(song.id);
    _resolving.remove(song.id);
    return _source(song);
  }

  Future<void> _restoreAfterFailedSwitch(
    int generation,
    Map<String, dynamic>? snapshot,
  ) async {
    if (snapshot == null) return;
    queue.restore(snapshot);
    _reloadNeeded = true;
    await _editSources(() async {
      if (!_disposed && generation == _generation) await _player.pause();
    });
  }

  /// A confirmed manual step that preserves the transport state. A newer
  /// preview can invalidate a pending source lookup before it changes audio.
  Future<bool> swipeTo(
    Song song, {
    required bool backwards,
    bool Function()? isCurrent,
  }) async {
    await _advanceDone?.future;
    if (_disposed ||
        !_allowed(song) ||
        !(isCurrent?.call() ?? true) ||
        song.id == queue.currentId ||
        !queue.tracks.any((s) => s.id == song.id)) {
      return false;
    }
    final history = List<String>.of(queue.history);
    final switched = await play(
      song,
      recordHistory: !backwards,
      preservePlaybackState: true,
      isCurrent: isCurrent,
    );
    if (switched && backwards) {
      final previousIndex = history.lastIndexOf(song.id);
      queue.history
        ..clear()
        ..addAll(
          previousIndex >= 0 ? history.take(previousIndex + 1) : [song.id],
        );
      onQueueSaved?.call();
    }
    return switched;
  }

  Future<void> _prepareNext() async {
    final next = queue.peekNext(completed: true);
    if (_disposed ||
        _preparing ||
        sleepAfterTrack ||
        queue.repeat == MusicRepeat.one ||
        next == null ||
        !_allowed(next) ||
        next.id == _preparedId ||
        next.isLongform ||
        queue.current?.isLongform == true) {
      return;
    }
    _preparing = true;
    final generation = _generation;
    AudioPlayer? preparingStandby;
    try {
      final source = await _source(next);
      if (generation != _generation ||
          _disposed ||
          !_allowed(next) ||
          queue.peekNext(completed: true)?.id != next.id) {
        return;
      }
      if (settings().crossfade > 0) {
        final standby = preparingStandby = _createStandbyPlayer();
        await standby.setVolume(0);
        await standby.setAudioSource(source);
        if (generation != _generation || _disposed) {
          return;
        }
        _cancelStandbyErrors();
        await _standby?.dispose();
        _standby = standby;
        preparingStandby = null;
        _preparedId = next.id;
        _standbyErrors = standby.errorStream.listen((_) {
          unawaited(_discardFailedStandby(standby, _generation));
        });
      } else if (settings().gapless) {
        // Native playlist transitions happen without waiting on Dart/network.
        await _editSources(() async {
          if (generation != _generation || _disposed || !_allowed(next)) return;
          final nextIndex = (_player.currentIndex ?? 0) + 1;
          final existing = _player.audioSources.elementAtOrNull(nextIndex);
          if (existing is! UriAudioSource ||
              existing.tag is! Song ||
              (existing.tag as Song).id != next.id) {
            while (_player.audioSources.length > nextIndex) {
              await _player.removeAudioSourceAt(
                _player.audioSources.length - 1,
              );
            }
            if (generation != _generation || _disposed || !_allowed(next)) {
              return;
            }
            await _player.addAudioSource(source);
          }
          if (generation == _generation && !_disposed) _preparedId = next.id;
        });
      }
    } catch (_) {
      /* Playback remains usable when preload fails. */
    } finally {
      await preparingStandby?.dispose();
      _preparing = false;
      if (generation != _generation && !_disposed) unawaited(_prepareNext());
    }
  }

  Future<void> queueChanged() async {
    if (_disposed) return;
    ++_generation;
    _fading = false;
    await _player.setVolume(_volume * _sleepGain);
    _preparedId = null;
    _cancelStandbyErrors();
    await _standby?.dispose();
    _standby = null;
    await _editSources(() async {
      if (_disposed) return;
      final currentIndex = _player.currentIndex ?? 0;
      while (_player.audioSources.length > currentIndex + 1) {
        await _player.removeAudioSourceAt(_player.audioSources.length - 1);
      }
    });
    onQueueSaved?.call();
    notifyListeners();
    unawaited(_prepareNext());
  }

  /// Invalidates native preloads and crossfades when language choices change.
  /// An excluded current song stops immediately; the next start is explicit.
  Future<void> applyFilter({bool stopCurrent = false}) async {
    if (_disposed) return;
    final current = queue.current;
    final excluded = stopCurrent || (current != null && !_allowed(current));
    queue.retainWhere(_allowed);
    if (excluded) {
      // Do not display a replacement as if its audio were already loaded.
      queue.currentId = null;
      await stop();
      if (_disposed) return;
      position.value = Duration.zero;
      restoredPosition = Duration.zero;
    }
    await queueChanged();
  }

  Future<void> next({bool completed = false}) => _advance(completed: completed);

  Future<void> _advance({
    bool completed = false,
    bool skipCurrent = false,
  }) async {
    if (_advancing || _disposed) return;
    _advancing = true;
    final advancing = _advanceDone = Completer<void>();
    final generation = _generation;
    final originalQueue = queue.toJson();
    try {
      queue.retainWhere(_allowed);
      if (queue.peekNext(completed: completed && !skipCurrent) == null &&
          settings().autoplay) {
        try {
          await onQueueEnd?.call();
        } catch (_) {
          onError('Could not load more tracks. Your queue is saved.');
        }
      }
      if (_disposed || generation != _generation) return;
      var song = queue.peekNext(completed: completed && !skipCurrent);
      _flush(completed: completed);
      final attempted = <String>{
        if (skipCurrent && queue.currentId != null) queue.currentId!,
      };
      while (song != null && attempted.add(song.id)) {
        final expectedGeneration = _generation + 1;
        if (await play(song)) return;
        if (_disposed || _generation != expectedGeneration) return;
        if (!completed) return;
        // Failed automatic starts must not trap the queue on an unavailable
        // source. Each queued song is tried at most once per advance.
        queue.select(song, record: false);
        song = queue.peekNext();
      }
      if (attempted.isNotEmpty) queue.restore(originalQueue);
      await pause();
    } finally {
      _advancing = false;
      if (identical(_advanceDone, advancing)) _advanceDone = null;
      advancing.complete();
      _advanceIfCompleted();
    }
  }

  Future<void> previous({bool restartCurrent = true}) async {
    if (_disposed || _advancing) return;
    queue.retainWhere(_allowed);
    if (restartCurrent && position.value.inSeconds > 4) {
      await seek(Duration.zero);
      return;
    }
    _flush();
    final song = queue.previous();
    if (song != null) await play(song, recordHistory: false);
  }

  Future<void> toggle() async {
    // Pausing while a chosen song loads cancels it instead of restarting the
    // outgoing source.
    if (willPlay) {
      await pause();
    } else {
      await resume();
    }
  }

  Future<void> resume() async {
    if (_player.playing || _disposed) return;
    if (queue.current == null) return;
    if (!_allowed(queue.current!)) {
      await applyFilter();
      return;
    }
    if (_reloadNeeded ||
        _player.processingState == ProcessingState.idle ||
        _player.processingState == ProcessingState.completed) {
      await play(
        queue.current!,
        initialPosition:
            _player.processingState == ProcessingState.completed ||
                (restoredSongId != null && queue.currentId != restoredSongId)
            ? Duration.zero
            : restoredPosition,
      );
    } else {
      _playRequested = true;
      unawaited(_startPlayer(_player, _generation));
    }
  }

  Future<void> pause() async {
    if (_disposed) return;
    ++_generation;
    _playRequested = false;
    _manualGeneration = null;
    _fading = false;
    _fadeProgress = 0;
    _flush();
    await _player.pause();
    await _standby?.pause();
    await _standby?.seek(Duration.zero);
    await _standby?.setVolume(0);
    await _player.setVolume(_volume * _sleepGain);
    if (!_disposed) notifyListeners();
  }

  Future<void> stop() async {
    ++_generation;
    // Play after a stop (notification Close, app swiped away) continues
    // where the song was, not where it was when the app started.
    if (queue.current != null) {
      restoredPosition = _player.position;
      restoredSongId = queue.currentId;
    }
    _playRequested = false;
    _fading = false;
    _fadeProgress = 0;
    _manualGeneration = null;
    _flush();
    clearSleep();
    _cancelStandbyErrors();
    await _standby?.dispose();
    _standby = null;
    await _player.stop();
    _preparedId = null;
  }

  Future<void> seek(Duration value) => _player.seek(value);

  /// User volume is independent of the temporary crossfade/sleep envelopes.
  Future<void> setVolume(double value) async {
    if (_disposed || !value.isFinite) return;
    _volume = value.clamp(0.0, 1.0);
    notifyListeners();
    final gain = _volume * _sleepGain;
    await _player.setVolume(gain * (_fading ? 1 - _fadeProgress : 1));
    if (_fading) await _standby?.setVolume(gain * _fadeProgress);
  }

  Future<void> setSpeed(double value) async {
    speed = value.clamp(0.5, 2.5);
    await _player.setSpeed(speed);
    notifyListeners();
  }

  Future<void> setRepeat(MusicRepeat value) async {
    queue.repeat = value;
    await _player.setLoopMode(
      value == MusicRepeat.one ? LoopMode.one : LoopMode.off,
    );
    await queueChanged();
  }

  void setSleep(
    Duration? duration, {
    bool afterTrack = false,
    bool fade = true,
  }) {
    sleepAfterTrack = afterTrack;
    sleepFade = fade;
    sleepAt = duration == null ? null : DateTime.now().add(duration);
    if (afterTrack) unawaited(queueChanged());
    notifyListeners();
  }

  void clearSleep() {
    sleepAt = null;
    sleepAfterTrack = false;
    if (!_disposed) unawaited(_player.setVolume(_volume));
    if (!_disposed) notifyListeners();
  }

  void _flush({bool skipped = false, bool completed = false}) {
    final song = queue.current;
    if (song != null && (_listened > 0 || skipped || completed)) {
      onListening(
        song,
        _listened.clamp(0, 30000),
        skipped: skipped,
        completed: completed,
      );
    }
    _listened = 0;
  }

  void _tick() {
    if (_disposed) return;
    final now = DateTime.now(),
        elapsed = DateTime.now().difference(_lastTick).inMilliseconds;
    _lastTick = now;
    if (_player.playing && _player.processingState == ProcessingState.ready) {
      _listened += elapsed.clamp(0, 1500);
      if (_listened >= 10000) _flush();
    }
    final remaining = sleepAt?.difference(now);
    if (remaining != null) {
      if (remaining.isNegative) {
        clearSleep();
        unawaited(pause().then((_) => _player.setVolume(_volume)));
      } else if (sleepFade &&
          remaining.inMilliseconds < 5000 &&
          _player.playing) {
        unawaited(_player.setVolume(_volume * _sleepGain));
      }
      notifyListeners();
    }
    if (!_fading &&
        _preparedId != null &&
        _standby != null &&
        _player.playing &&
        settings().crossfade > 0 &&
        !hasSleepTimer) {
      final left = duration - position.value;
      if (duration > Duration.zero &&
          left <= Duration(seconds: settings().crossfade) &&
          left > Duration.zero) {
        unawaited(_crossfade(left));
      }
    }
  }

  Future<void> _crossfade(Duration left) async {
    final incoming = _standby, next = queue.peekNext(completed: true);
    if (incoming == null ||
        next == null ||
        !_allowed(next) ||
        incoming.processingState != ProcessingState.ready) {
      return;
    }
    _fading = true;
    _fadeProgress = 0;
    final generation = _generation, outgoing = _player;
    unawaited(_startPlayer(incoming, generation));
    final steps = math.max(1, left.inMilliseconds ~/ 50);
    for (var i = 1; i <= steps; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
      if (_disposed || generation != _generation || !_fading) return;
      if (!outgoing.playing) {
        if (outgoing.processingState == ProcessingState.completed) {
          if (incoming.playing) {
            await _finishCrossfade(outgoing, incoming, next, generation);
          } else {
            // The completion event was suppressed while fading. If the
            // preloaded player also failed to start, use the normal queue
            // transition so the track-end event is not lost.
            _fading = false;
            _fadeProgress = 0;
            await outgoing.setVolume(_volume);
            unawaited(this.next(completed: true));
          }
          return;
        }
        await incoming.pause();
        await incoming.seek(Duration.zero);
        await incoming.setVolume(0);
        await outgoing.setVolume(_volume);
        _fading = false;
        _fadeProgress = 0;
        return;
      }
      _fadeProgress = i / steps;
      await outgoing.setVolume(_volume * (1 - _fadeProgress));
      await incoming.setVolume(_volume * _fadeProgress);
    }
    if (_disposed || generation != _generation) return;
    await _finishCrossfade(outgoing, incoming, next, generation);
  }

  Future<void> _finishCrossfade(
    AudioPlayer outgoing,
    AudioPlayer incoming,
    Song next,
    int generation,
  ) async {
    if (_disposed || generation != _generation) return;
    await incoming.setVolume(_volume * _sleepGain);
    if (_disposed || generation != _generation || !_fading) return;
    _flush(completed: true);
    _player = incoming;
    _cancelStandbyErrors();
    _standby = null;
    _preparedId = null;
    queue.select(next);
    onPlayerChanged?.call(incoming);
    _fading = false;
    _fadeProgress = 0;
    _attach();
    onTrack(next);
    onQueueSaved?.call();
    await outgoing.dispose();
    if (_disposed || generation != _generation || _player != incoming) return;
    notifyListeners();
    if (incoming.processingState == ProcessingState.completed) {
      unawaited(this.next(completed: true));
      return;
    }
    unawaited(_prepareNext());
  }

  @override
  void dispose() {
    _flush();
    _disposed = true;
    ++_generation;
    _clock?.cancel();
    _cancelStandbyErrors();
    for (final sub in _subs) {
      unawaited(sub.cancel());
    }
    unawaited(_standby?.dispose());
    unawaited(_player.dispose());
    position.dispose();
    super.dispose();
  }
}
