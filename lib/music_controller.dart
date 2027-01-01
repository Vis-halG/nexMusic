import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:audio_service/audio_service.dart'
    show MediaItem, AudioServiceRepeatMode;
import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:google_sign_in/google_sign_in.dart';
import 'package:just_audio/just_audio.dart';
import 'package:path/path.dart' as path;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'app_update.dart';
import 'admin_users.dart';
import 'cloudinary_status.dart';
import 'community_activity.dart';
import 'media_library.dart';
import 'music_data.dart';
import 'music_discovery.dart';
import 'music_provider.dart';
import 'music_recommendations.dart';
import 'music_sharing.dart';
import 'phone_services.dart';
import 'listening_models.dart';
import 'personal_music.dart';
import 'music_catalog.dart';
import 'music_social.dart';
import 'listening_player.dart';
import 'music_downloads.dart';
import 'music_transfer.dart';
import 'music_lyrics.dart';
import 'music_state_store.dart';
import 'music_device.dart';
import 'music_artists.dart';
import 'song_languages.dart';

part 'listening_controller.dart';
part 'stream_upload_controller.dart';
part 'cloud_cleanup_controller.dart';
part 'liked_upload_controller.dart';

/// File types accepted for public uploads: the audio and video formats
/// Cloudinary stores. Phones play most of them directly; the rest are
/// converted by Cloudinary when they are streamed (see [playbackUrlFor]).
const audioExtensions = [
  'mp3', 'm4a', 'aac', 'wav', 'flac', 'ogg', 'oga', 'opus', 'amr', '3ga', //
  'mka', 'aiff', 'aif',
];
const videoExtensions = [
  'mp4', 'm4v', 'mov', 'webm', 'mkv', '3gp', '3g2', 'avi', 'flv', 'wmv', //
  'mpg', 'mpeg', 'ts', 'mts', 'm2ts', 'ogv', 'mxf',
];

/// Formats phones cannot play reliably, and what Cloudinary streams instead.
const _streamAsMp3 = {'aiff', 'aif'};
const _streamAsMp4 = {
  '3g2',
  'avi',
  'flv',
  'wmv',
  'mpg',
  'mpeg',
  'ts',
  'mts',
  'm2ts',
  'ogv',
  'mxf', //
};

/// The link saved for an uploaded file. Cloudinary converts a file when its
/// link ends in another extension, so formats phones cannot play are streamed
/// as MP3 or MP4; the original stays on Cloudinary.
String playbackUrlFor(String cloudinaryUrl) {
  final match = RegExp(r'\.([A-Za-z0-9]+)$').firstMatch(cloudinaryUrl);
  if (match == null) return cloudinaryUrl;
  final extension = match.group(1)!.toLowerCase();
  final target = _streamAsMp3.contains(extension)
      ? 'mp3'
      : _streamAsMp4.contains(extension)
      ? 'mp4'
      : null;
  return target == null
      ? cloudinaryUrl
      : '${cloudinaryUrl.substring(0, match.start)}.$target';
}

/// Largest audio or video file the Cloudinary free plan accepts.
const maxUploadBytes = 100 * 1024 * 1024;

/// Most categories one song can be listed in; the Firestore rules agree.
const maxSongCategories = 20;

/// Cloudinary account that stores public uploads. Neither value is a secret:
/// unsigned uploads only need the cloud name and an unsigned upload preset.
const cloudinaryCloudName = String.fromEnvironment(
  'CLOUDINARY_CLOUD_NAME',
  defaultValue: 'j0fu6gju',
);
const cloudinaryUploadPreset = String.fromEnvironment(
  'CLOUDINARY_UPLOAD_PRESET',
  defaultValue: 'nexmusic_unsigned',
);

/// Returns 'audio' or 'video' for a supported upload, or null otherwise.
String? uploadKindFor(String fileName) {
  final extension = path
      .extension(fileName)
      .toLowerCase()
      .replaceFirst('.', '');
  if (videoExtensions.contains(extension)) return 'video';
  if (audioExtensions.contains(extension)) return 'audio';
  return null;
}

/// [title] without the track number many downloaded files start with, such
/// as "07 ", "1 20 " or a six-digit "220200" stuck to the name. Returns
/// [title] unchanged if nothing else would be left.
String withoutTrackNumber(String title, {bool allLeadingNumbers = false}) {
  final cleaned = title
      .replaceFirst(allLeadingNumbers ? _leadingNumbers : _trackNumber, '')
      .trim();
  return cleaned.isEmpty ? title.trim() : cleaned;
}

final _trackNumber = RegExp(r'^\s*(?:\d{6}(?=\D)|(?:\d{1,3}[\s._\-–—:)]+)+)');
final _leadingNumbers = RegExp(r'^\s*\d+(?:[\s._\-–—:)]+\d+)*[\s._\-–—:)]*');

/// Returns the first YouTube link in shared text, or null if there is none.
String? youtubeLinkIn(String text) {
  final match = RegExp(r'https?://\S+').firstMatch(text);
  if (match == null) return null;
  final link = match.group(0)!.replaceAll(RegExp(r'[),.]+$'), '');
  final host = Uri.tryParse(link)?.host.toLowerCase() ?? '';
  final youtube =
      host == 'youtu.be' ||
      host == 'youtube.com' ||
      host.endsWith('.youtube.com');
  return youtube ? link : null;
}

/// Whether [url] is a DASH, HLS, SmoothStreaming or RTSP stream. The APK leaves
/// ExoPlayer's streaming modules out (see android/app/build.gradle.kts), so
/// these links must not reach a player.
bool isStreamingLink(String url) {
  final uri = Uri.tryParse(url.trim());
  if (uri == null) return false;
  if (uri.scheme.toLowerCase().startsWith('rtsp')) return true;
  final manifest = RegExp(
    r'(\.m3u8|\.mpd|\.isml?(/manifest(\(.+\))?)?)$',
    caseSensitive: false,
  );
  return manifest.hasMatch(uri.path) || manifest.hasMatch(uri.fragment);
}

/// Deletes a copy the app made inside its cache (a file-picker copy or an
/// in-app browser download). The user's own files are never touched.
void discardTemporaryCopy(String filePath) {
  if (kIsWeb) return;
  final normalized = filePath.replaceAll(r'\', '/');
  if (!normalized.contains('/cache/file_picker/') &&
      !normalized.contains('/cache/browser_downloads/') &&
      !normalized.contains('/cache/nexmusic_exports/') &&
      !normalized.contains('/cache/nexmusic_uploads/')) {
    return;
  }
  unawaited(File(filePath).delete().then<void>((_) {}, onError: (Object _) {}));
}

/// Names a browser download from its Content-Disposition header, falling back
/// to the URL, and adds an extension from the MIME type when one is missing.
String downloadFileName(Uri url, String? contentDisposition, String mimeType) {
  var name = '';
  if (contentDisposition != null) {
    final encoded = RegExp(
      r"filename\*\s*=\s*[\w-]+''([^;]+)",
      caseSensitive: false,
    ).firstMatch(contentDisposition);
    final plain = RegExp(
      r'filename\s*=\s*"?([^";]+)"?',
      caseSensitive: false,
    ).firstMatch(contentDisposition);
    final raw = (encoded?.group(1) ?? plain?.group(1))?.trim();
    if (raw != null) {
      try {
        name = Uri.decodeComponent(raw);
      } catch (_) {
        name = raw;
      }
    }
  }
  if (name.isEmpty && url.pathSegments.isNotEmpty) {
    name = url.pathSegments.last;
  }
  name = name
      .replaceAll(RegExp(r'[\\/:*?"<>|\x00-\x1f]'), ' ')
      .replaceAll(RegExp(r'\s+'), ' ')
      .trim();
  if (uploadKindFor(name) == null) {
    final extension = switch (mimeType.toLowerCase()) {
      'audio/mpeg' || 'audio/mp3' => '.mp3',
      'audio/mp4' || 'audio/m4a' || 'audio/x-m4a' => '.m4a',
      'audio/aac' || 'audio/aacp' || 'audio/x-aac' => '.aac',
      'audio/wav' || 'audio/x-wav' || 'audio/wave' => '.wav',
      'audio/flac' || 'audio/x-flac' => '.flac',
      'audio/ogg' => '.ogg',
      'audio/opus' => '.opus',
      'audio/amr' || 'audio/amr-wb' => '.amr',
      'audio/3gpp' => '.3ga',
      'audio/x-matroska' => '.mka',
      'audio/aiff' || 'audio/x-aiff' => '.aiff',
      'video/mp4' => '.mp4',
      'video/x-m4v' => '.m4v',
      'video/webm' => '.webm',
      'video/quicktime' => '.mov',
      'video/x-matroska' => '.mkv',
      'video/3gpp' => '.3gp',
      'video/3gpp2' => '.3g2',
      'video/x-msvideo' || 'video/avi' => '.avi',
      'video/x-flv' => '.flv',
      'video/x-ms-wmv' => '.wmv',
      'video/mpeg' => '.mpg',
      'video/mp2t' => '.ts',
      'video/ogg' => '.ogv',
      'application/mxf' => '.mxf',
      _ => '',
    };
    if (extension.isNotEmpty) {
      name = '${name.isEmpty ? 'download' : name}$extension';
    }
  }
  if (name.length > 120) {
    final extension = path.extension(name);
    name = '${name.substring(0, 120 - extension.length)}$extension';
  }
  return name.isEmpty ? 'download' : name;
}

/// Saves [url] into the app cache when it is an audio or video file, so the
/// in-app browser can hand it to the upload screen. `isWebPage` is true when
/// the link is an ordinary page that the browser should open instead.
Future<({String? path, bool isWebPage, String? error})> downloadBrowserMedia(
  Uri url, {
  String? referer,
  String? userAgent,
  void Function(double fraction)? onProgress,
}) async {
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 30);
  File? file;
  try {
    final request = await client.getUrl(url);
    if (userAgent != null) {
      request.headers.set(HttpHeaders.userAgentHeader, userAgent);
    }
    if (referer != null) {
      request.headers.set(HttpHeaders.refererHeader, referer);
    }
    final response = await request.close().timeout(const Duration(minutes: 1));
    final mimeType = response.headers.contentType?.mimeType.toLowerCase() ?? '';
    if (mimeType == 'text/html') {
      return (path: null, isWebPage: true, error: null);
    }
    if (response.statusCode != HttpStatus.ok) {
      return (
        path: null,
        isWebPage: false,
        error: 'Download failed (HTTP ${response.statusCode}).',
      );
    }
    final name = downloadFileName(
      url,
      response.headers.value('content-disposition'),
      mimeType,
    );
    if (uploadKindFor(name) == null) {
      return (
        path: null,
        isWebPage: false,
        error: 'This link is not an audio or video file.',
      );
    }
    final expected = response.contentLength;
    if (expected >= maxUploadBytes) {
      return (
        path: null,
        isWebPage: false,
        error: 'Files over 100 MB cannot be uploaded.',
      );
    }
    final cache = await getTemporaryDirectory();
    // A folder per download keeps the original file name for the title.
    final folder = Directory(
      path.join(
        cache.path,
        'browser_downloads',
        '${DateTime.now().millisecondsSinceEpoch}',
      ),
    );
    await folder.create(recursive: true);
    file = File(path.join(folder.path, name));
    final sink = file.openWrite();
    var received = 0;
    try {
      await for (final chunk in response.timeout(const Duration(minutes: 1))) {
        received += chunk.length;
        if (received >= maxUploadBytes) {
          throw const _UploadFailure('Files over 100 MB cannot be uploaded.');
        }
        sink.add(chunk);
        if (expected > 0) onProgress?.call(received / expected);
      }
    } finally {
      await sink.close();
    }
    if (received == 0) throw const _UploadFailure('The download was empty.');
    return (path: file.path, isWebPage: false, error: null);
  } on _UploadFailure catch (error) {
    await _deleteQuietly(file);
    return (path: null, isWebPage: false, error: error.message);
  } catch (error) {
    await _deleteQuietly(file);
    return (path: null, isWebPage: false, error: 'Download failed: $error');
  } finally {
    client.close(force: true);
  }
}

Future<void> _deleteQuietly(File? file) async {
  if (file == null) return;
  try {
    await file.delete();
  } catch (_) {}
}

/// Playback, preferences and Firebase access stay in one controller so the
/// project remains deliberately compact.
class MusicController extends ChangeNotifier {
  MusicController(
    SharedPreferences preferences, {
    MusicStateStore? state,
    FirebaseAuth? auth,
    FirebaseFirestore? firestore,
    AudioPlayer? player,
    NexAudioHandler? audioHandler,
    PhoneServices? phone,
    MusicProvider? musicProvider,
    List<MusicProvider>? musicProviders,
  }) : this._withFirebase(
         preferences,
         state ?? MusicStateStore(preferences),
         auth,
         firestore,
         player ?? createMusicPlayer(),
         audioHandler,
         phone,
         musicProviders ?? [musicProvider ?? JioSaavnProvider()],
       );

  MusicController._withFirebase(
    this._prefs,
    this._state,
    this._auth,
    this._firestore,
    this._audio,
    this._audioHandler,
    this.phone,
    this._musicProviders,
  ) {
    if (_musicProviders.isEmpty) {
      throw ArgumentError.value(_musicProviders, 'musicProviders');
    }
    activeProviderId = _musicProviders.first.id;
    if (!kIsWeb) {
      _uploadNetwork = Connectivity().onConnectivityChanged.listen((_) {
        if (uploadsWaiting && !uploadsPaused && !_uploadsDisposed) {
          unawaited(resumeUploads());
        }
      }, onError: (Object _) {});
    }
    _initPersonal(_auth?.currentUser?.uid ?? 'guest');
    signedIn = _auth?.currentUser != null;
    pushEnabled = _prefs.getBool('pushEnabled') ?? true;
    // Lock screen and notification buttons follow the app's own queue.
    _audioHandler
      ?..onNext = next
      ..onPrevious = previous;
    // Without Firestore (tests) there is no catalogue to wait for.
    catalogLoaded = _firestore == null;
    darkMode = _prefs.getBool('darkMode') ?? false;
    browserPillOne = _prefs.getString('browserPillOne');
    browserPillTwo = _prefs.getString('browserPillTwo');
    liked.addAll(_state.getStringList(_accountKey('likedSongIds')) ?? const []);
    recentSongIds.addAll(
      _state.getStringList(_accountKey('recentSongIds')) ?? const [],
    );
    try {
      final saved = jsonDecode(
        _state.getString(_accountKey('offlineSongs')) ?? '{}',
      );
      if (saved is Map) {
        offlineSongs.addAll(
          saved.map((key, value) => MapEntry('$key', '$value')),
        );
      }
    } catch (_) {
      _state.remove(_accountKey('offlineSongs'));
    }
    if (!kIsWeb) downloads.restoreIndex();
    try {
      final streamList =
          _state.getStringList(_accountKey('recent_stream_history')) ??
          const [];
      for (final str in streamList) {
        final decoded = jsonDecode(str);
        if (decoded is Map<String, dynamic>) {
          final song = Song.fromJson(decoded);
          if (song != null) _recentStreamSongs.add(song);
        }
      }
    } catch (_) {
      _state.remove(_accountKey('recent_stream_history'));
    }
    _initPlayback();
    if (_auth != null) {
      _subs.add(
        _auth.authStateChanges().listen((user) {
          signedIn = user != null;
          if (user != null) {
            guestMode = false;
            unawaited(
              _switchAccount(user.uid).then((_) async {
                if (_auth.currentUser?.uid != user.uid) return;
                await _startCatalog();
              }),
            );
            if (pushEnabled) unawaited(phone?.enablePush());
          } else {
            _stopCatalog();
            unawaited(_switchAccount('guest'));
          }
          notifyListeners();
        }),
      );
    }
    _initInstalledVersion();
    _scheduleMoveDownloads();
  }

