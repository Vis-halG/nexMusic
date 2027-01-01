part of 'music_ui.dart';

class DiscoveryTools extends StatelessWidget {
  const DiscoveryTools({super.key});
  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
    child: Wrap(
      spacing: 8,
      runSpacing: 8,
      children: [
        ActionChip(
          avatar: const Icon(Icons.swipe_up, size: 18),
          label: const Text('Music previews'),
          onPressed: () => _push(context, const MusicPreviewsScreen()),
        ),
        ActionChip(
          avatar: const Icon(Icons.explore_outlined, size: 18),
          label: const Text('Moods & languages'),
          onPressed: () => _push(context, const MusicDiscoveryScreen()),
        ),
        ActionChip(
          avatar: const Icon(Icons.auto_awesome, size: 18),
          label: const Text('Create a mix'),
          onPressed: () =>
              _push(context, const MusicDiscoveryScreen(prompt: true)),
        ),
        ActionChip(
          avatar: const Icon(Icons.mic, size: 18),
          label: const Text('Identify a song'),
          onPressed: () => _push(context, const RecognitionScreen()),
        ),
      ],
    ),
  );
}

class MusicDiscoveryScreen extends StatefulWidget {
  const MusicDiscoveryScreen({super.key, this.prompt = false});
  final bool prompt;
  @override
  State<MusicDiscoveryScreen> createState() => _MusicDiscoveryScreenState();
}

class _MusicDiscoveryScreenState extends State<MusicDiscoveryScreen> {
  final input = TextEditingController();
  List<Song> tracks = [];
  bool busy = false;
  String? error;
  int generation = 0;
  String language = 'Any', mood = 'Any';
  String? mixName;
  Future<void> discover() async {
    final request = ++generation, music = context.read<MusicController>();
    setState(() {
      busy = true;
      error = null;
    });
    try {
      final description = widget.prompt
          ? MusicPrompt.parse(input.text)
          : MusicPrompt(
              '$language $mood music',
              language: language,
              mood: mood,
            );
      final result = await music.discovery.browse(
        query: description.query.replaceAll('Any', '').trim(),
      );
      final ranked = rankDiscovery(
        result.songs,
        accepts: music.personal.accepts,
        recent: music.recentSongs.map((s) => s.id).toSet(),
        language: description.language,
        feedback: Map<String, int>.from(
          music.personal.stats()['feedback'] as Map,
        ),
      ).take(description.limit).toList();
      music.library.rememberSongs(ranked);
      if (!mounted || request != generation) return;
      setState(() {
        tracks = ranked;
        mixName = description.query;
        busy = false;
        error = tracks.isEmpty
            ? 'No tracks found. Try a different mood or description.'
            : null;
      });
    } catch (e) {
      if (mounted && request == generation) {
        setState(() {
          busy = false;
          error = '$e';
        });
      }
    }
  }

  @override
  void initState() {
    super.initState();
    final music = context.read<MusicController>();
    language = music.personal.settings.language;
    mood = music.personal.settings.mood;
    if (!widget.prompt) {
      WidgetsBinding.instance.addPostFrameCallback((_) => discover());
    }
  }

  @override
  void dispose() {
    input.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final music = context.watch<MusicController>();
    final visible = music.visibleSongs(tracks);
    return _SongSelectionScaffold(
      songs: visible,
      appBar: AppBar(
        title: Text(widget.prompt ? 'Create a mix' : 'Discover music'),
      ),
      body: Column(
        children: [
          Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              children: [
                if (widget.prompt)
                  TextField(
                    controller: input,
                    maxLength: 300,
                    decoration: const InputDecoration(
                      hintText: '20 Hindi songs for a rainy night',
                      labelText: 'Describe your playlist',
                    ),
                    onSubmitted: (_) => discover(),
                  )
                else
                  Wrap(
                    spacing: 12,
                    runSpacing: 8,
                    children: [
                      DropdownButton<String>(
                        value: language,
                        items: [
                          for (final value in [
                            'Any',
                            'Hindi',
                            'English',
                            'Punjabi',
                            'Tamil',
                            'Telugu',
                            'Bengali',
                            'Marathi',
                            'Kannada',
                            'Malayalam',
                            'Gujarati',
                            'Bhojpuri',
                          ])
                            DropdownMenuItem(value: value, child: Text(value)),
                        ],
                        onChanged: (v) {
                          if (v != null) {
                            setState(() => language = v);
                            music.setListeningSetting('language', v);
                            discover();
                          }
                        },
                      ),
                      DropdownButton<String>(
                        value: mood,
                        items: [
                          for (final value in [
                            'Any',
                            'Romantic',
                            'Workout',
                            'Party',
                            'Focus',
                            'Sleep',
                            'Sad',
                            'Travel',
                            'Rainy',
                            'Night',
                            'Devotional',
                          ])
                            DropdownMenuItem(value: value, child: Text(value)),
                        ],
                        onChanged: (v) {
                          if (v != null) {
                            setState(() => mood = v);
                            music.setListeningSetting('mood', v);
                            discover();
                          }
                        },
                      ),
                    ],
                  ),
                Wrap(
                  spacing: 8,
                  children: [
                    FilledButton.icon(
                      onPressed: busy ? null : discover,
                      icon: const Icon(Icons.auto_awesome),
                      label: const Text('Find tracks'),
                    ),
                    if (visible.isNotEmpty)
                      OutlinedButton.icon(
                        onPressed: () =>
                            music.play(visible.first, from: visible),
                        icon: const Icon(Icons.play_arrow),
                        label: const Text('Play'),
                      ),
                    if (visible.isNotEmpty)
                      OutlinedButton.icon(
                        onPressed: () => _featureTask(context, () async {
                          final p = music.personal.createPlaylist(
                            (mixName ?? 'My mix').substring(
                              0,
                              (mixName ?? 'My mix').length.clamp(0, 80),
                            ),
                            tracks: visible,
                          );
                          _push(context, PlaylistScreen(id: p.id));
                        }),
                        icon: const Icon(Icons.playlist_add),
                        label: const Text('Save mix'),
                      ),
                  ],
                ),
              ],
            ),
          ),
          // A new mix replaces the list, so its rows load as rows.
          if (error != null)
            Padding(padding: const EdgeInsets.all(16), child: Text(error!)),
          Expanded(
            child: busy
                ? const _SkeletonArea(child: _SongRowsSkeleton(count: 10))
                : ListView.builder(
                    padding: const EdgeInsets.only(bottom: 80),
                    itemCount: visible.length,
                    itemBuilder: (_, i) => _discoveryTile(
                      context,
                      visible[i],
                      visible,
                      explain: true,
                    ),
                  ),
          ),
        ],
      ),
    );
  }
}

Widget _discoveryTile(
  BuildContext context,
  Song song,
  List<Song> tracks, {
  bool explain = false,
}) => Builder(
  builder: (context) {
    final selection = context.watch<SongSelection?>();
    return ListTile(
      selected: selection?.contains(song) ?? false,
      selectedTileColor: NexMusic.violet.withValues(alpha: 0.12),
      leading: _Thumb(
        icon: Icons.music_note,
        imageUrl: song.artworkUrl,
        label: song.title,
      ),
      title: Text(song.title, maxLines: 1, overflow: TextOverflow.ellipsis),
      subtitle: Text(song.artist),
      onTap: () => _openSong(context, song, queue: tracks),
      onLongPress: () => _selectSong(context, song, tracks),
      trailing: selection?.active == true
          ? _songCheckbox(context, song, tracks)
          : PopupMenuButton<String>(
              tooltip: 'Song options',
              itemBuilder: (_) => [
                const PopupMenuItem(
                  value: 'preview',
                  child: Text('Preview 30 seconds'),
                ),
                const PopupMenuItem(value: 'more', child: Text('More options')),
                if (explain)
                  const PopupMenuItem(
                    value: 'reason',
                    child: Text('Why this track?'),
                  ),
              ],
              onSelected: (value) {
                if (value == 'preview') {
                  _previewSong(context, song);
                } else if (value == 'reason') {
                  final music = context.read<MusicController>();
                  final settings = music.personal.settings;
                  final score =
                      (music.personal.stats()['feedback'] as Map)[song.id]
                          as int? ??
                      0;
                  _sheet(
                    context,
                    (_) => [
                      Padding(
                        padding: const EdgeInsets.all(20),
                        child: Text(
                          [
                            'Found in the music catalogue for this search.',
                            if (settings.language != 'Any' &&
                                song.language.toLowerCase() ==
                                    settings.language.toLowerCase())
                              'Matches your ${settings.language} language preference.',
                            if (score > 0)
                              'You have completed this track recently.',
                            if (score < 0)
                              'Recent skips reduce this track’s priority.',
                            if (music.recentSongs.any((s) => s.id == song.id))
                              'Recently played tracks receive a lower priority to reduce repeats.',
                            'Hidden songs and artists are excluded from discovery mixes.',
                          ].join('\n\n'),
                        ),
                      ),
                    ],
                    title: 'Why this track?',
                  );
                } else {
                  _songActions(context, song);
                }
              },
            ),
    );
  },
);