  final SharedPreferences _prefs;
  final MusicStateStore _state;
  SharedPreferences get preferences => _prefs;

  /// Device-local history and likes shared by music and video sources.
  late MediaLibrary library;
  late PersonalMusic personal;
  late CommunityActivity community;
  StreamSubscription<DocumentSnapshot<Map<String, dynamic>>>?
  _accessSubscription;
  Timer? _presenceTimer;
  bool _accountForeground = true, _blockingSignOut = false;
  final MusicCatalog catalog = MusicCatalog();
  MusicSocial? social;
  late MusicDownloads downloads;
  late ListeningPlayer playback;
  bool _playbackReady = false;
  final List<StreamUploadJob> streamUploadJobs = [];
  bool _streamQueueScheduled = false;
  Timer? _uploadsDismiss;
  Set<String> _languageSelection = const {};
  Future<void> _languageUpdate = Future.value();
  late final MusicLyricsService lyricsService = MusicLyricsService(
    _prefs,
    state: _state,
  );
  Future<void> _accountSwitch = Future.value();
  String _accountUid = 'guest';
  int _accountGeneration = 0;
  bool guestMode = false;

  String _installedVersion = currentAppVersion;
  String get installedVersion => _installedVersion;

  void _initInstalledVersion() {
    phone?.getAppVersion().then((info) {
      if (info != null && info.version.isNotEmpty) {
        _installedVersion = info.version;
        notifyListeners();
      }
    });
  }

  final FirebaseAuth? _auth;
  final FirebaseFirestore? _firestore;
  AudioPlayer _audio;
  final NexAudioHandler? _audioHandler;
  final List<MusicProvider> _musicProviders;
  late final MusicDiscovery discovery = MusicDiscovery(_musicProviders);

  /// Widgets, notifications and push on Android; null in tests.
  final PhoneServices? phone;
  final List<StreamSubscription<dynamic>> _subs = [];
  final List<StreamSubscription<dynamic>> _catalogSubs = [];
  final ValueNotifier<Duration> positionListenable = ValueNotifier(
    Duration.zero,
  );
  final Set<String> liked = {};
  final List<String> recentSongIds = [];
  final List<Song> _recentStreamSongs = [];
  List<Song> get recentStreamSongs => List.unmodifiable(_recentStreamSongs);

  void _recordStreamSong(Song song) {
    if (!song.isProvider) return;
    _recentStreamSongs.removeWhere((s) => s.id == song.id);
    _recentStreamSongs.insert(0, song);
    if (_recentStreamSongs.length > 25) {
      _recentStreamSongs.removeRange(25, _recentStreamSongs.length);
    }
    final raw = _recentStreamSongs.map((s) => jsonEncode(s.toJson())).toList();
    unawaited(_state.setStringList(_accountKey('recent_stream_history'), raw));
  }

  /// Public songs saved on this device for offline listening, by song id.
  Map<String, String> offlineSongs = {};

  /// Progress (0–1) of song downloads that are still running, by song id.
  final Map<String, double> songDownloads = {};

  /// Shared catalogue. Songs are cached on the device and only documents
  /// changed since the last sync are read from Firestore.
  List<MusicCategory> categories = const [];
  List<Song> songs = const [];

  /// Results from the optional online provider. They stay separate from the
  /// shared Firebase catalogue and are never uploaded to Firestore.
  List<Song> providerSongs = const [];
  bool providerLoading = false;
  String? providerError;
  String providerQuery = '';
  String activeProviderId = '';
  int _providerRequest = 0;
  int _catalogSyncedAt = 0;
  bool _catalogStarting = false;
  Timer? _catalogSaveTimer;

  /// Current or most recent batch of public uploads.
  List<UploadItem> uploads = const [];
  String? _uploadOwner;
  bool _uploadSwitching = false;

  /// Which upload on this phone holds each audio fingerprint, so the same file
  /// twice in one batch is sent only once.
  final Map<String, UploadItem> _hashHolders = {};
  Timer? _cloudCleanupTimer;
  bool _cleaningCloud = false;
  bool _drainingLikedUploads = false;
  Completer<void>? _uploadDrainFinished;
  Completer<void>? _uploadStagingFinished;
  bool _drainingUploads = false;
  bool _uploadDrainAgain = false, _uploadsDisposed = false;
  StreamSubscription<List<ConnectivityResult>>? _uploadNetwork;
  late final TransferRecovery _uploadRecovery = TransferRecovery(
    onRetry: () {
      if (!_uploadsDisposed && !uploadsPaused) unawaited(resumeUploads());
    },
  );
  bool get uploadsWaiting => _uploadRecovery.waiting;
  String? get uploadWaitMessage => _uploadRecovery.message;

  /// True while the listener has paused the batch. Nothing new starts, and a
  /// file that was halfway starts again from the beginning on resume, because
  /// Cloudinary takes each file in a single request.
  bool uploadsPaused = false;

  /// The request sending each file, so a pause or cancel can pull it back.
  final Map<UploadItem, HttpClient> _uploadClients = {};

  /// What a file in flight becomes once its request has been pulled back.
  final Map<UploadItem, UploadStatus> _stopTo = {};

  List<Song> queue = const [];
  List<Song> streamRandomTracks = const [];
  MusicRandomScope? _randomScope;
  bool _queueRestricted = false;
  Song? current;
  Duration position = Duration.zero, duration = Duration.zero;
  bool signedIn = false,
      catalogLoaded = false,
      darkMode = false,
      playing = false,
      loading = false,
      shuffle = false,
      repeat = false;

  /// Whether a signed-in account's shared Library is still arriving, so
  /// screens show skeleton rows instead of saying there are no songs. Guests
  /// have no Library to wait for.
  bool get libraryLoading => signedIn && !catalogLoaded;
  String? notice;
  String? browserPillOne, browserPillTwo;

  /// Whether this phone is notified about other people's activity.
  bool pushEnabled = true;
  Timer? _widgetTimer;
  String? _widgetData;
  DateTime _uploadNotifiedAt = DateTime.fromMillisecondsSinceEpoch(0);
  final Set<UploadItem> _reportedUploads = {};

  bool get backendConfigured => _auth != null && _firestore != null;
  bool get uploadsConfigured =>
      cloudinaryCloudName.isNotEmpty && cloudinaryUploadPreset.isNotEmpty;
  String? get uid => _auth?.currentUser?.uid;

  Future<CloudinaryStatus> loadCloudinaryStatus({bool refresh = false}) async {
    final token = await _auth?.currentUser?.getIdToken();
    if (token == null || token.isEmpty) {
      throw const CloudinaryStatusException(
        'Sign in to view Cloudinary account usage.',
      );
    }
    final status = await CloudinaryStatusService().load(
      workerUrl: pushWorkerUrl,
      token: token,
      refresh: refresh,
    );
    if (status.cloudName != cloudinaryCloudName) {
      throw const CloudinaryStatusException(
        'Cloudinary account reporting is connected to a different account.',
      );
    }
    return status;
  }

  bool get uploading => uploads.any((item) => !item.finished);
  int get uploadsFinished => uploads.where((item) => item.finished).length;
  int get uploadsFailed =>
      uploads.where((item) => item.status == UploadStatus.failed).length;
  int get uploadsCancelled =>
      uploads.where((item) => item.status == UploadStatus.cancelled).length;

  /// Share of the batch's bytes that are finished or in flight.
  double get uploadFraction {
    final total = uploads.fold<int>(0, (bytes, item) => bytes + item.sizeBytes);
    if (total == 0) return 0;
    final sent = uploads.fold<double>(
      0,
      (bytes, item) =>
          bytes +
          switch (item.status) {
            UploadStatus.queued => 0,
            UploadStatus.uploading => item.sizeBytes * item.progress,
            _ => item.sizeBytes.toDouble(),
          },
    );
    return (sent / total).clamp(0.0, 1.0);
  }

  String get profileName {
    final name = _auth?.currentUser?.displayName?.trim();
    return name == null || name.isEmpty ? 'Listener' : name;
  }

  String get profileEmail => _auth?.currentUser?.email?.trim() ?? '';

  /// The owner account, which alone can let others manage users.
  bool get isOwnerAdmin => isNexMusicAdmin(
    profileEmail,
    verified: _auth?.currentUser?.emailVerified == true,
  );

  /// Set by the server in this account's `appUsers` document.
  bool _userManager = false;

  /// Whether Profile shows Manage users: the owner, or someone the owner
  /// allowed. The Worker checks the same before every request.
  bool get isAdmin => isOwnerAdmin || _userManager;