Future<void> _previewSong(BuildContext context, Song song) =>
    _featureTask(context, () async {
      final music = context.read<MusicController>();
      if (!music.allowsSong(song)) return;
      final wasPlaying = music.playing;
      final restoreSong = music.current;
      final restorePosition = music.position;
      await music.pauseAudio();
      final player = AudioPlayer();
      Timer? stop;
      try {
        final url = song.previewUrl.isNotEmpty
            ? song.previewUrl
            : await music.resolvedPlayableUrl(song);
        if (!context.mounted) return;
        await player.setUrl(url, headers: music.audioHeadersFor(song, url));
        unawaited(player.play());
        stop = Timer(const Duration(seconds: 30), () => player.pause());
        if (context.mounted) {
          await showDialog<void>(
            context: context,
            builder: (dialog) => AlertDialog(
              title: Text(song.title),
              content: const Text('30-second preview'),
              actions: [
                TextButton(
                  onPressed: () => Navigator.pop(dialog),
                  child: const Text('Close'),
                ),
              ],
            ),
          );
        }
      } finally {
        stop?.cancel();
        await player.dispose();
        if (wasPlaying && restoreSong?.id == music.current?.id) {
          await music.seek(restorePosition);
          await music.playback.resume();
        }
      }
    });

class ArtistAlbumScreen extends StatefulWidget {
  const ArtistAlbumScreen({super.key, required this.song, this.album = false});
  final Song song;
  final bool album;
  @override
  State<ArtistAlbumScreen> createState() => _ArtistAlbumScreenState();
}

class _ArtistAlbumScreenState extends State<ArtistAlbumScreen> {
  List<Song> tracks = [];
  final _displayedRecordings = MusicRecordingIndex<Song>((song) => song);
  final _seenProviderIds = <String>{};
  bool busy = false, hasMore = true;
  int page = 0, request = 0;
  String? error;

  /// The JioSaavn album this album screen lists; '' when none was found and
  /// the screen searches by name instead. Null until it has been looked up.
  String? _albumId;

  /// A JioSaavn song keeps its own album id. Any other song, or a film named
  /// in a song title, finds the film's album by name.
  Future<String?> _findAlbumId(MusicController music, Song seed) async {
    if (seed.providerId == 'jiosaavn' && seed.albumId.isNotEmpty) {
      return seed.albumId;
    }
    try {
      return await music.catalog.findAlbumId(seed.album) ?? '';
    } catch (_) {
      return null; // Looked up again on retry.
    }
  }

  List<Song> _appendTracks(Iterable<Song> songs) {
    final added = <Song>[];
    for (final song in songs) {
      if (_displayedRecordings.contains(song)) continue;
      _displayedRecordings.add(song);
      added.add(song);
    }
    if (added.isNotEmpty) tracks = [...tracks, ...added];
    return added;
  }

  Future<MusicFeedResult> _artistPage(
    MusicController music,
    Song seed,
    int nextPage, {
    required void Function(List<Song>) onUpdate,
  }) async {
    final result = await music.discovery.browse(
      query: widget.album ? '${seed.album} ${seed.artist}' : seed.artist,
      page: nextPage,
      limit: 50,
      onUpdate: (result) => onUpdate(result.songs),
    );
    return result;
  }