  Future<Map<String, dynamic>> adminRequest(
    String route, {
    Map<String, String> query = const {},
    Map<String, dynamic>? body,
  }) async {
    if (!isAdmin) throw StateError('Administrator access required.');
    final account = _auth?.currentUser;
    final token = await account?.getIdToken();
    if (token == null || _auth?.currentUser?.uid != account?.uid) {
      throw StateError('Sign in again.');
    }
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 15);
    try {
      final url = Uri.https(
        'nexmusic-push.vishalgupta25989.workers.dev',
        route,
        query,
      );
      final request = await client
          .openUrl(body == null ? 'GET' : 'POST', url)
          .timeout(const Duration(seconds: 15));
      request.headers.set(HttpHeaders.authorizationHeader, 'Bearer $token');
      if (body != null) {
        request.headers.contentType = ContentType.json;
        request.write(jsonEncode(body));
      }
      final response = await request.close().timeout(
        const Duration(seconds: 30),
      );
      final result =
          jsonDecode(
                await response
                    .transform(utf8.decoder)
                    .join()
                    .timeout(const Duration(seconds: 15)),
              )
              as Map<String, dynamic>;
      if (response.statusCode != 200) {
        throw StateError(
          result['error'] as String? ?? 'User management failed.',
        );
      }
      if (account?.uid != _auth?.currentUser?.uid) {
        throw StateError('Account changed.');
      }
      return result;
    } finally {
      client.close(force: true);
    }
  }

  void _startAccountAccess(String account) {
    if (_firestore == null || account == 'guest') return;
    _accessSubscription = _firestore
        .collection('appUsers')
        .doc(account)
        .snapshots()
        .listen((snapshot) {
          if (_accountUid != account) return;
          final manager = snapshot.data()?['manager'] == true;
          if (manager != _userManager) {
            _userManager = manager;
            notifyListeners();
          }
          if (snapshot.data()?['blocked'] != true || _blockingSignOut) {
            return;
          }
          _blockingSignOut = true;
          signedIn = false;
          guestMode = false;
          announce(
            'Your NexMusic account has been blocked. Contact the administrator.',
          );
          unawaited(signOut().whenComplete(() => _blockingSignOut = false));
        }, onError: (Object _) {});
    unawaited(_presence(true));
    _presenceTimer = Timer.periodic(const Duration(seconds: 60), (_) {
      if (_accountForeground) unawaited(_presence(true));
    });
  }

  void accountForeground(bool active) {
    _accountForeground = active;
    if (active) unawaited(_presence(true));
  }

  Future<void> _presence(bool value) async {
    final uid = _auth?.currentUser?.uid;
    if (uid == null || uid != _accountUid || _firestore == null) return;
    var device = _prefs.getString('musicDeviceId');
    if (device == null) {
      device = newMusicId();
      await _prefs.setString('musicDeviceId', device);
    }
    try {
      await _firestore.collection('appPresence').doc(uid).set({
        'lastDeviceId': device,
        'sessions': {
          device: {'signedIn': value, 'lastSeen': FieldValue.serverTimestamp()},
        },
      }, SetOptions(merge: true));
    } catch (_) {}
  }

  String get profileInitials {
    final words = profileName
        .trim()
        .split(RegExp(r'\s+'))
        .where((word) => word.isNotEmpty);
    return words.take(2).map((word) => word[0].toUpperCase()).join();
  }

  List<Song> get likedSongs => librarySongs(MediaCollection.likedSongs);
  List<Song> get recentSongs => librarySongs(MediaCollection.recent);
  List<Song> get myUploads {
    final userId = uid;
    if (userId == null) return const [];
    return songs.where((song) => song.ownerUid == userId).toList();
  }

  Song? songById(String id) {
    for (final song in songs) {
      if (song.id == id) return song;
    }
    return personal.offlineTracks[id] ??
        personal.localTracks[id] ??
        personal.longformTracks[id] ??
        library.entries
            .where((e) => e.song.id == id)
            .map((e) => e.song)
            .firstOrNull ??
        personal.playlists
            .expand((p) => p.tracks)
            .where((s) => s.id == id)
            .firstOrNull;
  }

  MusicCategory? categoryById(String id) {
    for (final category in categories) {
      if (category.id == id) return category;
    }
    return null;
  }

  String categoryName(String id) => categoryById(id)?.name ?? 'Uncategorized';

  List<({String id, String name})> get musicProviders => [
    for (final provider in _musicProviders)
      (id: provider.id, name: provider.displayName),
  ];

  MusicProvider? _providerById(String id) {
    for (final provider in _musicProviders) {
      if (provider.id == id) return provider;
    }
    return null;
  }

  bool hasProvider(String id) => _providerById(id) != null;

  Future<void> loadDiscoveryHome() async {
    final request = ++_providerRequest;
    providerLoading = true;
    providerError = null;
    notifyListeners();
    final result = await discovery.browse();
    if (request != _providerRequest) return;
    providerSongs = result.songs;
    library.rememberSongs(result.songs);
    providerError = result.songs.isEmpty && result.unavailable.isNotEmpty
        ? 'Online music could not load. Pull down to retry.'
        : null;
    providerLoading = false;
    notifyListeners();
  }

  String providerNameFor(String id) =>
      _providerById(id)?.displayName ?? 'Online music';

  String get providerName => providerNameFor(activeProviderId);

  String songSource(Song song) {
    if (song.isLocal) return 'On this device';
    if (song.isLongform) {
      return song.contentType == 'podcast' ? 'Podcast' : 'Audiobook';
    }
    if (!song.isProvider) {
      final categories = song.categoryIds.isEmpty
          ? categoryName(song.categoryId)
          : song.categoryIds.map(categoryName).join(', ');
      // Uploads keep the artist in the title; a separate credit adds it.
      return song.artist.isEmpty ||
              song.title.toLowerCase().contains(song.artist.toLowerCase())
          ? categories
          : '${song.artist} · $categories';
    }
    return [
      song.artist,
      providerNameFor(song.providerId),
    ].where((part) => part.isNotEmpty).join(' · ');
  }

  void selectProvider(String providerId) {
    if (activeProviderId == providerId || !hasProvider(providerId)) return;
    _providerRequest++;
    activeProviderId = providerId;
    providerQuery = '';
    providerSongs = const [];
    providerError = null;
    providerLoading = false;
    notifyListeners();
  }

  Future<void> loadProviderHome(String providerId) async {
    final provider = _providerById(providerId);
    if (provider == null) return;
    final request = ++_providerRequest;
    activeProviderId = providerId;
    providerQuery = '';
    providerSongs = const [];
    providerError = null;
    providerLoading = true;
    notifyListeners();
    try {
      final results = await provider.loadFeatured();
      if (request != _providerRequest) return;
      providerSongs = results;
      library.rememberSongs(results);
    } catch (_) {
      if (request != _providerRequest) return;
      providerSongs = const [];
      providerError =
          'Could not load ${provider.displayName}. Check your connection.';
    } finally {
      if (request == _providerRequest) {
        providerLoading = false;
        notifyListeners();
      }
    }
  }

  Future<void> searchProvider(String query, {String? providerId}) async {
    final targetId = providerId ?? activeProviderId;
    final provider = _providerById(targetId);
    if (provider == null) return;
    if (activeProviderId != targetId) {
      activeProviderId = targetId;
      providerSongs = const [];
    }
    final value = query.trim();
    final request = ++_providerRequest;
    providerQuery = value;
    providerError = null;
    if (value.isEmpty) {
      providerSongs = const [];
      providerLoading = false;
      notifyListeners();
      return;
    }
    providerLoading = true;
    notifyListeners();
    try {
      final results = await provider.searchSongs(value);
      if (request != _providerRequest) return;
      providerSongs = results;
      library.rememberSongs(results);
    } catch (_) {
      if (request != _providerRequest) return;
      providerSongs = const [];
      providerError =
          'Could not search ${provider.displayName}. Check your connection.';
    } finally {
      if (request == _providerRequest) {
        providerLoading = false;
        notifyListeners();
      }
    }
  }

  void clearProviderSearch() {
    _providerRequest++;
    providerQuery = '';
    providerSongs = const [];
    providerError = null;
    providerLoading = false;
    notifyListeners();
  }

  Future<List<Song>> fetchProviderFeatured(
    String providerId, {
    int limit = 20,
    int page = 1,
  }) async {
    final provider = _providerById(providerId);
    if (provider == null) return const [];
    try {
      return await provider.loadFeatured(limit: limit, page: page);
    } catch (_) {
      return const [];
    }
  }

  Future<List<Song>> fetchProviderQuery(
    String providerId,
    String query, {
    int limit = 20,
    int page = 1,
  }) async {
    final provider = _providerById(providerId);
    if (provider == null) return const [];
    try {
      return await provider.searchSongs(query, limit: limit, page: page);
    } catch (_) {
      return const [];
    }
  }

  // Private library songs left in history or playlists stay hidden: the
  // private library has been removed.
  bool allowsSong(Song song) =>
      !song.isPrivate && personal.settings.allowsLanguage(song);
  List<Song> visibleSongs(Iterable<Song> tracks) =>
      tracks.where(allowsSong).toList();
  List<Song> songsIn(String? categoryId) => uniqueMusicTracks(
    visibleSongs(
      categoryId == null
          ? songs
          : songs.where((song) => song.inCategory(categoryId)),
    ),
  );
  List<String> get availableSongLanguages => {
    ...songLanguages,
    ...personal.settings.selectedLanguages,
    for (final song in [
      ...songs,
      ...providerSongs,
      ...personal.localTracks.values,
      ...personal.offlineTracks.values,
      ...library.entries.map((e) => e.song),
      for (final playlist in personal.playlists) ...playlist.tracks,
    ])
      normalizeSongLanguage(song.language),
  }.where((s) => s.isNotEmpty).toList()..sort();

  bool ownsSong(Song song) => uid != null && song.ownerUid == uid;
  bool ownsCategory(MusicCategory category) =>
      uid != null && category.ownerUid == uid;
  bool canManageSong(Song song) =>
      !song.isLocal &&
      !song.isProvider &&
      !song.isPrivate &&
      (ownsSong(song) || isOwnerAdmin);

  /// Only the administrator deletes Library songs, which removes them for
  /// everyone. The Firestore rules and the cleanup Worker check the same.
  bool canDeleteSong(Song song) =>
      !song.isLocal && !song.isProvider && !song.isPrivate && isOwnerAdmin;
  bool canManageCategory(MusicCategory category) =>
      ownsCategory(category) || isOwnerAdmin;
  bool isLiked(Song song) => liked.contains(song.id);
  bool isSongDownloaded(Song song) =>
      offlineSongs[song.id] != null &&
      File(offlineSongs[song.id]!).existsSync();
  List<Song> get downloadedSongs {
    final found = <String, Song>{
      for (final s in [
        ...songs,
        ...personal.offlineTracks.values,
        ...library.entries.map((e) => e.song),
      ])
        s.id: s,
    };
    return found.values
        .where(
          (s) =>
              allowsSong(s) &&
              offlineSongs.containsKey(s.id) &&
              File(offlineSongs[s.id]!).existsSync(),
        )
        .toList();
  }

  /// The downloaded file for a song when it is still on this device,
  /// otherwise its streaming URL.
  String playableUrl(Song song) {
    final offline = offlineSongs[song.id];
    if (offline != null && !kIsWeb && File(offline).existsSync()) {
      return Uri.file(offline).toString();
    }
    return song.url;
  }

  Future<String> resolvedPlayableUrl(
    Song song, {
    bool downloading = false,
  }) async {
    if (song.isPrivate) {
      throw StateError('The private library has been removed.');
    }
    final local = playableUrl(song);
    if (local.startsWith('file:')) return local;
    final replacement = _missingUploads[song.id];
    if (replacement == null &&
        (!song.isProvider || (!downloading && local.isNotEmpty))) {
      return local;
    }
    var qualityKey = downloading ? 'downloadQuality' : 'wifiQuality';
    if (!downloading) {
      try {
        final network = await Connectivity().checkConnectivity();
        if (!network.contains(ConnectivityResult.wifi) &&
            !network.contains(ConnectivityResult.ethernet)) {
          qualityKey = 'mobileQuality';
        }
      } catch (_) {}
    }
    var source = replacement ?? song;
    if (isRetiredYouTubeSong(source)) {
      source =
          await _jioSaavnMatchFor(song) ??
          (throw StateError(
            'YouTube Music has been removed and this song was not found on JioSaavn.',
          ));
    }
    final provider = _providerById(source.providerId);
    if (provider == null) {
      throw FormatException('Unknown music provider: ${source.providerId}');
    }
    if (provider is JioSaavnProvider) {
      provider.quality = personal.settings.quality(qualityKey).kbps;
    }
    return provider.resolveStreamUrl(
      downloading ? source.copyWith(url: '') : source,
    );
  }

  final Map<String, Song> _jioSaavnMatches = {};

  /// JioSaavn covers, the only outside images the Firestore rules accept.
  static final _jioSaavnCover = RegExp(r'^https://[a-z0-9.-]+\.saavncdn\.com/');

  /// The JioSaavn recording of a song saved from the retired YouTube
  /// providers, or of a Library upload whose file is gone, so old likes,
  /// playlists and history keep playing.
  Future<Song?> _jioSaavnMatchFor(Song song) async {
    final cached = _jioSaavnMatches[song.id];
    if (cached != null) return cached;
    if (song.recordingId.isNotEmpty) {
      // Matched before, by the uploader's phone or the Library backfill.
      return _jioSaavnMatches[song.id] = Song(
        id: 'provider:jiosaavn:${song.recordingId}',
        title: song.title,
        artist: song.artist,
        kind: 'audio',
        url: '',
        categoryId: 'provider:jiosaavn',
        providerId: 'jiosaavn',
        sourceId: song.recordingId,
        language: song.language,
        artworkUrl: song.artworkUrl,
        durationMs: song.durationMs,
      );
    }
    final jioSaavn = _providerById('jiosaavn');
    if (jioSaavn == null) return null;
    final match = matchUploadedSong(
      song,
      await jioSaavn.searchSongs(
        '${song.title.replaceAll(' - ', ' ')} ${song.artist}'.trim(),
      ),
    );
    if (match != null) _jioSaavnMatches[song.id] = match;
    return match;
  }

  /// Gives a new upload the artist, language, cover and JioSaavn recording
  /// of the song it matches, so it counts towards taste, seeds radio and
  /// shows its real cover for everyone. Without a match, the artist read
  /// from the file is kept. The Library works without these details.
  Future<void> _addSongDetails(Song song, {String artistHint = ''}) async {
    final firestore = _firestore;
    if (firestore == null) return;
    String clip(String value, int max) =>
        value.length > max ? value.substring(0, max) : value;
    try {
      final match = await _jioSaavnMatchFor(
        artistHint.isEmpty ? song : song.copyWith(artist: artistHint),
      );
      final details = <String, Object>{
        if (match != null) ...{
          'artist': clip(match.artist, 160),
          'language': clip(match.language, 40),
          'recordingId': match.sourceId,
          if (_jioSaavnCover.hasMatch(match.artworkUrl))
            'artworkUrl': match.artworkUrl,
        } else if (artistHint.isNotEmpty)
          'artist': clip(artistHint, 160),
      };
      if (details.isEmpty) return;
      await firestore.collection('songs').doc(song.id).update({
        ...details,
        'updatedAt': FieldValue.serverTimestamp(),
      });
    } catch (error) {
      debugPrint('Song details were not added: $error');
    }
  }

  /// Library uploads whose Cloudinary file is gone, with the JioSaavn
  /// recording that plays in their place, or null when none was found.
  final Map<String, Song?> _missingUploads = {};

  /// The HTTP status of an uploaded file, or null when it cannot be reached.
  @visibleForTesting
  Future<int?> Function(Uri uri) uploadFileStatus = _httpStatus;

  static Future<int?> _httpStatus(Uri uri) async {
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 10);
    try {
      final response = await (await client.headUrl(
        uri,
      )).close().timeout(const Duration(seconds: 15));
      await response.drain<void>();
      return response.statusCode;
    } catch (_) {
      return null;
    } finally {
      client.close(force: true);
    }
  }

  /// Called once when a song's audio fails to load. A Library upload whose
  /// file was removed from Cloudinary plays its JioSaavn recording instead;
  /// a network error is left to the usual message.
  Future<SourceRepair> _repairUploadSource(Song song) async {
    if (song.isProvider || song.isLocal) return SourceRepair.none;
    if (_missingUploads.containsKey(song.id)) {
      // A replacement that fails too is an ordinary playback error.
      return _missingUploads[song.id] == null
          ? SourceRepair.missing
          : SourceRepair.none;
    }
    final url = playableUrl(song);
    final uri = Uri.tryParse(url);
    if (uri == null || !uri.isScheme('https')) return SourceRepair.none;
    final status = await uploadFileStatus(uri);
    if (status != HttpStatus.notFound && status != HttpStatus.gone) {
      return SourceRepair.none;
    }
    final Song? match;
    try {
      match = await _jioSaavnMatchFor(song);
    } catch (_) {
      // JioSaavn unreachable: try again on the next play.
      return SourceRepair.none;
    }
    _missingUploads[song.id] = match;
    return match == null ? SourceRepair.missing : SourceRepair.replaced;
  }

  Map<String, String> playbackHeadersFor(Song song) =>
      _providerById(song.providerId)?.playbackHeaders(song) ?? const {};

  Map<String, String>? audioHeadersFor(Song song, String url) {
    final scheme = Uri.tryParse(url)?.scheme;
    if (scheme != 'https' && scheme != 'http') return null;
    final headers = playbackHeadersFor(song);
    return headers.isEmpty ? null : headers;
  }

  @override
  void notifyListeners() {
    _queuePreparedStreamUploads();
    super.notifyListeners();
    _syncTransferService();
    _showUploadProgress();
    _scheduleWidgetUpdate();
    if (_playbackReady) _updateNotificationControls();
  }

  void _syncTransferService() {
    if (phone == null || !_playbackReady) return;
    unawaited(phone!.setTransferActive('uploads', uploading && !uploadsPaused));
    unawaited(
      phone!.setTransferActive(
        'downloads',
        !downloads.paused &&
            downloads.jobs.values.any(
              (job) => {
                MusicDownloadStatus.downloading,
                MusicDownloadStatus.queued,
                MusicDownloadStatus.paused,
              }.contains(job.status),
            ),
      ),
    );
  }

  // ── Widgets and notifications ────────────────────────────────────────────

  static const _uploadNotificationId = 1001;

  void _updateNotificationControls() => _audioHandler?.configureControls(
    first: NotificationPlayerAction.parse(
      personal.settings.text('notificationShortcut1', 'like'),
    ),
    second: NotificationPlayerAction.parse(
      personal.settings.text('notificationShortcut2', 'close'),
    ),
    liked: current != null && isLiked(current!),
    shuffled: playback.queue.shuffled,
    repeatMode: switch (playback.queue.repeat) {
      MusicRepeat.off => AudioServiceRepeatMode.none,
      MusicRepeat.all => AudioServiceRepeatMode.all,
      MusicRepeat.one => AudioServiceRepeatMode.one,
    },
  );

  MediaItem _mediaItem(Song song, {Duration? duration}) {
    final category = songSource(song);
    return MediaItem(
      id: song.id,
      title: song.title,
      artist: song.artist.isEmpty ? category : song.artist,
      album: category,
      duration:
          duration ??
          (song.durationMs > 0
              ? Duration(milliseconds: song.durationMs)
              : null),
      artUri: song.artworkUrl.isEmpty ? null : Uri.tryParse(song.artworkUrl),
    );
  }

  /// Hands the latest songs and playback state to the home screen widgets,
  /// at most once a second and only when something they show changed.
  void _scheduleWidgetUpdate() {
    if (phone == null || (_widgetTimer?.isActive ?? false)) return;
    _widgetTimer = Timer(const Duration(seconds: 1), () {
      Map<String, Object> row(Song song) => {
        'id': song.id,
        'title': song.title,
        'subtitle': song.artist.isNotEmpty
            ? song.artist
            : categoryName(song.categoryId),
      };
      final song = current;
      final index = song == null
          ? -1
          : queue.indexWhere((item) => item.id == song.id);
      // The Big player shows what plays next; shuffle makes it unknown.
      final upNext = index < 0 || queue.length < 2 || shuffle
          ? null
          : queue[(index + 1) % queue.length].title;
      final data = jsonEncode({
        'darkMode': darkMode,
        'latest': [
          for (final item in songs.where(allowsSong).take(3)) row(item),
        ],
        'recent': [for (final item in recentSongs.take(3)) row(item)],
        'liked': [for (final item in likedSongs.take(3)) row(item)],
        'now': song == null
            ? null
            : {...row(song), 'playing': playing, 'next': ?upNext},
      });
      if (data == _widgetData) return;
      _widgetData = data;
      unawaited(phone?.updateWidgets(data));
    });
  }

  void _showUploadProgress() {
    if (phone == null || !_drainingUploads || uploads.isEmpty) return;
    final now = DateTime.now();
    if (now.difference(_uploadNotifiedAt) < const Duration(seconds: 1)) return;
    _uploadNotifiedAt = now;
    unawaited(
      phone?.showProgress(
        _uploadNotificationId,
        title:
            'Uploading ${math.min(uploadsFinished + 1, uploads.length)} of ${uploads.length}',
        text: categoryName(uploads.first.categoryId),
        percent: (uploadFraction * 100).round(),
      ),
    );
  }

  /// Sums up a finished batch in a notification and tells the other phones
  /// about the new uploads.
  void _finishUploads() {
    if (uploads.isEmpty) return;
    final category = categoryName(uploads.first.categoryId);
    if ((uploadsPaused || uploadsWaiting) && uploading) {
      unawaited(
        phone?.showDone(
          _uploadNotificationId,
          title: uploadsWaiting
              ? 'Uploads waiting for connection'
              : 'Uploads paused',
          text:
              uploadWaitMessage ??
              '$uploadsFinished of ${uploads.length} done · $category',
        ),
      );
      return;
    }
    final done = [
      for (final item in uploads)
        if (item.status == UploadStatus.done) item,
    ];
    final failed = uploadsFailed;
    final cancelled = uploadsCancelled;
    if (failed == 0) {
      _uploadsDismiss?.cancel();
      final finished = uploads;
      _uploadsDismiss = Timer(const Duration(seconds: 2), () {
        if (!_uploadsDisposed && identical(finished, uploads) && !uploading) {
          clearUploads();
        }
      });
    }
    final title = switch ((done.length, failed)) {
      _ when cancelled > 0 && done.isEmpty => 'Uploads cancelled',
      _ when cancelled > 0 => '${done.length} uploaded, the rest cancelled',
      (0, 0) => 'Already in nexMusic',
      (1, 0) => 'Upload finished',
      (final ok, 0) => '$ok uploads finished',
      (final ok, final bad) => '$ok uploaded, $bad failed',
    };
    unawaited(
      phone?.showDone(
        _uploadNotificationId,
        title: title,
        text: done.length == 1 && failed == 0
            ? '${done.first.title} · $category'
            : category,
      ),
    );
    // A retried batch only reports the files that were not reported yet.
    final fresh = [
      for (final item in done)
        if (_reportedUploads.add(item)) item.title,
    ];
    if (fresh.isNotEmpty) {
      unawaited(phone?.report(uploadActivity(fresh, category)));
    }
  }

  // ── Account ──────────────────────────────────────────────────────────────

  Future<void> signInWithGoogle() async {
    final auth = _auth;
    if (auth == null) return;
    loading = true;
    notice = null;
    notifyListeners();
    try {
      if (kIsWeb) {
        await auth.signInWithRedirect(GoogleAuthProvider());
        return;
      }
      final googleUser = await GoogleSignIn.instance.authenticate();
      final credential = GoogleAuthProvider.credential(
        idToken: googleUser.authentication.idToken,
      );
      await auth.signInWithCredential(credential);
    } on GoogleSignInException catch (error) {
      notice = _googleSignInMessage(error);
    } on FirebaseAuthException catch (error) {
      notice = _googleLoginMessage(error);
    } catch (error) {
      notice = 'Google sign-in failed: $error';
    } finally {
      loading = false;
      notifyListeners();
    }
  }

  Future<void> signOut() async {
    await playback.stop();
    await _suspendAccountUploads();
    await _presence(
      false,
    ).timeout(const Duration(seconds: 3), onTimeout: () {});
    // The phone's push registration can only be removed while signed in.
    try {
      await phone?.disablePush().timeout(const Duration(seconds: 3));
    } catch (_) {}
    unawaited(phone?.setSessionActive(false));
    _stopCatalog();
    if (_auth?.currentUser != null) {
      if (!kIsWeb) {
        try {
          await GoogleSignIn.instance.signOut();
        } catch (_) {}
      }
      await _auth!.signOut();
    }
    signedIn = false;
    guestMode = false;
    await _switchAccount('guest');
    current = null;
    queue = const [];
    if (!uploading) uploads = const [];
    notifyListeners();
  }

  // ── Playback ─────────────────────────────────────────────────────────────

  /// Plays an audio [song]. Videos open in their own player screen instead.
  Future<void> play(
    Song song, {
    List<Song>? from,
    Duration? initialPosition,
    MusicRandomScope? randomScope,
    bool restrictToQueue = false,
  }) async {
    if (song.isVideo) return;
    if (!allowsSong(song)) {
      announce(
        'Choose ${normalizeSongLanguage(song.language)} in Profile → Song languages to play this song.',
      );
      return;
    }
    if (isStreamingLink(song.url)) {
      announce(
        'Streaming links are not supported. Choose a plain audio or video file.',
      );
      return;
    }
    if (song.url.startsWith('device:')) {
      announce(
        'This file is on another device. Import it on this phone to play.',
      );
      return;
    }
    if (personal.settings.downloadedOnly &&
        !song.isLocal &&
        !isSongDownloaded(song)) {
      announce(
        'Downloaded-only mode is on. Download this track or turn the mode off.',
      );
      return;
    }
    _queueRestricted =
        restrictToQueue ||
        (from == null && current?.id == song.id && _queueRestricted);
    _randomScope =
        randomScope ??
        (from == null && current?.id == song.id ? _randomScope : null);
    await playback.play(
      song,
      from: from == null ? null : visibleSongs(from),
      initialPosition:
          initialPosition ??
          (song.isLongform
              ? Duration(milliseconds: personal.resumePositions[song.id] ?? 0)
              : Duration.zero),
    );
  }

  Future<void> togglePlay() => playback.toggle();
  Future<void> pauseAudio() => playback.pause();
  Future<void> seek(Duration value) => playback.seek(value);
  Future<void> next() => playback.next();

  // Recommendations and radio from both music providers.

  /// Reuses downloaded originals and extracts audio from provider containers.
  SongFilePreparation createAudioFilePreparation({
    int? maxBytes,
    void Function(Song song, int index, int total, double? fraction)?
    onProgress,
  }) {
    final account = personal;
    return SongFilePreparation(
      resolve: (song) => resolvedPlayableUrl(song, downloading: true),
      headers: playbackHeadersFor,
      maxBytes: maxBytes ?? account.settings.storageBudgetMb * 1024 * 1024,
      copyContentUri: (uri, _) async {
        final service = phone;
        if (service == null) {
          throw StateError('This device song could not be read.');
        }
        return service.copyAudioToCache(uri);
      },
      extractAudio: (source) async {
        if (defaultTargetPlatform != TargetPlatform.android) {
          throw UnsupportedError(
            'Audio extraction from this source is available on Android.',
          );
        }
        final output =
            await const MethodChannel(
              'com.thenex.nexmusic/media_tools',
            ).invokeMethod<String>('extractAndTrimAudio', {
              'source': source.path,
              'startMs': 0,
              'endMs': 2147483647,
            });
        if (output == null) {
          throw StateError('The audio could not be extracted.');
        }
        return File(output);
      },
      beforeDownload: () async {
        if (account != personal) {
          throw StateError('Your account changed. Try again.');
        }
        if (account.settings.wifiOnly &&
            !await downloads.canDownloadOnCurrentNetwork()) {
          throw StateError(
            'Connect to Wi-Fi or turn off Wi-Fi-only downloads.',
          );
        }
      },
      onProgress: onProgress,
    );
  }

  /// Recommendations from both music catalogues, using the same seed track.
  Future<List<Song>> fetchRadioForSong(
    Song song, {
    int limit = 25,
    Set<String> excludeIds = const {},
    MusicTaste? taste,
  }) async {
    final account = personal;
    taste ??= recommendationTaste();
    final tracks = await discovery.radio(song, limit: math.max(24, limit * 2));
    if (account != personal) return [];
    final ranked = taste.rank(
      tracks,
      accepts: personal.accepts,
      seed: song,
      excludeIds: excludeIds,
      limit: limit,
    );
    // Library uploads by the same artists join the radio, one in three.
    final mates = librarySongsByArtists(
      musicArtists(song.artist),
      exclude: {song.id, ...excludeIds},
      limit: limit ~/ 3,
    );
    final mixed = <Song>[];
    var next = 0;
    for (var i = 0; i < ranked.length; i++) {
      mixed.add(ranked[i]);
      if (i.isOdd && next < mates.length) mixed.add(mates[next++]);
    }
    mixed.addAll(mates.skip(next));
    return withoutRepeatedRecordings(mixed).take(limit).toList();
  }

  /// Library uploads credited to any of [artists], most recent first.
  List<Song> librarySongsByArtists(
    Set<String> artists, {
    Set<String> exclude = const {},
    int limit = 20,
  }) {
    if (artists.isEmpty || limit <= 0) return [];
    return visibleSongs(songs)
        .where(
          (song) =>
              !exclude.contains(song.id) &&
              personal.accepts(song) &&
              musicArtists(song.artist).intersection(artists).isNotEmpty,
        )
        .take(limit)
        .toList();
  }

  /// Plays [song] and loads JioSaavn recommendations into the queue. The
  /// previous queue is dropped at once, so Next never plays an unrelated list
  /// while the recommendations load. [fallback] is queued when no similar
  /// songs are found, for example a Library upload JioSaavn does not know.
  Future<void> startRadio(Song song, {List<Song> fallback = const []}) async {
    final account = personal;
    await play(song, from: [song]);
    var similar = <Song>[];
    try {
      similar = (await fetchRadioForSong(
        song,
        limit: 30,
      )).where((t) => t.id != song.id).toList();
    } catch (e) {
      debugPrint('startRadio error: $e');
    }
    if (similar.isEmpty) {
      similar = fallback.where((t) => t.id != song.id).toList();
    }
    if (similar.isEmpty || account != personal || current?.id != song.id) {
      return;
    }
    // Keep anything the listener queued meanwhile, then the similar songs.
    final queued = playback.queue.tracks.where((t) => t.id != song.id);
    playback.queue.replace([song, ...queued, ...similar], song);
    await playback.queueChanged();
  }

  /// Returns songs similar to the user's last played stream track.
  Future<({String title, String artist, Song seedSong, List<Song> songs})?>
  fetchSimilarToLastPlayed({int limit = 20}) async {
    final seed = (current != null && current!.isProvider)
        ? current!
        : (_recentStreamSongs.isNotEmpty ? _recentStreamSongs.first : null);

    if (seed == null) return null;

    final radio = await fetchRadioForSong(seed, limit: limit);
    final filtered = radio;
    if (filtered.isEmpty) return null;

    return (
      title: seed.title,
      artist: seed.artist.isNotEmpty ? seed.artist : 'Your taste',
      seedSong: seed,
      songs: filtered,
    );
  }

  MusicTaste recommendationTaste() {
    library.rememberSongs([..._recentStreamSongs, ...songs]);
    final stats = personal.stats(withinDays: 30);
    final listening = stats['tracks'] as Map<String, Map<String, dynamic>>;
    final entries = {for (final entry in library.entries) entry.song.id: entry};
    final legacyRecent = {
      for (var i = 0; i < _recentStreamSongs.length; i++)
        _recentStreamSongs[i].id: DateTime.now()
            .subtract(Duration(days: i))
            .millisecondsSinceEpoch,
    };
    final known = <String, Song>{
      for (final entry in entries.values) entry.song.id: entry.song,
      for (final row in personal.activity.values)
        for (final song in readSongs([row['song']])) song.id: song,
      for (final row in listening.values)
        for (final song in readSongs([row['song']])) song.id: song,
    };
    return MusicTaste(
      [
        for (final song in known.values)
          MusicPreference(
            song,
            liked:
                entries[song.id]?.liked == true ||
                liked.contains(song.id) ||
                personal.activity[song.id]?['liked'] == true,
            plays: math.max(
              entries[song.id]?.plays ?? 0,
              entries[song.id]?.wasPlayed == true ? 1 : 0,
            ),
            lastPlayed: math.max(
              entries[song.id]?.lastPlayed ?? 0,
              (personal.activity[song.id]?['lastPlayed'] as num? ??
                      (entries[song.id]?.lastPlayed == 0
                          ? legacyRecent[song.id]
                          : 0) ??
                      0)
                  .toInt(),
            ),
            listenedMs: (listening[song.id]?['ms'] as num? ?? 0).toInt(),
            completed: (listening[song.id]?['completed'] as num? ?? 0).toInt(),
            skips: (listening[song.id]?['skips'] as num? ?? 0).toInt(),
          ),
      ],
      language: personal.settings.language,
      selectedLanguages: personal.settings.selectedLanguages,
    );
  }

  Future<List<Song>> fetchPersonalizedStream({
    int limit = 20,
    int page = 1,
    MusicTaste? taste,
    Set<String>? excludeIds,
    void Function(List<Song>)? onUpdate,
  }) async {
    final account = personal;
    final tracks = await discovery.recommendations(
      taste ?? recommendationTaste(),
      accepts: account.accepts,
      limit: limit,
      page: page,
      excludeIds: excludeIds ?? {if (current != null) current!.id},
      onUpdate: (songs) {
        if (account == personal) onUpdate?.call(songs);
      },
    );
    if (account != personal) return [];
    library.rememberSongs(tracks);
    return tracks;
  }

  /// Home's "Made for you" rows for the signed-in account; empty until
  /// [loadMadeForYou] has built them for it.
  List<HomeMix> get madeForYou =>
      identical(_madeForYouAccount, personal) ? _madeForYou : const [];
  List<HomeMix> _madeForYou = const [];
  Object? _madeForYouAccount;
  DateTime? _madeForYouAt;
  int _madeForYouRequest = 0;
  bool madeForYouLoading = false;

  /// Builds Home's personal rows from this listener's taste: picks, Library
  /// uploads by favourite artists, songs like the ones played most, artist
  /// mixes and recent plays. Rows stay for half an hour unless [force]d.
  Future<void> loadMadeForYou({bool force = false}) async {
    final account = personal;
    final fresh =
        identical(_madeForYouAccount, account) &&
        _madeForYouAt != null &&
        DateTime.now().difference(_madeForYouAt!) < const Duration(minutes: 30);
    if (!force && (fresh || madeForYouLoading)) return;
    final request = ++_madeForYouRequest;
    madeForYouLoading = true;
    notifyListeners();
    Future<List<Song>> safely(Future<List<Song>> Function() load) async {
      try {
        return await load();
      } catch (_) {
        return const [];
      }
    }

    try {
      final taste = recommendationTaste();
      final hidden = {
        for (final artist in account.hiddenArtists) normalizeMusicText(artist),
      };
      final seeds = taste.seeds(accepts: account.accepts, limit: 2);
      final artists = taste
          .favouriteArtists(limit: 4)
          .where((artist) => !hidden.contains(normalizeMusicText(artist)))
          .take(2)
          .toList();
      final results = await Future.wait([
        safely(() => fetchQuickPicks(limit: 20, taste: taste)),
        for (final seed in seeds)
          safely(
            () => fetchRadioForSong(
              seed,
              limit: 15,
              taste: taste,
              excludeIds: {seed.id},
            ),
          ),
        for (final artist in artists) safely(() => _artistMix(artist, taste)),
      ]);
      if (request != _madeForYouRequest || account != personal) return;
      final recent = visibleSongs(recentSongs).take(15).toList();
      final fromLibrary = taste.rank(
        visibleSongs(songs).where(taste.likesArtistOf),
        accepts: account.accepts,
        excludeIds: {for (final song in recent) song.id},
        limit: 20,
      );
      _madeForYou = [
        (
          title: 'Quick Picks',
          subtitle: 'Based on what you play',
          songs: results.first,
        ),
        (
          title: 'From your Library',
          subtitle: 'Uploads by artists you like',
          songs: fromLibrary,
        ),
        for (var i = 0; i < seeds.length; i++)
          (
            title: 'Because you listened to ${seeds[i].title}',
            subtitle: 'Songs like it',
            songs: results[1 + i],
          ),
        for (var i = 0; i < artists.length; i++)
          (
            title: '${artists[i]} Mix',
            subtitle: 'An artist you play often',
            songs: results[1 + seeds.length + i],
          ),
        (title: 'Jump back in', subtitle: 'Recently played', songs: recent),
      ].where((mix) => mix.songs.length >= 3).toList();
      _madeForYouAccount = account;
      _madeForYouAt = DateTime.now();
    } finally {
      if (request == _madeForYouRequest) {
        madeForYouLoading = false;
        notifyListeners();
      }
    }
  }

  /// An artist's JioSaavn songs ranked for this listener, with their Library
  /// uploads mixed in.
  Future<List<Song>> _artistMix(String artist, MusicTaste taste) async {
    final credited = musicArtists(artist);
    final found = await discovery.browse(query: artist, limit: 30);
    final online = taste.rank(
      found.songs.where(
        (song) => musicArtists(song.artist).intersection(credited).isNotEmpty,
      ),
      accepts: personal.accepts,
      limit: 16,
    );
    final uploads = librarySongsByArtists(credited, limit: 8);
    return withoutRepeatedRecordings(
      mergeMusicResults([online, uploads]),
    ).take(20).toList();
  }

  /// Familiar favourites alongside discoveries from several distinct seeds.
  Future<List<Song>> fetchQuickPicks({
    int limit = 20,
    MusicTaste? taste,
  }) async {
    if (limit <= 0) return [];
    final account = personal;
    taste ??= recommendationTaste();
    final tracks = await fetchPersonalizedStream(limit: limit, taste: taste);
    if (account != personal) return [];
    final seeds = await discovery.recommendationSeeds(
      taste,
      accepts: personal.accepts,
      limit: math.max(1, limit ~/ 4),
    );
    if (account != personal) return [];
    final familiar = seeds
        .where((s) => s.isProvider && s.id != current?.id)
        .toList();
    final picks = mergeMusicResults([
      tracks.where((s) => s.isProvider && account.accepts(s)).toList(),
      familiar.where(account.accepts).toList(),
    ], limit: limit);
    library.rememberSongs(picks);
    return picks;
  }

  List<Song> rankForListener(List<Song> tracks) => rankDiscovery(
    tracks,
    accepts: personal.accepts,
    recent: recentSongs.map((s) => s.id).toSet(),
    language: personal.settings.language,
    feedback: Map<String, int>.from(personal.stats()['feedback'] as Map),
  );

  Future<void> previous({bool restartCurrent = true}) =>
      playback.previous(restartCurrent: restartCurrent);

  void toggleLike(Song song) {
    if (!liked.add(song.id)) liked.remove(song.id);
    unawaited(
      _state.setStringList(_accountKey('likedSongIds'), liked.toList()),
    );
    library.setSongLiked(song, liked.contains(song.id));
    personal.recordLike(song, liked.contains(song.id));
    community.like(song, liked.contains(song.id));
    unawaited(_updateLikedUploads([song], liked.contains(song.id)));
    notifyListeners();
  }

  List<Song> librarySongs(MediaCollection collection) {
    library.rememberSongs([
      ...songs,
      ..._recentStreamSongs,
      ...providerSongs,
      ...personal.localTracks.values,
      ...personal.offlineTracks.values,
    ]);
    return visibleSongs(
      library.collection(collection).map((item) => item.song),
    );
  }

  List<Song> communitySongs(MediaCollection collection) => community
      .collection(collection, catalogue: [...songs, ...providerSongs])
      .where(personal.accepts)
      .toList();

  Future<void> toggleShuffle() async {
    playback.queue.setShuffle(!playback.queue.shuffled);
    await playback.queueChanged();
  }

  Future<void> toggleRepeat() async {
    final modes = MusicRepeat.values;
    await playback.setRepeat(
      modes[(playback.queue.repeat.index + 1) % modes.length],
    );
  }

  void setDarkMode(bool value) {
    darkMode = value;
    _prefs.setBool('darkMode', value);
    notifyListeners();
  }

  void setBrowserPillText(int slot, String value) {
    if (slot == 1) {
      browserPillOne = value;
      _prefs.setString('browserPillOne', value);
    } else if (slot == 2) {
      browserPillTwo = value;
      _prefs.setString('browserPillTwo', value);
    }
  }

  /// Turns activity notifications on or off for this phone.
  Future<void> setPushEnabled(bool value) async {
    pushEnabled = value;
    unawaited(_prefs.setBool('pushEnabled', value));
    notifyListeners();
    await (value ? phone?.enablePush() : phone?.disablePush());
  }

  // ── Shared catalogue ─────────────────────────────────────────────────────

  Future<void> _startCatalog() async {
    if (_firestore == null || _catalogSubs.isNotEmpty || _catalogStarting) {
      return;
    }
    _catalogStarting = true;
    try {
      await _loadCatalogCache();
    } finally {
      _catalogStarting = false;
    }
    if (_auth?.currentUser == null) return;
    _listenToCatalog();
    _restoreAccountUploads();
    unawaited(_flushCloudCleanup());
  }

  void _listenToCatalog() {
    final firestore = _firestore;
    if (firestore == null || _catalogSubs.isNotEmpty) return;
    // Only songs changed since the last sync are read. A two-minute overlap
    // covers writes that commit slightly out of order.
    final since = math.max(0, _catalogSyncedAt - 120000);
    _catalogSubs
      ..add(
        firestore.collection('categories').snapshots().listen((snapshot) {
          categories = snapshot.docs.map((doc) {
            final row = doc.data();
            return MusicCategory(
              id: doc.id,
              name: row['name'] as String? ?? 'Untitled',
              ownerUid: row['ownerUid'] as String? ?? '',
            );
          }).toList()..sort(_byName);
          notifyListeners();
          unawaited(_drainLikedUploads());
        }, onError: _onCatalogError),
      )
      ..add(
        firestore
            .collection('songs')
            .where(
              'updatedAt',
              isGreaterThan: Timestamp.fromMillisecondsSinceEpoch(since),
            )
            .orderBy('updatedAt')
            .snapshots()
            .listen(_applySongChanges, onError: _onCatalogError),
      );
  }

  void _applySongChanges(QuerySnapshot<Map<String, dynamic>> snapshot) {
    if (snapshot.docChanges.isEmpty && catalogLoaded) return;
    final byId = {for (final song in songs) song.id: song};
    final gone = <String>{};
    for (final change in snapshot.docChanges) {
      final doc = change.doc;
      final row = doc.data();
      if (change.type == DocumentChangeType.removed || row == null) {
        // Songs are soft-deleted, so this only happens when a document is
        // removed by hand in the Firebase console.
        byId.remove(doc.id);
        gone.add(doc.id);
        continue;
      }
      final updatedAt = row['updatedAt'];
      if (updatedAt is Timestamp) {
        _catalogSyncedAt = math.max(
          _catalogSyncedAt,
          updatedAt.millisecondsSinceEpoch,
        );
      }
      if (row['deleted'] == true) {
        byId.remove(doc.id);
        gone.add(doc.id);
      } else {
        byId[doc.id] = _songFromRow(doc.id, row);
      }
    }
    songs = byId.values.toList()..sort(_newestFirst);
    catalogLoaded = true;
    notifyListeners();
    _scheduleCatalogSave();
    unawaited(forgetDeletedSongs(gone));
  }

  /// Songs the administrator deleted on another phone leave this one's
  /// likes, recents, queue and playlists too. Only songs still listed here
  /// are touched, so old deletions seen on a first sync cost nothing.
  @visibleForTesting
  Future<void> forgetDeletedSongs(Set<String> ids) async {
    if (ids.isEmpty) return;
    final listed = {
      ...liked,
      ...recentSongIds,
      ...playback.queue.tracks.map((song) => song.id),
      ...library.entries.map((entry) => entry.song.id),
      for (final playlist in personal.playlists)
        ...playlist.tracks.map((song) => song.id),
    };
    await _forgetSongs(ids.where(listed.contains).toSet());
  }

  void _stopCatalog() {
    for (final subscription in _catalogSubs) {
      subscription.cancel();
    }
    _catalogSubs.clear();
    if (_catalogSaveTimer?.isActive ?? false) {
      _catalogSaveTimer!.cancel();
      unawaited(_saveCatalogCache());
    }
    categories = const [];
    songs = const [];
    _catalogSyncedAt = 0;
    catalogLoaded = _firestore == null;
  }

  /// Re-subscribes to the catalogue, e.g. after a network or rules error.
  Future<void> refreshCatalog() async {
    if (uid == null) return;
    for (final subscription in _catalogSubs) {
      await subscription.cancel();
    }
    _catalogSubs.clear();
    _listenToCatalog();
  }

  void _onCatalogError(Object error) {
    catalogLoaded = true;
    notice = error is FirebaseException
        ? _firebaseMessage(error, operation: 'Library load')
        : 'Could not load the library: $error';
    notifyListeners();
  }

  Future<File?> _catalogCacheFile() async {
    if (kIsWeb) return null;
    final directory = await getApplicationSupportDirectory();
    return File(path.join(directory.path, 'catalog_cache_v1.json'));
  }

  Future<void> _loadCatalogCache() async {
    try {
      final file = await _catalogCacheFile();
      if (file == null || !await file.exists()) return;
      final data = jsonDecode(await file.readAsString());
      if (data is! Map<String, dynamic>) return;
      final rows = data['songs'];
      songs = [
        if (rows is List)
          for (final row in rows)
            if (row is Map<String, dynamic>) Song.fromJson(row),
      ].whereType<Song>().toList()..sort(_newestFirst);
      _catalogSyncedAt = (data['syncedAt'] as num?)?.toInt() ?? 0;
      if (songs.isNotEmpty) catalogLoaded = true;
      notifyListeners();
    } catch (_) {
      // A damaged cache only costs one full re-sync.
      songs = const [];
      _catalogSyncedAt = 0;
    }
  }

  void _scheduleCatalogSave() {
    _catalogSaveTimer?.cancel();
    _catalogSaveTimer = Timer(
      const Duration(seconds: 2),
      () => unawaited(_saveCatalogCache()),
    );
  }

  Future<void> _saveCatalogCache() async {
    // Capture the state before any await so a sign-out cannot empty it.
    final payload = jsonEncode({
      'syncedAt': _catalogSyncedAt,
      'songs': [for (final song in songs) song.toJson()],
    });
    try {
      final file = await _catalogCacheFile();
      if (file == null) return;
      final temporary = File('${file.path}.tmp');
      await temporary.writeAsString(payload, flush: true);
      await temporary.rename(file.path);
    } catch (error) {
      debugPrint('Catalogue cache save failed: $error');
    }
  }

  Future<MusicCategory?> createCategory(String name) async {
    final cleanName = name.trim();
    if (!_validCategoryName(cleanName)) {
      notifyListeners();
      return null;
    }
    for (final category in categories) {
      if (category.name.toLowerCase() == cleanName.toLowerCase()) {
        return category;
      }
    }
    final firestore = _firestore;
    final userId = uid;
    if (firestore == null || userId == null) {
      notice = 'Sign in with Google to create categories.';
      notifyListeners();
      return null;
    }
    try {
      final reference = await firestore.collection('categories').add({
        'name': cleanName,
        'ownerUid': userId,
        'createdAt': FieldValue.serverTimestamp(),
      });
      final category = MusicCategory(
        id: reference.id,
        name: cleanName,
        ownerUid: userId,
      );
      if (!categories.any((item) => item.id == category.id)) {
        categories = [...categories, category]..sort(_byName);
      }
      unawaited(phone?.report(categoryCreateActivity(cleanName)));
      notifyListeners();
      return category;
    } on FirebaseException catch (error) {
      notice = _firebaseMessage(error, operation: 'Category save');
      notifyListeners();
      return null;
    }
  }

  /// Renames a category owned by the listener or managed by the administrator.
  Future<bool> renameCategory(MusicCategory category, String name) async {
    final cleanName = name.trim();
    final firestore = _firestore;
    if (firestore == null || uid == null) {
      notice = 'Sign in with Google to rename categories.';
      notifyListeners();
      return false;
    }
    if (!canManageCategory(category)) {
      announce('Only the category owner or administrator can rename it.');
      return false;
    }
    if (!_validCategoryName(cleanName)) {
      notifyListeners();
      return false;
    }
    if (categories.any(
      (item) =>
          item.id != category.id &&
          item.name.toLowerCase() == cleanName.toLowerCase(),
    )) {
      notice = 'A category named "$cleanName" already exists.';
      notifyListeners();
      return false;
    }
    try {
      await firestore.collection('categories').doc(category.id).update({
        'name': cleanName,
      });
      categories = [
        for (final item in categories)
          item.id == category.id
              ? MusicCategory(
                  id: item.id,
                  name: cleanName,
                  ownerUid: item.ownerUid,
                )
              : item,
      ]..sort(_byName);
      unawaited(
        phone?.report(categoryRenameActivity(category.name, cleanName)),
      );
      notice = 'Category renamed.';
      notifyListeners();
      return true;
    } on FirebaseException catch (error) {
      notice = _firebaseMessage(error, operation: 'Category rename');
      notifyListeners();
      return false;
    }
  }

  /// Songs listed only in [category], which go when it is deleted.
  List<Song> songsOnlyIn(MusicCategory category) => songs
      .where((song) => song.categoryIds.every((id) => id == category.id))
      .where((song) => song.inCategory(category.id))
      .toList();

  /// Deletes a category the listener can manage. Songs also
  /// listed elsewhere just leave it. Songs listed only here are removed for
  /// everyone, which needs [withSongs]: the Firestore rules accept song
  /// changes only while their main category exists.
  Future<bool> deleteCategory(
    MusicCategory category, {
    bool withSongs = false,
  }) async {
    final firestore = _firestore;
    if (firestore == null || uid == null) {
      notice = 'Sign in with Google to delete categories.';
      notifyListeners();
      return false;
    }
    if (!canManageCategory(category) ||
        songsIn(category.id).any((song) => !canManageSong(song))) {
      announce(
        'Only the owner or administrator can remove this category and its songs.',
      );
      return false;
    }
    final onlyHere = songsOnlyIn(category);
    if (onlyHere.isNotEmpty && !isOwnerAdmin) {
      announce(
        'Only the administrator can delete songs. Move them to another category first.',
      );
      return false;
    }
    final elsewhere = songs
        .where(
          (song) =>
              song.inCategory(category.id) &&
              !onlyHere.any((only) => only.id == song.id),
        )
        .toList();
    if (onlyHere.isNotEmpty && !withSongs) {
      notice =
          'This category still has songs. Move them to another category first.';
      notifyListeners();
      return false;
    }
    final removed = <String>{};
    try {
      // Each song write makes the rules look up a category, and a batched
      // write allows 20 such lookups, so songs go 20 per batch, 5 at a time.
      Future<void> inBatches(
        List<Song> list,
        Future<void> Function(List<Song> batch) write,
      ) async {
        final batches = [
          for (var start = 0; start < list.length; start += 20)
            list.sublist(start, math.min(start + 20, list.length)),
        ];
        for (var i = 0; i < batches.length; i += 5) {
          await Future.wait([
            for (final b in batches.skip(i).take(5)) write(b),
          ]);
        }
      }

      Song leave(Song song) {
        final ids = song.categoryIds.where((id) => id != category.id).toList();
        return song.copyWith(
          categoryId: ids.first,
          extraCategoryIds: ids.skip(1).toList(),
        );
      }

      await inBatches(elsewhere, (batch) async {
        final writes = firestore.batch();
        for (final song in batch) {
          final left = leave(song);
          writes.update(firestore.collection('songs').doc(song.id), {
            'categoryId': left.categoryId,
            'categoryIds': left.categoryIds,
            'updatedAt': FieldValue.serverTimestamp(),
          });
        }
        await writes.commit();
        _editSongs({for (final song in batch) song.id}, leave);
      });
      await inBatches(
        onlyHere,
        (batch) => _softDeleteSongs(
          firestore,
          batch,
        ).then((_) => removed.addAll(batch.map((song) => song.id))),
      );
      await firestore.collection('categories').doc(category.id).delete();
      categories = categories.where((item) => item.id != category.id).toList();
      await _forgetSongs(removed);
      unawaited(
        phone?.report(
          categoryDeleteActivity(category.name, songs: removed.length),
        ),
      );
      notice = removed.isEmpty
          ? 'Category deleted.'
          : 'Deleted "${category.name}" and its ${removed.length} song${removed.length == 1 ? '' : 's'}.';
      notifyListeners();
      return true;
    } on FirebaseException catch (error) {
      // Songs deleted before the failure stay deleted.
      await _forgetSongs(removed);
      notice = _firebaseMessage(error, operation: 'Category delete');
      notifyListeners();
      return false;
    }
  }

  Future<void> _softDeleteSongs(FirebaseFirestore firestore, List<Song> batch) {
    final writes = firestore.batch();
    for (final song in batch) {
      writes.update(firestore.collection('songs').doc(song.id), {
        'deleted': true,
        'updatedAt': FieldValue.serverTimestamp(),
      });
    }
    return _queueCloudCleanup(batch.map((song) => song.id)).then((_) async {
      await writes.commit();
      unawaited(_flushCloudCleanup());
    });
  }

  /// Forgets deleted songs on this phone: the list, queue, likes, recents and
  /// the playlists it may edit. Stops playback when one of them is playing.
  Future<void> _forgetSongs(Set<String> ids) async {
    if (ids.isEmpty) return;
    if (ids.contains(playback.queue.currentId)) {
      await playback.stop();
      playback.queue.currentId = null;
    }
    library.removeSongs(ids);
    for (final id in ids) {
      playback.queue.remove(id);
      // Keep completed device downloads available after catalogue removal.
    }
    final editor = uid ?? 'guest';
    for (final playlist in personal.playlists) {
      if (!playlist.canEdit(editor) ||
          !playlist.tracks.any((s) => ids.contains(s.id))) {
        continue;
      }
      playlist
        ..tracks = playlist.tracks.where((s) => !ids.contains(s.id)).toList()
        ..updatedAt = DateTime.now().millisecondsSinceEpoch;
    }
    personal.changed();
    await playback.queueChanged();
    songs = songs.where((item) => !ids.contains(item.id)).toList();
    queue = queue.where((item) => !ids.contains(item.id)).toList();
    if (liked.any(ids.contains)) {
      liked.removeAll(ids);
      unawaited(
        _state.setStringList(_accountKey('likedSongIds'), liked.toList()),
      );
    }
    final recentCount = recentSongIds.length;
    recentSongIds.removeWhere(ids.contains);
    if (recentSongIds.length != recentCount) {
      unawaited(
        _state.setStringList(_accountKey('recentSongIds'), recentSongIds),
      );
    }
    if (ids.contains(current?.id)) {
      await _audio.stop();
      await _audioHandler?.stop();
      unawaited(phone?.setSessionActive(false));
      current = null;
    }
    _scheduleCatalogSave();
  }

  // ── Public uploads ───────────────────────────────────────────────────────

  String _uploadKey(String owner) => 'user:$owner:upload_queue_v1';

  Future<void> _saveUploadQueue() async {
    final owner = _uploadOwner;
    if (owner == null) return;
    await _state.setString(
      _uploadKey(owner),
      jsonEncode({
        'paused': uploadsPaused,
        'items': [
          for (final item in uploads)
            if (item.status == UploadStatus.queued ||
                item.status == UploadStatus.uploading ||
                item.status == UploadStatus.failed)
              item.toQueueJson(),
        ],
      }),
    );
  }

  void _restoreAccountUploads() {
    final owner = uid;
    if (owner == null || owner != _accountUid || _uploadOwner == owner) return;
    _uploadOwner = owner;
    _uploadSwitching = false;
    try {
      final row =
          jsonDecode(_state.getString(_uploadKey(owner)) ?? '{}') as Map;
      uploadsPaused = row['paused'] == true;
      uploads = [
        for (final item in (row['items'] as List? ?? []).whereType<Map>())
          UploadItem.fromQueueJson(Map<String, dynamic>.from(item)),
      ];
    } catch (error) {
      debugPrint('Restoring uploads: $error');
      uploads = const [];
    }
    notifyListeners();
    if (!uploadsPaused && uploading) unawaited(_drainUploads());
  }

  Future<void> _suspendAccountUploads() async {
    if (_uploadOwner == null) return;
    _uploadSwitching = true;
    _uploadRecovery.clear(reset: true);
    _pullBack(UploadStatus.queued);
    await _uploadStagingFinished?.future;
    await _uploadDrainFinished?.future;
    await _saveUploadQueue();
    uploads = const [];
    _uploadOwner = null;
    uploadsPaused = false;
    _uploadsDismiss?.cancel();
  }

  Future<void> _stageUpload(UploadItem item, String owner) async {
    if (!_state.hasDatabase || kIsWeb || item.path.startsWith('content://')) {
      return;
    }
    final root = await getApplicationSupportDirectory();
    final folder = await Directory(
      path.join(
        root.path,
        'upload_queue',
        musicStorageId(owner),
        item.catalogId!,
      ),
    ).create(recursive: true);
    final source = item.path;
    final target = path.join(folder.path, 'audio${path.extension(item.name)}');
    if (path.equals(source, target)) return;
    final saved = File(target);
    if (!await saved.exists() || await saved.length() != item.sizeBytes) {
      final partial = await File(source).copy('$target.part');
      await partial.rename(target);
    }
    item.path = saved.path;
    discardTemporaryCopy(source);
  }

  /// Uploads [items] into [categoryId] and any [extraCategoryIds], a few files
  /// at a time. Progress is reported through [uploads].
  Future<void> startUploads(
    List<UploadItem> items, {
    required String categoryId,
    List<String> extraCategoryIds = const [],
  }) async {
    if (items.isEmpty) return;
    if (items.any((item) => uploadKindFor(item.name) != 'audio')) {
      announce(
        'Library uploads support audio only. Videos cannot be uploaded.',
      );
      return;
    }
    if (categoryById(categoryId) == null) {
      notice = 'Choose a category.';
      notifyListeners();
      return;
    }
    final owner = uid;
    if (owner == null ||
        _firestore == null ||
        owner != _accountUid ||
        _uploadSwitching) {
      notice = 'Sign in with Google to upload.';
      notifyListeners();
      return;
    }
    if (!uploadsConfigured) {
      notice =
          'Uploads are not set up yet. Add the Cloudinary cloud name and upload preset.';
      notifyListeners();
      return;
    }
    if (uploading) {
      notice = 'Wait for the current uploads to finish.';
      notifyListeners();
      return;
    }
    // The last batch's files are cleaned up, except ones picked again now.
    final keep = {
      for (final item in items) ...[item.path, ?item.original?.path],
    };
    for (final item in uploads) {
      discardPicked(item, keep: keep);
    }
    final extra = [
      for (final id in extraCategoryIds.toSet())
        if (id != categoryId && categoryById(id) != null) id,
    ].take(maxSongCategories - 1).toList();
    for (final item in items) {
      item
        ..catalogId ??= _firestore.collection('songs').doc().id
        ..categoryId = categoryId
        ..extraCategoryIds = extra
        ..status = UploadStatus.queued
        ..progress = 0
        ..error = null;
    }
    _reportedUploads.clear();
    _uploadRecovery.clear(reset: true);
    uploadsPaused = false;
    _uploadOwner = owner;
    uploads = List.of(items);
    final stagingFinished = _uploadStagingFinished = Completer<void>();
    try {
      await _saveUploadQueue();
      for (final item in items) {
        try {
          await _stageUpload(item, owner);
        } on FileSystemException catch (error) {
          item
            ..status = UploadStatus.failed
            ..error = 'Could not save the upload file: ${error.message}';
        }
        await _saveUploadQueue();
      }
      await _saveUploadQueue();
    } catch (error) {
      announce('Could not save upload queue: $error');
      return;
    } finally {
      stagingFinished.complete();
    }
    notifyListeners();
    await _drainUploads();
  }

  Future<void> retryFailedUploads() async {
    for (final item in uploads) {
      if (item.status == UploadStatus.failed) {
        item
          ..status = UploadStatus.queued
          ..progress = 0
          ..error = null;
      }
    }
    notifyListeners();
    await _saveUploadQueue();
    if (uploadsWaiting) {
      await resumeUploads();
      return;
    }
    await _drainUploads();
  }

  /// Pauses the batch: nothing new starts, and files in flight are pulled back
  /// to wait in the queue.
  void pauseUploads() {
    if (!uploading || uploadsPaused) return;
    uploadsPaused = true;
    _uploadRecovery.clear();
    _pullBack(UploadStatus.queued);
    unawaited(_saveUploadQueue());
    notifyListeners();
  }

  Future<void> resumeUploads() async {
    if (_uploadsDisposed || (!uploadsPaused && !uploadsWaiting)) return;
    uploadsPaused = false;
    _uploadRecovery.clear();
    for (final item in uploads) {
      if (item.status == UploadStatus.queued) item.error = null;
    }
    notifyListeners();
    await _saveUploadQueue();
    await _drainUploads();
  }

  /// Stops the batch for good. Songs already in nexMusic stay; the rest are
  /// not sent.
  void cancelUploads() {
    if (!uploading) return;
    uploadsPaused = false;
    _uploadRecovery.clear(reset: true);
    for (final item in uploads) {
      if (item.status == UploadStatus.queued) {
        item.status = UploadStatus.cancelled;
        discardPicked(item);
      }
    }
    _pullBack(UploadStatus.cancelled);
    unawaited(_saveUploadQueue());
    notifyListeners();
    // A paused batch has no worker left to sum it up.
    if (!_drainingUploads) _finishUploads();
  }

  /// Pulls back every file still on its way to Cloudinary. A file that has
  /// already reached Cloudinary is left to finish, so no upload is stranded
  /// without its catalogue entry.
  void _pullBack(UploadStatus to) {
    for (final item in uploads) {
      if (item.status != UploadStatus.uploading || item.uploadedUrl != null) {
        continue;
      }
      _stopTo[item] = to;
      _uploadClients[item]?.close(force: true);
    }
  }

  /// Forgets a finished batch and removes the picker's copies from the cache.
  void clearUploads() {
    if (uploading) return;
    for (final item in uploads) {
      discardPicked(item);
    }
    uploads = const [];
    unawaited(_saveUploadQueue());
    notifyListeners();
    unawaited(_drainLikedUploads());
  }

  Future<void> _drainUploads() async {
    if (_uploadsDisposed ||
        _uploadSwitching ||
        _uploadOwner != uid ||
        uploadsPaused ||
        uploadsWaiting) {
      return;
    }
    if (_drainingUploads) {
      _uploadDrainAgain = true;
      return;
    }
    _drainingUploads = true;
    final finished = _uploadDrainFinished = Completer<void>();
    Future<void> worker() async {
      while (true) {
        if (_uploadsDisposed ||
            _uploadSwitching ||
            _uploadOwner != uid ||
            uploadsPaused ||
            uploadsWaiting) {
          return;
        }
        UploadItem? next;
        for (final item in uploads) {
          if (item.status == UploadStatus.queued) {
            next = item;
            break;
          }
        }
        if (next == null) return;
        await _uploadOne(next);
      }
    }

    try {
      // The network is the bottleneck, but per-file request overhead makes
      // strictly one-at-a-time uploads slow for large batches.
      await Future.wait([for (var i = 0; i < 3; i++) worker()]);
    } finally {
      // The upload screen and home banner show the summary inside the app;
      // the notification covers a phone that is in a pocket.
      _drainingUploads = false;
      finished.complete();
      if (!_uploadsDisposed && !_uploadSwitching) {
        notifyListeners();
        _finishUploads();
        if (_uploadDrainAgain && !uploadsPaused && !uploadsWaiting) {
          _uploadDrainAgain = false;
          scheduleMicrotask(() => unawaited(_drainUploads()));
        }
      }
    }
  }

  Future<void> _uploadOne(UploadItem item) async {
    item
      ..status = UploadStatus.uploading
      ..progress = 0
      ..error = null;
    notifyListeners();
    final user = _auth?.currentUser;
    final firestore = _firestore;
    try {
      if (user == null ||
          firestore == null ||
          user.uid != _uploadOwner ||
          _uploadSwitching) {
        throw const _UploadFailure('Sign in with Google again.');
      }
      final kind = uploadKindFor(item.name);
      if (kind == null || kind != 'audio') {
        throw const _UploadFailure('Library uploads support audio only.');
      }
      if (item.sizeBytes >= maxUploadBytes) {
        throw const _UploadFailure('Files over 100 MB cannot be uploaded.');
      }
      var title = item.title.trim();
      if (title.isEmpty) {
        title = withoutTrackNumber(path.basenameWithoutExtension(item.name));
      }
      if (title.length > 160) title = title.substring(0, 160);

      // The same title and size already in the catalogue is a duplicate.
      final duplicate = songs.any(
        (song) =>
            song.sizeBytes == item.sizeBytes &&
            song.title.toLowerCase() == title.toLowerCase(),
      );
      if (duplicate && item.uploadedUrl == null) {
        item.status = UploadStatus.skipped;
        discardPicked(item);
        return;
      }

      if (item.uploadedUrl == null) {
        await _stageUpload(item, user.uid);
        // Files from the native chooser are content URIs. Each is copied into
        // the cache only while it uploads, so a big batch never fills the
        // phone and Android cannot evict files still waiting in the queue.
        final chosen = item.path.startsWith('content://');
        final phone = this.phone;
        if (chosen && phone == null) {
          throw const _UploadFailure('Pick this file again to upload it.');
        }
        final localPath = chosen
            ? await phone!.copyToCache(item.path, item.name)
            : item.path;
        try {
          final hash = item.contentHash = await musicFileHash(File(localPath));
          if (_uploadSwitching ||
              _stopTo.containsKey(item) ||
              uid != user.uid) {
            throw const _UploadFailure('Upload paused.');
          }
          final holder = _hashHolders[hash];
          final heldElsewhere =
              holder != null &&
              !identical(holder, item) &&
              uploads.contains(holder) &&
              const {
                UploadStatus.queued,
                UploadStatus.uploading,
                UploadStatus.done,
              }.contains(holder.status);
          if (!heldElsewhere) _hashHolders[hash] = item;
          if (heldElsewhere || !await _claimUploadFingerprint(item, user.uid)) {
            item.status = UploadStatus.skipped;
            item.error =
                'This audio file already exists in the library or upload queue.';
            discardPicked(item);
            return;
          }
          await _saveUploadQueue();
          if (!item.artistRead && item.artist.isEmpty && phone != null) {
            item.artistRead = true;
            try {
              item.artist = await phone
                  .readMediaArtist(localPath)
                  .timeout(const Duration(seconds: 5));
            } catch (_) {}
          }
          final result = await _sendToCloudinary(
            item,
            localPath,
          ).timeout(const Duration(minutes: 20));
          item
            ..uploadedUrl = result.url
            ..uploadedPublicId = result.publicId
            ..durationMs = result.durationMs;
          await _saveUploadQueue();
        } finally {
          if (chosen) discardTemporaryCopy(localPath);
        }
      }

      if (uid != user.uid || _uploadSwitching) {
        item.status = UploadStatus.queued;
        return;
      }

      final reference = firestore.collection('songs').doc(item.catalogId);
      item.catalogId = reference.id;
      final ownerName = _ownerName(user);
      final url = playbackUrlFor(item.uploadedUrl!);
      Map<String, dynamic>? existingRow;
      await firestore
          .runTransaction((transaction) async {
            final existing = (await transaction.get(reference)).data();
            existingRow = existing;
            if (existing != null) {
              if (existing['ownerUid'] != user.uid ||
                  existing['publicId'] != item.uploadedPublicId) {
                throw const _UploadFailure(
                  'The saved upload does not match this file. Pick it again.',
                );
              }
              return;
            }
            transaction.set(reference, {
              'title': title,
              'kind': kind,
              'categoryId': item.categoryId,
              // Only uploads in several categories need the list.
              if (item.extraCategoryIds.isNotEmpty)
                'categoryIds': [item.categoryId, ...item.extraCategoryIds],
              'url': url,
              'publicId': item.uploadedPublicId,
              if (item.contentHash != null) 'contentHash': item.contentHash,
              'sizeBytes': item.sizeBytes,
              'durationMs': item.durationMs,
              'ownerUid': user.uid,
              'ownerName': ownerName,
              'createdAt': FieldValue.serverTimestamp(),
              'updatedAt': FieldValue.serverTimestamp(),
              'deleted': false,
            });
          })
          .timeout(const Duration(seconds: 45));
      if (_uploadsDisposed) return;
      if (existingRow?['deleted'] == true) {
        item
          ..status = UploadStatus.skipped
          ..progress = 1;
        discardPicked(item);
        return;
      }
      _upsertSong(
        existingRow != null
            ? _songFromRow(reference.id, existingRow!)
            : Song(
                id: reference.id,
                title: title,
                kind: kind,
                url: url,
                categoryId: item.categoryId,
                extraCategoryIds: item.extraCategoryIds,
                ownerUid: user.uid,
                ownerName: ownerName,
                publicId: item.uploadedPublicId,
                sizeBytes: item.sizeBytes,
                durationMs: item.durationMs,
                createdAt: DateTime.now(),
              ),
      );
      item
        ..title = existingRow?['title'] as String? ?? title
        ..status = UploadStatus.done
        ..progress = 1;
      final saved = songs.firstWhere((song) => song.id == reference.id);
      if (item.artist.isNotEmpty) setSongArtist(saved, item.artist);
      unawaited(_nameOnCloudinary([saved]));
      if (saved.recordingId.isEmpty) {
        unawaited(_addSongDetails(saved, artistHint: item.artist));
      }
      _uploadRecovery.clear(reset: true);
      discardPicked(item);
    } catch (error) {
      if (!_stopTo.containsKey(item) && !_uploadsDisposed) {
        final temporary =
            isTemporaryTransferError(error) ||
            (error is FirebaseException &&
                {
                  'unavailable',
                  'deadline-exceeded',
                  'resource-exhausted',
                  'aborted',
                }.contains(error.code));
        if (temporary) {
          if (!uploadsPaused) {
            _uploadRecovery.wait(
              error is FirebaseException
                  ? TimeoutException('The catalogue could not be reached.')
                  : error,
            );
          }
          item
            ..status = UploadStatus.queued
            ..progress = 0
            ..error = uploadsPaused
                ? 'Uploads paused'
                : _uploadRecovery.message;
          _uploadClients[item]?.close(force: true);
          _pullBack(UploadStatus.queued);
        } else {
          item
            ..status = UploadStatus.failed
            ..error = switch (error) {
              _UploadFailure() => error.message,
              FirebaseException() => _firebaseMessage(error, operation: 'Save'),
              PathNotFoundException() =>
                'The file is no longer on the phone. Pick it again.',
              FileSystemException() =>
                'Could not read the file: ${error.message}',
              FormatException() =>
                'Unexpected reply from Cloudinary. Try again.',
              _ => transferErrorMessage(error),
            };
        }
      }
    } finally {
      final stop = _stopTo.remove(item);
      if (stop != null && item.uploadedUrl == null) {
        item
          ..status = stop
          ..progress = 0
          ..error = null;
        if (stop == UploadStatus.cancelled) discardPicked(item);
      }
      if (!_uploadsDisposed) notifyListeners();
      await _saveUploadQueue();
    }
  }

  /// Claims the file's fingerprint for this upload. False means the same audio
  /// is already in the Library or being uploaded by someone else.
  Future<bool> _claimUploadFingerprint(UploadItem item, String owner) async {
    final firestore = _firestore!;
    final reference = firestore
        .collection('songFingerprints')
        .doc(item.contentHash);
    return firestore.runTransaction((transaction) async {
      final existing = (await transaction.get(reference)).data();
      if (existing != null && existing['songId'] != item.catalogId) {
        final song = (await transaction.get(
          firestore.collection('songs').doc(existing['songId'] as String),
        )).data();
        final updated = existing['updatedAt'];
        final expired =
            updated is Timestamp &&
            updated.toDate().isBefore(
              DateTime.now().subtract(const Duration(days: 1)),
            );
        // This account's own claim whose song was never saved (a cancelled
        // or failed upload) is reused, so picking the file again works.
        final abandoned = song == null && existing['ownerUid'] == owner;
        if (song?['deleted'] != true &&
            !(song == null && expired) &&
            !abandoned) {
          return false;
        }
      }
      if (uid != owner || _uploadSwitching) {
        throw const _UploadFailure('Account changed.');
      }
      transaction.set(reference, {
        'songId': item.catalogId,
        'ownerUid': owner,
        'updatedAt': FieldValue.serverTimestamp(),
      });
      return true;
    });
  }

  /// Sends one file to Cloudinary as an unsigned upload with byte progress.
  Future<({String url, String publicId, int durationMs})> _sendToCloudinary(
    UploadItem item,
    String filePath,
  ) async {
    final file = File(filePath);
    final length = await file.length();
    if (length == 0) throw const _UploadFailure('The file is empty.');
    final boundary = '----nexmusic${DateTime.now().microsecondsSinceEpoch}';
    String field(String name, String value) =>
        '--$boundary\r\nContent-Disposition: form-data; name="$name"\r\n\r\n$value\r\n';
    // The original name can hold characters that break a header; Cloudinary
    // assigns its own id anyway.
    final extension = path.extension(item.name).toLowerCase();
    final head = utf8.encode(
      '${field('upload_preset', cloudinaryUploadPreset)}'
      '${field('folder', 'nexmusic')}'
      '${field('public_id', item.contentHash ?? item.catalogId!)}'
      '--$boundary\r\n'
      'Content-Disposition: form-data; name="file"; filename="upload$extension"\r\n'
      'Content-Type: application/octet-stream\r\n\r\n',
    );
    final tail = utf8.encode('\r\n--$boundary--\r\n');
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 30);
    // Paused or cancelled before the file started on its way.
    if (_stopTo.containsKey(item)) {
      client.close(force: true);
      throw const _UploadFailure('Stopped.');
    }
    _uploadClients[item] = client;
    try {
      final request = await client.postUrl(
        Uri.https(
          'api.cloudinary.com',
          '/v1_1/$cloudinaryCloudName/video/upload',
        ),
      );
      request.headers.set(
        HttpHeaders.contentTypeHeader,
        'multipart/form-data; boundary=$boundary',
      );
      request.contentLength = head.length + length + tail.length;
      request.add(head);
      var sent = 0;
      var reported = 0.0;
      await request.addStream(
        file.openRead().map((chunk) {
          if (_uploadsDisposed) throw const _UploadFailure('Stopped.');
          sent += chunk.length;
          final fraction = sent / length;
          // Chunks arrive many times a second; repaint per 1% of progress.
          if (fraction - reported >= 0.01 || sent == length) {
            reported = fraction;
            item.progress = fraction;
            notifyListeners();
          }
          return chunk;
        }),
      );
      request.add(tail);
      final response = await request.close().timeout(
        const Duration(seconds: 60),
      );
      final body = await response
          .transform(utf8.decoder)
          .timeout(const Duration(seconds: 60))
          .join();
      if (TransferHttpException(response.statusCode).retryable) {
        throw TransferHttpException(response.statusCode);
      }
      final decoded = jsonDecode(body);
      final json = decoded is Map<String, dynamic>
          ? decoded
          : const <String, dynamic>{};
      if (response.statusCode != HttpStatus.ok) {
        final error = json['error'];
        final message = error is Map
            ? '${error['message']}'
            : 'HTTP ${response.statusCode}';
        throw _UploadFailure('Cloudinary: $message');
      }
      final url = json['secure_url'];
      final publicId = json['public_id'];
      if (url is! String || publicId is! String) {
        throw const _UploadFailure(
          'Cloudinary did not return a link for the file.',
        );
      }
      final seconds = json['duration'];
      return (
        url: url,
        publicId: publicId,
        durationMs: seconds is num ? (seconds * 1000).round() : 0,
      );
    } finally {
      if (identical(_uploadClients[item], client)) _uploadClients.remove(item);
      client.close(force: true);
    }
  }

  void _upsertSong(Song song) {
    songs = [
      song,
      for (final item in songs)
        if (item.id != song.id) item,
    ]..sort(_newestFirst);
    _scheduleCatalogSave();
  }

  /// Deletes an upload's copies in the cache and gives back read access to
  /// files chosen with the native chooser. Paths in [keep] are left alone.
  void discardPicked(UploadItem item, {Set<String> keep = const {}}) {
    for (final filePath in [item.path, ?item.original?.path]) {
      if (keep.contains(filePath)) continue;
      if (filePath.startsWith('content://')) {
        unawaited(phone?.releaseUri(filePath));
      } else {
        discardTemporaryCopy(filePath);
        if (_state.hasDatabase && !kIsWeb) {
          unawaited(
            getApplicationSupportDirectory()
                .then((root) async {
                  if (path.isWithin(
                    path.join(root.path, 'upload_queue'),
                    filePath,
                  )) {
                    final file = File(filePath);
                    if (await file.exists()) await file.delete();
                  }
                })
                .catchError((Object _) {}),
          );
        }
      }
    }
  }

  /// Applies [edit] to the listed songs with [ids] and to the one playing.
  void _editSongs(Set<String> ids, Song Function(Song song) edit) {
    songs = [
      for (final item in songs) ids.contains(item.id) ? edit(item) : item,
    ];
    if (current != null && ids.contains(current!.id)) current = edit(current!);
    for (var index = 0; index < playback.queue.tracks.length; index++) {
      final song = playback.queue.tracks[index];
      if (ids.contains(song.id)) playback.queue.tracks[index] = edit(song);
    }
    queue = List.of(playback.queue.tracks);
    if (current != null && ids.contains(current!.id)) {
      _audioHandler?.mediaItem.add(_mediaItem(current!));
    }
    _saveQueue();
    _scheduleCatalogSave();
  }

  /// Uploads whose titles start with a track number.
  List<Song> get songsWithTrackNumbers => [
    for (final song in songs)
      if (withoutTrackNumber(song.title, allLeadingNumbers: true) != song.title)
        song,
  ];

  /// Uploads stored on Cloudinary, which can be named after their songs.
  List<Song> get cloudinarySongs => [
    for (final song in songs)
      if (song.publicId?.startsWith('nexmusic/') == true) song,
  ];

  /// Owner tool: removes the track number from every title, then names each
  /// file in the Cloudinary Media Library after its song. [onProgress] gets
  /// the finished share from 0 to 1.
  Future<void> cleanUpSongNames({
    void Function(double done)? onProgress,
  }) async {
    final firestore = _firestore;
    if (!isOwnerAdmin || firestore == null) return;
    // The rules only accept edits of songs whose category still exists.
    final renamed = [
      for (final song in songsWithTrackNumbers)
        if (categoryById(song.categoryId) != null) song,
    ];
    final total = math.max(1, renamed.length + cloudinarySongs.length);
    try {
      for (var start = 0; start < renamed.length; start += 200) {
        final batch = renamed.sublist(
          start,
          math.min(start + 200, renamed.length),
        );
        final writes = firestore.batch();
        for (final song in batch) {
          writes.update(firestore.collection('songs').doc(song.id), {
            'title': withoutTrackNumber(song.title, allLeadingNumbers: true),
            'updatedAt': FieldValue.serverTimestamp(),
          });
        }
        await writes.commit();
        _editSongs(
          {for (final song in batch) song.id},
          (song) => song.copyWith(
            title: withoutTrackNumber(song.title, allLeadingNumbers: true),
          ),
        );
        onProgress?.call((start + batch.length) / total);
      }
    } on FirebaseException catch (error) {
      notice = _firebaseMessage(error, operation: 'Title clean-up');
      notifyListeners();
      return;
    }
    final files = cloudinarySongs;
    final named = await _nameOnCloudinary(
      files,
      onProgress: (sent) => onProgress?.call((renamed.length + sent) / total),
    );
    notice = [
      if (renamed.isNotEmpty)
        'Removed track numbers from ${renamed.length} title${renamed.length == 1 ? '' : 's'}.',
      named == files.length
          ? 'Named all ${files.length} files on Cloudinary.'
          : 'Named $named of ${files.length} files on Cloudinary. Run it again later for the rest.',
    ].join(' ');
    notifyListeners();
  }

  /// Names the files of [songs] in the Cloudinary Media Library after their
  /// titles. Unsigned uploads cannot, so the Worker does it with the
  /// account's API secret. Returns how many were named and never throws.
  Future<int> _nameOnCloudinary(
    List<Song> songs, {
    void Function(int sent)? onProgress,
  }) async {
    final user = _auth?.currentUser;
    final files = [
      for (final song in songs)
        if (song.publicId?.startsWith('nexmusic/') == true) song,
    ];
    if (user == null || files.isEmpty || pushWorkerUrl.isEmpty) return 0;
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 15);
    var named = 0;
    try {
      for (var start = 0; start < files.length; start += 20) {
        final batch = files.sublist(start, math.min(start + 20, files.length));
        final token = await user.getIdToken();
        final request = await client.postUrl(
          Uri.parse('$pushWorkerUrl/cloudinary/names'),
        );
        request.headers
          ..set(HttpHeaders.authorizationHeader, 'Bearer $token')
          ..contentType = ContentType.json;
        request.write(
          jsonEncode({
            'songs': [
              for (final song in batch)
                {'publicId': song.publicId, 'name': song.title},
            ],
          }),
        );
        final response = await request.close().timeout(
          const Duration(seconds: 60),
        );
        final reply = jsonDecode(await response.transform(utf8.decoder).join());
        if (reply case {'named': final int count}) named += count;
        // Busy, not connected or signed out: the rest would fail the same way.
        if (response.statusCode != HttpStatus.ok) break;
        onProgress?.call(start + batch.length);
      }
    } catch (error) {
      debugPrint('Cloudinary names failed: $error');
    } finally {
      client.close(force: true);
    }
    return named;
  }

  /// Renames an upload or changes its categories, the first of which is its
  /// main one. Only the uploader or administrator can edit it.
  Future<bool> updateSong(
    Song song, {
    required String title,
    required List<String> categoryIds,
    String? artist,
  }) async {
    final cleanTitle = title.trim();
    final ids = categoryIds.toSet().toList();
    final firestore = _firestore;
    if (firestore == null || uid == null) {
      notice = 'Sign in with Google to edit songs.';
      notifyListeners();
      return false;
    }
    if (!canManageSong(song)) {
      announce('Only the uploader or administrator can edit this song.');
      return false;
    }
    if (!_validTitle(cleanTitle)) {
      notifyListeners();
      return false;
    }
    if (ids.isEmpty || ids.any((id) => categoryById(id) == null)) {
      notice = 'Choose a category.';
      notifyListeners();
      return false;
    }
    if (ids.length > maxSongCategories) {
      notice = 'A song can be in up to $maxSongCategories categories.';
      notifyListeners();
      return false;
    }
    final categoryId = ids.first;
    final extra = ids.skip(1).toList();
    try {
      await firestore.collection('songs').doc(song.id).update({
        'title': cleanTitle,
        'categoryId': categoryId,
        // Songs in one category keep the shape older app versions write.
        if (extra.isNotEmpty || song.extraCategoryIds.isNotEmpty)
          'categoryIds': ids,
        'updatedAt': FieldValue.serverTimestamp(),
      });
      _editSongs(
        {song.id},
        (item) => item.copyWith(
          title: cleanTitle,
          categoryId: categoryId,
          extraCategoryIds: extra,
        ),
      );
      if (artist != null) setSongArtist(song, artist);
      if (cleanTitle != song.title) {
        unawaited(_nameOnCloudinary([song.copyWith(title: cleanTitle)]));
      }
      final activity = songEditActivity(
        oldTitle: song.title,
        newTitle: cleanTitle,
        movedTo: setEquals(ids.toSet(), song.categoryIds.toSet())
            ? null
            : ids.map(categoryName).join(', '),
      );
      if (activity != null) unawaited(phone?.report(activity));
      notice = 'Song updated.';
      notifyListeners();
      return true;
    } on FirebaseException catch (error) {
      notice = _firebaseMessage(error, operation: 'Update');
      notifyListeners();
      return false;
    }
  }

  /// Removes an upload and queues authenticated Cloudinary cleanup.
  Future<bool> deleteSong(Song song) async {
    final firestore = _firestore;
    if (firestore == null || uid == null) {
      notice = 'Sign in with Google to delete songs.';
      notifyListeners();
      return false;
    }
    if (!canDeleteSong(song)) {
      announce('Only the administrator can delete songs.');
      return false;
    }
    try {
      await _queueCloudCleanup([song.id]);
      // A soft delete lets other phones sync the removal cheaply.
      await firestore.collection('songs').doc(song.id).update({
        'deleted': true,
        'updatedAt': FieldValue.serverTimestamp(),
      });
      await _forgetSongs({song.id});
      unawaited(_flushCloudCleanup());
      unawaited(phone?.report(songDeleteActivity(song.title)));
      notice = 'Song removed for everyone.';
      notifyListeners();
      return true;
    } on FirebaseException catch (error) {
      notice = _firebaseMessage(error, operation: 'Delete');
      notifyListeners();
      return false;
    }
  }

  // ── Offline songs ────────────────────────────────────────────────────────

  /// Saves a song on this phone so it plays without internet. On Android it
  /// goes into the shared Music/nexMusic folder.
  Future<void> downloadSong(Song song) async {
    try {
      await downloads.enqueue([song]);
      final job = downloads.jobs[song.id];
      announce(
        downloads.waitingMessage ??
            (downloads.paused
                ? 'Downloads paused. Resume from Downloads.'
                : job == null
                ? 'This song is already on your device.'
                : 'Download queued. View progress in Downloads.'),
      );
    } catch (e) {
      announce('$e');
    }
  }

  Future<void> removeSongDownload(Song song) => downloads.remove(song.id);

  Future<void> _saveOfflineSongs() => downloads.saveIndex();

  /// Android phones keep downloads in the shared Music/nexMusic folder, where
  /// file managers and other players can see them.
  bool get _canUseMusicFolder =>
      phone != null &&
      !kIsWeb &&
      defaultTargetPlatform == TargetPlatform.android;

  Future<String?> _saveInMusicFolder(
    File file,
    Song song, {
    String? account,
  }) async {
    final name = musicFileName(song, file.path);
    if (name == null) return null;
    final extension = path.extension(name);
    final uniqueName =
        '${path.basenameWithoutExtension(name)} [${musicStorageId('${account ?? _accountUid}:${song.id}').substring(0, 16)}]$extension';
    return phone!.saveToMusicFolder(
      file.path,
      name: uniqueName,
      mimeType: musicMimeType(uniqueName),
    );
  }

  /// Android 10 and older ask once for storage access before the first
  /// download. Newer versions need no permission and answer at once.
  Future<void> _askForMusicFolderOnce() async {
    const key = 'musicFolderAsked';
    if (_prefs.getBool(key) == true) return;
    await _prefs.setBool(key, true);
    await phone!.musicFolderReady(ask: true);
  }

  Timer? _moveDownloadsTimer;
  bool _movingDownloads = false;

  /// Moves songs downloaded by earlier versions into Music/nexMusic a little
  /// after launch, so the move never slows the app down.
  void _scheduleMoveDownloads() {
    if (!_canUseMusicFolder) return;
    _moveDownloadsTimer?.cancel();
    _moveDownloadsTimer = Timer(
      const Duration(seconds: 8),
      () => unawaited(moveDownloadsToMusicFolder()),
    );
  }

  /// Moves downloads still in the app's own storage into Music/nexMusic. It
  /// never asks for permission; a song that cannot move is tried next launch.
  Future<void> moveDownloadsToMusicFolder() async {
    if (!_canUseMusicFolder || _movingDownloads || _uploadsDisposed) return;
    _movingDownloads = true;
    final account = personal;
    try {
      if (!await phone!.musicFolderReady()) return;
      final root = path.join(
        (await getApplicationDocumentsDirectory()).path,
        'offline_songs',
      );
      var moved = false;
      for (final entry in offlineSongs.entries.toList()) {
        if (account != personal || _uploadsDisposed) break;
        if (!path.isWithin(root, entry.value)) continue;
        final song = personal.offlineTracks[entry.key] ?? songById(entry.key);
        final file = File(entry.value);
        if (song == null || song.isVideo || !await file.exists()) continue;
        try {
          final saved = await _saveInMusicFolder(file, song);
          if (saved == null ||
              account != personal ||
              offlineSongs[entry.key] != entry.value) {
            continue;
          }
          offlineSongs[entry.key] = saved;
          moved = true;
          await _saveOfflineSongs();
          try {
            await file.delete();
          } on FileSystemException catch (_) {}
        } catch (_) {
          // This song stays in the app's storage for now.
        }
      }
      if (moved && !_uploadsDisposed) {
        await downloads.measureStorage();
        notifyListeners();
      }
    } finally {
      _movingDownloads = false;
    }
  }

  // ── Helpers ──────────────────────────────────────────────────────────────

  bool _validTitle(String title) {
    if (title.isEmpty) {
      notice = 'Title cannot be empty.';
      return false;
    }
    if (title.length > 160) {
      notice = 'Titles can be at most 160 characters.';
      return false;
    }
    return true;
  }

  bool _validCategoryName(String name) {
    if (name.isEmpty) {
      notice = 'Category name cannot be empty.';
      return false;
    }
    if (name.length > 40) {
      notice = 'Category names can be at most 40 characters.';
      return false;
    }
    return true;
  }

  void clearNotice() {
    if (notice == null) return;
    notice = null;
    notifyListeners();
  }

  /// Shows [message] like any other notice, for work that carries on after
  /// the screen that started it has closed.
  void announce(String message) {
    notice = message;
    notifyListeners();
  }

  static int _byName(MusicCategory a, MusicCategory b) =>
      a.name.toLowerCase().compareTo(b.name.toLowerCase());

  /// Newest uploads first; a song whose server time is still pending sorts
  /// to the top.
  static int _newestFirst(Song a, Song b) {
    const pending = 8640000000000000;
    return (b.createdAt?.millisecondsSinceEpoch ?? pending).compareTo(
      a.createdAt?.millisecondsSinceEpoch ?? pending,
    );
  }

  static Song _songFromRow(String id, Map<String, dynamic> row) {
    return Song(
      id: id,
      title: row['title'] as String? ?? 'Untitled',
      kind: row['kind'] == 'video' ? 'video' : 'audio',
      url: row['url'] as String? ?? '',
      categoryId: row['categoryId'] as String? ?? '',
      extraCategoryIds: Song.extraCategories(
        row['categoryIds'],
        row['categoryId'] as String? ?? '',
      ),
      ownerUid: row['ownerUid'] as String? ?? '',
      ownerName: row['ownerName'] as String? ?? '',
      artist: row['artist'] as String? ?? '',
      language: row['language'] as String? ?? '',
      recordingId: row['recordingId'] as String? ?? '',
      artworkUrl: row['artworkUrl'] as String? ?? '',
      publicId: row['publicId'] as String?,
      sizeBytes: (row['sizeBytes'] as num?)?.toInt() ?? 0,
      durationMs: (row['durationMs'] as num?)?.toInt() ?? 0,
      createdAt: (row['createdAt'] as Timestamp?)?.toDate(),
    );
  }

  static String _ownerName(User user) {
    final name = user.displayName?.trim();
    final fallback = user.email?.split('@').first ?? 'Listener';
    final value = name == null || name.isEmpty ? fallback : name;
    return value.length > 80 ? value.substring(0, 80) : value;
  }

  static String _firebaseMessage(
    FirebaseException error, {
    required String operation,
  }) {
    return switch (error.code) {
      'object-not-found' || 'bucket-not-found' =>
        '$operation failed: Firebase Storage bucket is not set up for this project. The project owner must enable Blaze billing and create the default Storage bucket.',
      'unauthorized' || 'permission-denied' =>
        '$operation failed: permission denied. Check that the latest Firestore and Storage rules are deployed.',
      'unauthenticated' =>
        '$operation failed: please sign in with Google again.',
      'quota-exceeded' || 'resource-exhausted' =>
        '$operation failed: Firebase free quota for today is used up. Try again tomorrow.',
      'canceled' => '$operation cancelled.',
      'retry-limit-exceeded' || 'unavailable' =>
        '$operation failed because Firebase is temporarily unreachable. Check the connection and retry.',
      _ => '$operation failed: ${error.message ?? error.code}',
    };
  }

  static String _googleSignInMessage(GoogleSignInException error) {
    final detail = error.description?.trim() ?? '';
    final suffix = detail.isEmpty ? '' : ' ($detail)';
    // Android reports an unregistered signing key either as a configuration
    // error or as a cancelled "[16] Account reauth failed" request.
    if (error.code == GoogleSignInExceptionCode.clientConfigurationError ||
        error.code == GoogleSignInExceptionCode.providerConfigurationError ||
        detail.contains('[16]')) {
      return 'Google sign-in is not set up for this app build. Add its SHA-1 fingerprint in Firebase project settings, then try again.$suffix';
    }
    if (detail.toLowerCase().contains('no credential')) {
      return 'No Google account was found on this phone. Add one in Settings → Accounts, then try again.';
    }
    return switch (error.code) {
      GoogleSignInExceptionCode.canceled =>
        'Google sign-in was cancelled.$suffix',
      GoogleSignInExceptionCode.uiUnavailable =>
        'Could not open the Google account picker. Try again.$suffix',
      _ => 'Google sign-in failed: ${error.code.name}$suffix',
    };
  }

  static String _googleLoginMessage(FirebaseAuthException error) {
    return switch (error.code) {
      'unauthorized-domain' =>
        'Google sign-in blocked: add this domain in Firebase Auth authorized domains. Use localhost for local testing.',
      'operation-not-allowed' =>
        'Google sign-in is turned off. Enable it in Firebase Authentication.',
      'popup-blocked' =>
        'The Google popup was blocked. Allow popups and try again.',
      'popup-closed-by-user' =>
        'The Google sign-in window was closed before finishing.',
      'network-request-failed' =>
        'Google sign-in failed because of a network problem. Check your connection and try again.',
      _ => error.message ?? 'Google sign-in failed (${error.code}).',
    };
  }

  @override
  void dispose() {
    _cloudCleanupTimer?.cancel();
    _moveDownloadsTimer?.cancel();
    _uploadsDismiss?.cancel();
    for (final job in List.of(streamUploadJobs)) {
      job.removeListener(_streamUploadChanged);
      job.cancel();
    }
    streamUploadJobs.clear();
    unawaited(phone?.setTransferActive('uploads', false));
    unawaited(phone?.setTransferActive('downloads', false));
    _playbackReady = false;
    unawaited(_accessSubscription?.cancel());
    _presenceTimer?.cancel();
    community
      ..removeListener(notifyListeners)
      ..dispose();
    _uploadsDisposed = true;
    _uploadRecovery.dispose();
    unawaited(_uploadNetwork?.cancel());
    for (final client in _uploadClients.values) {
      client.close(force: true);
    }
    _providerRequest++;
    for (final subscription in [..._subs, ..._catalogSubs]) {
      subscription.cancel();
    }
    _catalogSaveTimer?.cancel();
    _widgetTimer?.cancel();
    downloads
      ..removeListener(_downloadStateChanged)
      ..dispose();
    playback
      ..removeListener(_playerChanged)
      ..dispose();
    personal
      ..removeListener(_personalChanged)
      ..dispose();
    social
      ?..removeListener(notifyListeners)
      ..dispose();
    positionListenable.dispose();
    library
      ..removeListener(notifyListeners)
      ..dispose();
    super.dispose();
  }
}

class _UploadFailure implements Exception {
  const _UploadFailure(this.message);
  final String message;
}