  Future<void> load({bool more = false}) async {
    if (busy || (more && !hasMore)) return;
    final generation = ++request;
    final music = context.read<MusicController>(), seed = widget.song;
    final account = music.personal;
    var nextPage = more ? page + 1 : 1;
    final local = more
        ? <Song>[]
        : widget.album
        ? music.allMusic
              .where(
                (s) =>
                    s.album == seed.album &&
                    (seed.isLocal || s.artist == seed.artist),
              )
              .toList()
        : music.artistCategories
                  .where((a) => a.key == seed.artist.trim().toLowerCase())
                  .firstOrNull
                  ?.tracks ??
              <Song>[];
    setState(() {
      busy = true;
      error = null;
      _appendTracks(local);
    });
    if (!more) _seenProviderIds.clear();
    void publish(List<Song> songs) {
      if (!mounted || generation != request || account != music.personal) {
        return;
      }
      final artist = normalizeMusicText(seed.artist);
      final matching = songs
          .where(
            (song) =>
                !_seenProviderIds.contains(song.id) &&
                (widget.album ||
                    songArtistNames(
                      song,
                    ).any((name) => normalizeMusicText(name) == artist)),
          )
          .toList();
      // Provider callbacks can repeat an entire page. Append only genuinely
      // new recordings so existing rows never move or change identity.
      final added = _appendTracks(matching);
      if (added.isEmpty) return;
      music.library.rememberSongs(added);
      setState(() {});
    }

    try {
      if (widget.album && !seed.isLocal && _albumId == null) {
        _albumId = await _findAlbumId(music, seed);
      }
      while (mounted && generation == request && account == music.personal) {
        final albumId = _albumId ?? '';
        final result = seed.isLocal
            ? const MusicFeedResult([])
            : widget.album && albumId.isNotEmpty
            ? MusicFeedResult(await music.catalog.albumById(albumId))
            : await _artistPage(music, seed, nextPage, onUpdate: publish);
        if (!mounted || generation != request || account != music.personal) {
          return;
        }
        final fresh = result.songs
            .where((s) => !_seenProviderIds.contains(s.id))
            .toList();
        publish(result.songs);
        setState(() {
          if (result.unavailable.isEmpty) {
            _seenProviderIds.addAll(result.songs.map((s) => s.id));
            page = nextPage;
            hasMore = !widget.album && !seed.isLocal && fresh.isNotEmpty;
          } else {
            // Keep this page retryable when one source fails, while showing
            // songs that the other source has already returned.
            hasMore = true;
            error = 'Could not load more tracks. Tap to retry.';
          }
        });
        if (error != null || !hasMore) break;
        nextPage++;
        // Publish each batch and yield to gestures/rendering before the next
        // request, including when the provider result is already cached.
        await Future<void>.delayed(Duration.zero);
      }
    } catch (_) {
      if (mounted && generation == request) {
        setState(() {
          error = 'Could not load more tracks. Tap to retry.';
        });
      }
    } finally {
      if (mounted && generation == request) setState(() => busy = false);
    }
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(load());
    });
  }

  @override
  void dispose() {
    request++;
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final visible = context.watch<MusicController>().visibleSongs(tracks);
    final rowIndices = {
      for (var i = 0; i < visible.length; i++)
        'artist-track:${visible[i].id}': i,
      'artist-footer': visible.length,
    };
    return _SongSelectionScaffold(
      songs: visible,
      appBar: AppBar(
        title: Text(widget.album ? widget.song.album : widget.song.artist),
      ),
      body: Column(
        children: [
          if (widget.album)
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 4, 20, 8),
              child: Align(
                alignment: Alignment.centerLeft,
                child: Text(
                  '${visible.length} songs${hasMore ? ' · more available' : ''}',
                  style: TextStyle(color: _muted(context), fontSize: 12),
                ),
              ),
            ),
          Expanded(
            // The first page loads as song rows; later pages use the quiet
            // footer so the list never jumps while it is being read.
            child: busy && visible.isEmpty && error == null
                ? const _SkeletonArea(
                    child: _SongRowsSkeleton(
                      key: ValueKey('artist-loading'),
                      count: 10,
                    ),
                  )
                : ListView.builder(
                    key: const ValueKey('artist-tracks'),
                    padding: const EdgeInsets.only(bottom: 80),
                    itemCount: visible.length + 1,
                    findChildIndexCallback: (key) =>
                        key is ValueKey<String> ? rowIndices[key.value] : null,
                    itemBuilder: (_, i) {
                      if (i < visible.length) {
                        return KeyedSubtree(
                          key: ValueKey('artist-track:${visible[i].id}'),
                          child: _discoveryTile(context, visible[i], visible),
                        );
                      }
                      // Keep the footer's extent when loading completes, avoiding
                      // a scroll correction while the listener is near the bottom.
                      return SizedBox(
                        key: const ValueKey('artist-footer'),
                        height: 56,
                        child: error != null
                            ? TextButton(
                                onPressed: () => load(more: page > 0),
                                child: Text(error!),
                              )
                            : busy
                            ? const Center(
                                key: ValueKey('artist-loading'),
                                child: _LoadingDots(),
                              )
                            : null,
                      );
                    },
                  ),
          ),
        ],
      ),
      bottomNavigationBar: const MiniPlayer(),
    );
  }
}
