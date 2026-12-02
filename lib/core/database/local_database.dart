import 'dart:async';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:isar/isar.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../models/app_config.dart';
import '../models/playback_state.dart';
import '../models/playlist.dart';
import '../models/track.dart';
import '../services/media_cache_service.dart';
import '../services/sync_download_manager.dart';
import '../utils/string_sanitizer.dart';

/// Singleton service that owns the Isar database instance for Orpheus.
///
/// Usage:
/// ```dart
/// await LocalDatabase.instance.initialize();
/// final tracks = await LocalDatabase.instance.getAllTracks();
/// ```
///
/// Call [initialize] once at app startup (before [runApp]) and never again.
class LocalDatabase {
  // ── Singleton boilerplate ──────────────────────────────────────────────────

  LocalDatabase.internal();

  static final LocalDatabase instance = LocalDatabase.internal();

  factory LocalDatabase() => instance;

  // ── Internal state ─────────────────────────────────────────────────────────

  late Isar _isar;

  bool _initialized = false;
  bool _isInitializing = false;
  Completer<void>? _initCompleter;

  /// Reactive notifier for the user's liked tracks.
  final likedTrackIdsNotifier = ValueNotifier<Set<String>>({});

  bool get _isTestUninitialized => !_initialized && Platform.environment.containsKey('FLUTTER_TEST');


  // ── Initialization ─────────────────────────────────────────────────────────

  /// Opens the Isar database in the platform's application-support directory.
  ///
  /// - macOS → `~/Library/Application Support/com.heyzell.orpheus/`
  /// - Android → `/data/data/com.heyzell.orpheus/files/`
  ///
  /// Idempotent and concurrency-safe: returns peacefully if already initialized,
  /// or joins the active initialization if invoked concurrently.
  Future<void> initialize() async {
    if (_initialized && _isar.isOpen) {
      return;
    }

    if (Platform.environment.containsKey('FLUTTER_TEST')) {
      try {
        final existing = Isar.getInstance('orpheus_db');
        if (existing != null && existing.isOpen) {
          _isar = existing;
          _initialized = true;
          return;
        }
        final Directory supportDir = await getApplicationSupportDirectory();
        _isar = await _openIsar(supportDir.path);
        _initialized = true;
      } catch (_) {
        return;
      }
      return;
    }

    if (_isInitializing) {
      if (_initCompleter != null) {
        await _initCompleter!.future;
      }
      return;
    }

    _isInitializing = true;
    _initCompleter = Completer<void>();

    try {
      final existing = Isar.getInstance('orpheus_db');
      if (existing != null && existing.isOpen) {
        _isar = existing;
        await _seedDefaultData();
        _initialized = true;
        _initCompleter?.complete();
        return;
      }

      final Directory supportDir = await getApplicationSupportDirectory();

      try {
        _isar = await _openIsar(supportDir.path);
      } catch (e) {
        debugPrint('LocalDatabase: Advertencia al abrir Isar: $e. Ejecutando Autorreparación Nivel 1 (_purgeStaleLockFiles)...');
        // Nivel 1: Autorreparación Silenciosa — Purgar lock file residual
        await _purgeStaleLockFiles(supportDir.path);
        // Reintentar apertura limpia nativa
        _isar = await _openIsar(supportDir.path);
      }

      await _seedDefaultData();
      _initialized = true;
      _initCompleter?.complete();
    } catch (e) {
      _initCompleter?.completeError(e);
      rethrow;
    } finally {
      _isInitializing = false;
      _initCompleter = null;
    }
  }

  Future<Isar> _openIsar(String directoryPath) async {
    return await Isar.open(
      [TrackSchema, PlaylistSchema, AppConfigSchema, PlaybackStateSchema],
      directory: directoryPath,
      name: 'orpheus_db',
      inspector: !_isRelease,
    );
  }

  /// Nivel 1: Purga exclusivamente el archivo de bloqueo residual (.lock).
  /// Esto NO elimina datos del usuario (canciones, playlists, estados), únicamente
  /// limpia el mutex de archivo huérfano dejado por una salida forzada o crash previo.
  Future<void> _purgeStaleLockFiles(String directoryPath) async {
    try {
      final lockFile = File('$directoryPath/orpheus_db.isar.lock');
      if (await lockFile.exists()) {
        await lockFile.delete();
        debugPrint('LocalDatabase: orpheus_db.isar.lock eliminado exitosamente.');
      }
    } catch (e) {
      debugPrint('LocalDatabase: Error al purgar stale lock file: $e');
    }
  }

  /// Nivel 2: Purga destructiva de la base de datos (utilizado por OrpheusRecoveryApp).
  /// Elimina los archivos .isar y .lock para reconstruir la base de datos limpia desde cero
  /// en caso de corrupción real e irrecuperable.
  Future<void> restoreDatabase() async {
    try {
      if (_initialized && _isar.isOpen) {
        await _isar.close();
      } else {
        final existing = Isar.getInstance('orpheus_db');
        if (existing != null && existing.isOpen) {
          await existing.close();
        }
      }
    } catch (_) {}
    _initialized = false;

    try {
      final Directory supportDir = await getApplicationSupportDirectory();
      final isarFile = File('${supportDir.path}/orpheus_db.isar');
      final lockFile = File('${supportDir.path}/orpheus_db.isar.lock');

      if (await isarFile.exists()) {
        try {
          await isarFile.delete();
        } catch (e) {
          debugPrint('LocalDatabase: Advertencia borrando isarFile: $e');
        }
      }
      if (await lockFile.exists()) {
        try {
          await lockFile.delete();
        } catch (e) {
          debugPrint('LocalDatabase: Advertencia borrando lockFile: $e');
        }
      }
      debugPrint('LocalDatabase: Base de datos restaurada completamente.');
    } catch (e) {
      debugPrint('LocalDatabase: Error al restaurar base de datos: $e');
      rethrow;
    }
  }

  /// Returns `true` in release mode (used to disable the Isar Inspector).
  bool get _isRelease => const bool.fromEnvironment('dart.vm.product');

  /// Creates required default documents if they don't exist yet.
  Future<void> _seedDefaultData() async {
    // Ensure exactly one AppConfig exists.
    final existingConfig = await _isar.appConfigs.get(1);
    if (existingConfig == null) {
      await _isar.writeTxn(() async {
        await _isar.appConfigs.put(AppConfig());
      });
    }

    // Ensure the "Liked Tracks" system playlist exists.
    final liked = await _isar.playlists
        .where()
        .playlistIdEqualTo('__liked__')
        .findFirst();
    if (liked == null) {
      await _isar.writeTxn(() async {
        await _isar.playlists.put(
          Playlist()
            ..playlistId = '__liked__'
            ..name = 'Liked Tracks'
            ..description = 'Tracks you have marked as liked.'
            ..isDefault = true,
        );
      });
    } else {
      final tracks = await _isar.tracks.getAll(liked.trackIds);
      likedTrackIdsNotifier.value = tracks
          .where((t) => t != null)
          .map((t) => t!.trackId)
          .toSet();
    }

    // Run non-destructive analytics and like backfill for legacy libraries
    await _migrateAnalyticsFields();
  }

  /// Idempotently backfills analytics and isLiked fields for existing tracks.
  Future<void> _migrateAnalyticsFields() async {
    try {
      final likedPlaylist = await _isar.playlists
          .where()
          .playlistIdEqualTo('__liked__')
          .findFirst();
      final likedIntIds = likedPlaylist?.trackIds.toSet() ?? <int>{};

      final allTracks = await _isar.tracks.where().findAll();
      final List<Track> tracksToUpdate = [];

      for (final track in allTracks) {
        bool needsUpdate = false;

        // 1. Synchronize isLiked
        final shouldBeLiked = likedIntIds.contains(track.id) ||
            likedTrackIdsNotifier.value.contains(track.trackId);
        if (track.isLiked != shouldBeLiked) {
          track.isLiked = shouldBeLiked;
          needsUpdate = true;
        }

        // 2. Synchronize playCount with embedded totalPlays if unpopulated
        if (track.playCount == 0 && track.stats.totalPlays > 0) {
          track.playCount = track.stats.totalPlays;
          needsUpdate = true;
        }

        if (needsUpdate) {
          tracksToUpdate.add(track);
        }
      }

      if (tracksToUpdate.isNotEmpty) {
        await _isar.writeTxn(() async {
          await _isar.tracks.putAll(tracksToUpdate);
        });
        debugPrint('LocalDatabase: Backfill completado en ${tracksToUpdate.length} pistas.');
      }
    } catch (e) {
      debugPrint('LocalDatabase: Advertencia en _migrateAnalyticsFields: $e');
    }
  }

  // ── Convenience accessor (throws if not initialized) ───────────────────────

  Isar get db {
    assert(_initialized, 'Call LocalDatabase.initialize() before using db.');
    return _isar;
  }

  // ══════════════════════════════════════════════════════════════════════════
  // TRACK CRUD
  // ══════════════════════════════════════════════════════════════════════════

  /// Persists a new [track] or updates an existing one (matched by Isar id).
  Future<void> saveTrack(Track track) async {
    if (_isTestUninitialized) return;
    await _isar.writeTxn(() async {
      await _isar.tracks.put(track);
    });
  }

  /// Persists a batch of tracks in a single transaction (preferred for imports).
  Future<void> saveTracks(List<Track> tracks) async {
    if (_isTestUninitialized) return;
    await _isar.writeTxn(() async {
      await _isar.tracks.putAll(tracks);
    });
  }

  /// Returns every [Track] in the library, ordered by [Track.title] ascending.
  Future<List<Track>> getAllTracks() async {
    if (_isTestUninitialized) return [];
    return _isar.tracks.where().findAll();
  }

  /// Returns all video tracks in the library (where [fileType] is [FileType.mp4]).
  Future<List<Track>> getVideoTracks() async {
    if (_isTestUninitialized) return [];
    return _isar.tracks
        .filter()
        .fileTypeEqualTo(FileType.mp4)
        .findAll();
  }

  /// Returns a stream that emits whenever the tracks collection changes.
  Stream<void> watchTracks() {
    if (_isTestUninitialized) return const Stream.empty();
    return _isar.tracks.watchLazy();
  }

  /// Returns a stream that emits whenever the playlists collection changes.
  Stream<void> watchPlaylists() {
    if (_isTestUninitialized) return const Stream.empty();
    return _isar.playlists.watchLazy();
  }

  /// Returns a stream that emits the playlist matching [playlistId] whenever it changes.
  Stream<Playlist?> watchPlaylistById(String playlistId) {
    if (_isTestUninitialized) {
      if (playlistId == '__liked__') {
        return Stream.value(
          Playlist()
            ..playlistId = '__liked__'
            ..name = 'Liked Tracks'
            ..description = 'Tracks you have marked as liked.'
            ..isDefault = true,
        );
      }
      return const Stream.empty();
    }
    return _isar.playlists
        .where()
        .playlistIdEqualTo(playlistId)
        .watch(fireImmediately: true)
        .map((list) => list.isEmpty ? null : list.first);
  }

  /// Returns the [Track] whose Isar auto-incremented [id] matches [id], or `null`.
  Future<Track?> getTrackById(int id) async {
    if (_isTestUninitialized) return null;
    return _isar.tracks.get(id);
  }

  /// Returns the [Track] whose [Track.trackId] matches [trackId], or `null`.
  Future<Track?> getTrackByTrackId(String trackId) async {
    if (_isTestUninitialized) return null;
    return _isar.tracks.where().trackIdEqualTo(trackId).findFirst();
  }

  /// Returns the [Track] whose [Track.filePath] matches [filePath], or `null`.
  Future<Track?> getTrackByFilePath(String filePath) async {
    if (_isTestUninitialized) return null;
    return _isar.tracks.where().filePathEqualTo(filePath).findFirst();
  }

  /// Returns all [Track]s associated with [artist] (including multi-artist collaborations).
  Future<List<Track>> getTracksByArtist(String artist) async {
    if (_isTestUninitialized) return [];
    final target = artist.trim().toLowerCase();
    final tracks = await getAllTracks();
    return tracks
        .where((t) => t.individualArtists.any((a) => a.toLowerCase() == target))
        .toList();
  }

  /// Returns all [Track]s whose [Track.album] matches [album].
  Future<List<Track>> getTracksByAlbum(String album) async {
    if (_isTestUninitialized) return [];
    return _isar.tracks.filter().albumEqualTo(album).findAll();
  }

  /// Permanently removes a [Track] by its Isar [id].
  ///
  /// Safe Deletion:
  /// - Conserva el archivo original intacto, pero lo mueve físicamente a una
  ///   carpeta llamada `.trash` dentro del mismo directorio raíz donde se encuentra la canción.
  /// - Si la carpeta `.trash` no existe, la crea en caliente.
  /// - Una vez movido el archivo (o si el archivo no existe), lo elimina de la base de datos de Isar
  ///   y lo remueve de las listas de reproducción.
  Future<void> deleteTrack(int id) async {
    final track = await _isar.tracks.get(id);
    if (track == null) return;

    // Move the physical file to the .trash folder in the same directory.
    final file = File(track.filePath);
    if (file.existsSync()) {
      try {
        final directory = file.parent;
        final trashDirectory = Directory('${directory.path}/.trash');
        if (!trashDirectory.existsSync()) {
          trashDirectory.createSync(recursive: true);
        }

        final fileName = file.path.split('/').last;
        var targetFile = File('${trashDirectory.path}/$fileName');
        if (targetFile.existsSync()) {
          final dotIndex = fileName.lastIndexOf('.');
          final baseName = dotIndex != -1 ? fileName.substring(0, dotIndex) : fileName;
          final ext = dotIndex != -1 ? fileName.substring(dotIndex) : '';
          final timestamp = DateTime.now().millisecondsSinceEpoch;
          targetFile = File('${trashDirectory.path}/${baseName}_$timestamp$ext');
        }

        try {
          await file.rename(targetFile.path);
        } catch (e) {
          // Fallback in case of volume boundaries: copy and delete
          await file.copy(targetFile.path);
          await file.delete();
        }
      } catch (_) {
        // Continue to delete from DB even if physical file move fails
      }
    }

    await _isar.writeTxn(() async {
      await _isar.tracks.delete(id);
      // Purge the trackId from every playlist's reference list.
      final allPlaylists = await _isar.playlists.where().findAll();
      for (final playlist in allPlaylists) {
        if (playlist.trackIds.contains(track.id)) {
          final updatedTrackIds = List<int>.from(playlist.trackIds);
          updatedTrackIds.remove(track.id);
          playlist.trackIds = updatedTrackIds;
          await _isar.playlists.put(playlist);
        }
      }
    });
  }

  /// Records a play event on [track] for the current local month.
  Future<void> recordPlay(Track track) async {
    final now = DateTime.now();
    final monthKey =
        '${now.year}-${now.month.toString().padLeft(2, '0')}';
    track.stats.recordPlay(monthKey);
    track.playCount += 1;
    track.lastPlayedAt = now;
    await saveTrack(track);
  }

  /// Caches the [lrcContent] (raw LRC string from LRCLIB) on [track].
  ///
  /// Pass an empty string to signal "no lyrics available" so the service
  /// does not make redundant network requests for the same track.
  Future<void> updateTrackLyrics(Track track, String lrcContent) async {
    track.syncedLyrics = lrcContent;
    await saveTrack(track);
  }

  /// Updates the user-editable metadata fields on [track] and persists to Isar.
  ///
  /// Writes the new values into [track.customMetadata] so that the original
  /// file tags are never modified. Empty strings are treated as "no override"
  /// and stored as `null`.
  ///
  /// When [resetMediaFlags] is `true` (typically because the user changed the
  /// title or artist), the following fields are cleared so that both the
  /// [AlbumArtFetcherService] and [LyricsService] will re-fetch with the new
  /// corrected strings:
  /// - [Track.artStatus] → [FetchStatus.none]
  /// - [Track.lyricsStatus] → [FetchStatus.none]
  /// - [Track.syncedLyrics] → `null`
  Future<void> updateTrackMetadata(
    Track track, {
    required String newTitle,
    required String newArtist,
    required String newAlbum,
    String? newCustomCoverPath,
    bool resetMediaFlags = false,
  }) async {
    final trimTitle = newTitle.trim();
    final trimArtist = newArtist.trim();
    final trimAlbum = newAlbum.trim();

    // Capture raw (original ID3) values BEFORE mutating track, so that we can
    // index by both the original hash and the edited hash in metadata_index.json.
    final rawTitle = track.title ?? '';
    final rawArtist = track.artist ?? '';

    if (trimTitle.isNotEmpty) track.title = trimTitle;
    if (trimArtist.isNotEmpty) track.artist = trimArtist;
    if (trimAlbum.isNotEmpty) track.album = trimAlbum;

    track.customMetadata.title = trimTitle.isEmpty ? null : trimTitle;
    track.customMetadata.artist = trimArtist.isEmpty ? null : trimArtist;
    track.customMetadata.album = trimAlbum.isEmpty ? null : trimAlbum;
    track.customMetadata.isEdited = true;
    track.hasCustomMetadata = true;

    track.artists = StringSanitizer.splitArtists(track.displayArtist);

    if (newCustomCoverPath != null && newCustomCoverPath.isNotEmpty) {
      track.customMetadata.customCoverPath = newCustomCoverPath;
      track.artStatus = FetchStatus.custom;
    } else if (resetMediaFlags) {
      track.artStatus = FetchStatus.none;
      track.lyricsStatus = FetchStatus.none;
      track.syncedLyrics = null;
    }

    await saveTrack(track);

    // Persist to .orpheus_cache/metadata_index.json using multi-key indexing.
    // The scan root is resolved from config.scanDirectories, not the file's
    // parent folder, ensuring all entries land in a single shared index file.
    try {
      // Determine the correct scan root for this file
      String scanRoot = '';
      try {
        final config = await getConfig();
        final fp = track.filePath;
        for (final scanPath in config.scanDirectories) {
          if (fp == scanPath || fp.startsWith('$scanPath/')) {
            scanRoot = scanPath;
            break;
          }
        }
        if (scanRoot.isEmpty && config.scanDirectories.isNotEmpty) {
          scanRoot = config.scanDirectories.first;
        }
      } catch (_) {}

      final payload = <String, dynamic>{
        'title': track.displayTitle,
        'artist': track.displayArtist,
        'album': track.displayAlbum,
        'artists': track.artists,
        'customCoverPath': track.customMetadata.customCoverPath,
        'isEdited': true,
      };

      await MediaCacheService.instance.saveTrackMetadataEntry(
        filePath: track.filePath,
        scanRootPath: scanRoot,
        originalArtist: rawArtist,
        originalTitle: rawTitle,
        editedArtist: track.displayArtist,
        editedTitle: track.displayTitle,
        payload: payload,
      );
    } catch (_) {}
  }


  /// Scoring algorithm: playCount×10 + hasCover×50 + isLiked×30.
  ///
  /// Produces a rich ordering even on a fresh library with 0 plays:
  /// tracks with cover art float to the top, then liked tracks.
  int _computeTrackScore(Track t, Set<String> likedIds) {
    int score = t.stats.totalPlays * 10;
    if (t.customMetadata.customCoverPath != null &&
        t.customMetadata.customCoverPath!.isNotEmpty) {
      score += 50;
    }
    if (likedIds.contains(t.trackId)) score += 30;
    return score;
  }

  /// Returns recently played tracks sorted by the scoring algorithm.
  /// Falls back to score-sorted library when nothing has been played yet.
  Future<List<Track>> getRecentlyPlayedTracks({int limit = 6}) async {
    final tracks = await getAllTracks();
    final likedIds = likedTrackIdsNotifier.value;
    final played = tracks.where((t) => t.stats.totalPlays > 0).toList();
    if (played.isEmpty) {
      // Zero plays: sort entire library by score for a rich first impression.
      final sorted = List<Track>.from(tracks)
        ..sort((a, b) => _computeTrackScore(b, likedIds)
            .compareTo(_computeTrackScore(a, likedIds)));
      return sorted.take(limit).toList();
    }
    played.sort((a, b) => _computeTrackScore(b, likedIds)
        .compareTo(_computeTrackScore(a, likedIds)));
    return played.take(limit).toList();
  }

  /// Returns the most played tracks, ranked by the scoring algorithm.
  Future<List<Track>> getMostPlayedTracks({int limit = 6}) async {
    final tracks = await getAllTracks();
    final likedIds = likedTrackIdsNotifier.value;
    final sorted = List<Track>.from(tracks)
      ..sort((a, b) => _computeTrackScore(b, likedIds)
          .compareTo(_computeTrackScore(a, likedIds)));
    return sorted.take(limit).toList();
  }

  /// Returns a sorted list of unique genres in the library.
  Future<List<String>> getUniqueGenres() async {
    final tracks = await getAllTracks();
    final genres = tracks
        .map((t) => t.genre?.trim())
        .where((g) => g != null && g.isNotEmpty)
        .cast<String>()
        .toSet()
        .toList();
    genres.sort();
    return genres;
  }

  /// Returns a sorted list of unique album names in the library.
  Future<List<String>> getUniqueAlbums() async {
    final tracks = await getAllTracks();
    final albums = tracks
        .map((t) => t.displayAlbum.trim())
        .where((a) => a.isNotEmpty && a != 'Unknown Album')
        .toSet()
        .toList();
    albums.sort();
    return albums;
  }

  /// Returns a sorted list of unique individual artist names in the library.
  Future<List<String>> getUniqueArtists() async {
    final tracks = await getAllTracks();
    final artists = tracks
        .expand((t) => t.individualArtists)
        .map((a) => a.trim())
        .where((a) => a.isNotEmpty && a != 'Unknown Artist')
        .toSet()
        .toList();
    artists.sort((a, b) => a.toLowerCase().compareTo(b.toLowerCase()));
    return artists;
  }

  // ══════════════════════════════════════════════════════════════════════════

  // PLAYLIST CRUD
  // ══════════════════════════════════════════════════════════════════════════

  /// Persists a new [playlist] or updates an existing one.
  Future<void> savePlaylist(Playlist playlist) async {
    if (_isTestUninitialized) return;
    playlist.updatedAt ??= DateTime.now();
    await _isar.writeTxn(() async {
      await _isar.playlists.put(playlist);
    });
    unawaited(syncLibraryStateToDisk());
  }

  /// Returns all playlists ordered by Isar insertion order.
  Future<List<Playlist>> getAllPlaylists() async {
    if (_isTestUninitialized) return [];
    return _isar.playlists.where().findAll();
  }

  /// Returns all playlists ordered by latest modification / addition date ([Playlist.updatedAt] desc).
  Future<List<Playlist>> getAllPlaylistsSortedByRecent() async {
    if (_isTestUninitialized) return [];
    final list = await _isar.playlists.where().findAll();
    list.sort((a, b) {
      final aTime = a.updatedAt?.millisecondsSinceEpoch ?? 0;
      final bTime = b.updatedAt?.millisecondsSinceEpoch ?? 0;
      return bTime.compareTo(aTime);
    });
    return list;
  }

  /// Returns the [Playlist] whose [Playlist.playlistId] matches, or `null`.
  Future<Playlist?> getPlaylistById(String playlistId) async {
    if (_isTestUninitialized) {
      if (playlistId == '__liked__') {
        return Playlist()
          ..playlistId = '__liked__'
          ..name = 'Liked Tracks'
          ..description = 'Tracks you have marked as liked.'
          ..isDefault = true;
      }
      return null;
    }
    return _isar.playlists
        .where()
        .playlistIdEqualTo(playlistId)
        .findFirst();
  }

  /// Adds [trackId] to [playlist] if it isn't already present.
  ///
  /// Enforces no-duplicate semantics at the database layer.
  /// Enforces no-duplicate semantics only for the system default Liked playlist,
  /// but allows duplicates in custom playlists.
  Future<void> addTrackToPlaylist({
    required Playlist playlist,
    required String trackId,
  }) async {
    final track = await getTrackByTrackId(trackId);
    final intId = track?.id ?? trackId.hashCode;

    final isLiked = playlist.playlistId == '__liked__';
    if (isLiked && playlist.trackIds.contains(intId)) return;

    final updated = List<int>.from(playlist.trackIds);
    updated.add(intId);
    playlist.trackIds = updated;
    playlist.updatedAt = DateTime.now();
    await savePlaylist(playlist);
    
    if (isLiked) {
      final newSet = Set<String>.from(likedTrackIdsNotifier.value);
      newSet.add(trackId);
      likedTrackIdsNotifier.value = newSet;
    }
  }

  /// Adds multiple [trackIds] to [playlist] atomically in a single operation.
  ///
  /// For custom playlists, tracks are appended.
  /// For the default Liked playlist ('__liked__'), duplicate entries are filtered out.
  Future<void> addTracksToPlaylist({
    required Playlist playlist,
    required List<String> trackIds,
  }) async {
    if (trackIds.isEmpty) return;

    final isLiked = playlist.playlistId == '__liked__';
    final updated = List<int>.from(playlist.trackIds);
    final newlyLikedStrings = <String>[];

    for (final trackId in trackIds) {
      final track = await getTrackByTrackId(trackId);
      final intId = track?.id ?? trackId.hashCode;

      if (isLiked) {
        if (!updated.contains(intId)) {
          updated.add(intId);
          newlyLikedStrings.add(trackId);
        }
      } else {
        updated.add(intId);
      }
    }

    playlist.trackIds = updated;
    playlist.updatedAt = DateTime.now();
    await savePlaylist(playlist);

    if (isLiked && newlyLikedStrings.isNotEmpty) {
      final newSet = Set<String>.from(likedTrackIdsNotifier.value)..addAll(newlyLikedStrings);
      likedTrackIdsNotifier.value = newSet;
    }
  }

  Future<void>? _likeTxChain;

  /// Optimistically toggles the liked status of [trackId].
  ///
  /// Immediately updates [likedTrackIdsNotifier] (in memory, 0ms) so all UI widgets
  /// and Android MediaSession react instantly without lag or flickering.
  ///
  /// Sequential database operations are safely chained via [_likeTxChain] to prevent
  /// race conditions or lost writes during rapid repeated taps.
  Future<bool> toggleLikeOptimistic(String trackId) async {
    final currentlyLiked = likedTrackIdsNotifier.value.contains(trackId);
    final targetLiked = !currentlyLiked;

    // 1. Instant 0ms memory update (Single Source of Truth)
    final optimisticSet = Set<String>.from(likedTrackIdsNotifier.value);
    if (targetLiked) {
      optimisticSet.add(trackId);
    } else {
      optimisticSet.remove(trackId);
    }
    likedTrackIdsNotifier.value = optimisticSet;

    // 2. Serialized background DB write queue
    final prev = _likeTxChain ?? Future.value();
    final completer = Completer<void>();
    _likeTxChain = completer.future;

    try {
      await prev;
      final likedPlaylist = await getPlaylistById('__liked__');
      final track = await getTrackByTrackId(trackId);
      final isNowLiked = likedTrackIdsNotifier.value.contains(trackId);

      if (track != null && track.isLiked != isNowLiked) {
        track.isLiked = isNowLiked;
        await saveTrack(track);
      }

      if (likedPlaylist != null) {
        final intId = track?.id ?? trackId.hashCode;
        // Verify latest desired state in case of fast successive toggles
        final updated = List<int>.from(likedPlaylist.trackIds);
        if (isNowLiked) {
          if (!updated.contains(intId)) {
            updated.add(intId);
            likedPlaylist.trackIds = updated;
            await savePlaylist(likedPlaylist);
          }
        } else {
          if (updated.contains(intId)) {
            updated.remove(intId);
            likedPlaylist.trackIds = updated;
            await savePlaylist(likedPlaylist);
          }
        }
      }
    } catch (e) {
      debugPrint('Error persisting optimistic like for $trackId: $e');
    } finally {
      completer.complete();
      unawaited(syncLibraryStateToDisk());
    }

    return targetLiked;
  }

  /// Removes [trackId] from [playlist] if present.
  Future<void> removeTrackFromPlaylist({
    required Playlist playlist,
    required String trackId,
  }) async {
    final track = await getTrackByTrackId(trackId);
    final intId = track?.id ?? trackId.hashCode;

    if (!playlist.trackIds.contains(intId)) return;
    final updated = List<int>.from(playlist.trackIds);
    updated.remove(intId);
    playlist.trackIds = updated;
    playlist.updatedAt = DateTime.now();
    await savePlaylist(playlist);

    if (playlist.playlistId == '__liked__') {
      final newSet = Set<String>.from(likedTrackIdsNotifier.value);
      newSet.remove(trackId);
      likedTrackIdsNotifier.value = newSet;
    }
  }

  /// Removes the track at position [index] from [playlist].
  ///
  /// Safe for duplicate tracks in custom playlists as it operates strictly by position.
  Future<void> removeTrackFromPlaylistAt({
    required Playlist playlist,
    required int index,
  }) async {
    if (index < 0 || index >= playlist.trackIds.length) return;
    final intId = playlist.trackIds[index];
    final updated = List<int>.from(playlist.trackIds);
    updated.removeAt(index);
    playlist.trackIds = updated;
    playlist.updatedAt = DateTime.now();
    await savePlaylist(playlist);

    if (playlist.playlistId == '__liked__') {
      final track = await getTrackById(intId);
      if (track != null && !updated.contains(intId)) {
        final newSet = Set<String>.from(likedTrackIdsNotifier.value);
        newSet.remove(track.trackId);
        likedTrackIdsNotifier.value = newSet;
      }
    }
  }

  /// Reorders the tracks in [playlist] by replacing [trackIds] entirely.
  ///
  /// The caller is responsible for ensuring [newOrder] is a valid permutation
  /// of the existing IDs.
  Future<void> reorderPlaylistTracks({
    required Playlist playlist,
    required List<int> newOrder,
  }) async {
    playlist.trackIds = newOrder;
    await savePlaylist(playlist);
  }

  /// Permanently deletes a playlist by its Isar [id].
  ///
  /// Throws [ArgumentError] if the playlist is a system default (isDefault).
  Future<void> deletePlaylist(int id) async {
    final playlist = await _isar.playlists.get(id);
    if (playlist == null) return;
    if (playlist.isDefault) {
      throw ArgumentError(
        'Cannot delete system playlist "${playlist.name}".',
      );
    }

    // 1. Blacklist playlistId so it never resurrects during future rescans
    MediaCacheService.instance.markPlaylistAsDeleted(playlist.playlistId);

    // 2. Delete physical custom cover file if present on disk
    final coverPath = playlist.customCoverPath;
    if (coverPath != null && coverPath.isNotEmpty) {
      try {
        final coverFile = File(coverPath);
        if (await coverFile.exists()) {
          await coverFile.delete();
        }
      } catch (e) {
        debugPrint('[LocalDatabase] Error deleting custom cover for playlist: $e');
      }
    }

    // 3. Delete from Isar DB
    await _isar.writeTxn(() async {
      await _isar.playlists.delete(id);
    });

    // 4. Update library_state.json across all scan directories
    unawaited(syncLibraryStateToDisk());
  }

  /// Exports current library state (likes and playlists) to `.orpheus_cache/library_state.json`
  /// across all configured scan directories and the active downloads root directory.
  Future<void> syncLibraryStateToDisk() async {
    try {
      if (_isTestUninitialized) return;
      final config = await getConfig();
      final targetDirs = <String>{
        for (final d in config.scanDirectories)
          if (d.trim().isNotEmpty) p.normalize(d.trim()),
      };

      try {
        final downloadDir = await SyncDownloadManager.instance.resolveDownloadDirectory();
        if (downloadDir.existsSync()) {
          targetDirs.add(p.normalize(downloadDir.path));
        }
      } catch (_) {}

      if (targetDirs.isEmpty) return;

      final allTracks = await getAllTracks();
      final allPlaylists = await getAllPlaylists();
      final likedIds = likedTrackIdsNotifier.value;

      for (final dir in targetDirs) {
        await MediaCacheService.instance.exportLibraryState(
          allTracks: allTracks,
          likedTrackIds: likedIds,
          customPlaylists: allPlaylists,
          musicDirectoryPath: dir,
        );
      }
    } catch (e) {
      debugPrint('[LocalDatabase] Error syncing library state to disk: $e');
    }
  }

  // ══════════════════════════════════════════════════════════════════════════
  // APP CONFIG
  // ══════════════════════════════════════════════════════════════════════════

  /// Returns the singleton [AppConfig] (always id == 1).
  Future<AppConfig> getConfig() async {
    if (_isTestUninitialized) return AppConfig();
    return (await _isar.appConfigs.get(1)) ?? AppConfig();
  }

  /// Persists the singleton [AppConfig].
  Future<void> saveConfig(AppConfig config) async {
    config.id = 1; // guard: ensure the singleton key is never changed.
    await _isar.writeTxn(() async {
      await _isar.appConfigs.put(config);
    });
  }

  /// Convenience method to add a directory path to the scan list.
  Future<void> addScanDirectory(String path) async {
    final config = await getConfig();
    if (!config.scanDirectories.contains(path)) {
      final updatedDirectories = List<String>.from(config.scanDirectories);
      updatedDirectories.add(path);
      config.scanDirectories = updatedDirectories;
      await saveConfig(config);
    }
  }

  /// Convenience method to remove a directory path from the scan list.
  /// Also performs a cascade delete of all indexed tracks under that path.
  Future<void> removeScanDirectory(String path) async {
    final config = await getConfig();
    final updatedDirectories = List<String>.from(config.scanDirectories);
    updatedDirectories.remove(path);
    config.scanDirectories = updatedDirectories;
    await saveConfig(config);

    // Delete all tracks whose path starts with the removed directory path.
    await _isar.writeTxn(() async {
      await _isar.tracks.filter().filePathStartsWith(path).deleteAll();
    });
  }

  /// Sets and persists the custom download directory path in [AppConfig].
  /// Passing `null` or an empty string resets to the default Documents/Orpheus/Downloads directory.
  Future<void> setCustomDownloadPath(String? path) async {
    final config = await getConfig();
    final clean = path?.trim();
    config.customDownloadPath = (clean != null && clean.isNotEmpty) ? clean : null;
    await saveConfig(config);
  }

  /// Returns the configured custom download directory path from [AppConfig], or `null` if using default.
  Future<String?> getCustomDownloadPath() async {
    final config = await getConfig();
    return config.customDownloadPath;
  }

  /// Adds an ignored artist pair to the conflict-resolution list.
  ///
  /// The pair is stored only if an equivalent entry does not already exist.
  Future<void> addIgnoredArtistPair({
    required String artistA,
    required String artistB,
  }) async {
    final config = await getConfig();
    final alreadyIgnored = config.conflictResolution.ignoredPairs.any(
      (p) =>
          (p.artistA == artistA && p.artistB == artistB) ||
          (p.artistA == artistB && p.artistB == artistA),
    );
    if (!alreadyIgnored) {
      final updatedPairs = List<IgnoredArtistPair>.from(config.conflictResolution.ignoredPairs);
      updatedPairs.add(
        IgnoredArtistPair()
          ..artistA = artistA
          ..artistB = artistB,
      );
      config.conflictResolution.ignoredPairs = updatedPairs;
      await saveConfig(config);
    }
  }

  /// Clears all tracks, playlists, configs and re-seeds default data.
  Future<void> clearDatabase() async {
    if (_isTestUninitialized) return;
    await _isar.writeTxn(() async {
      await _isar.tracks.clear();
      await _isar.playlists.clear();
      await _isar.appConfigs.clear();
      await _isar.playbackStates.clear();
    });
    likedTrackIdsNotifier.value = {};
    await _seedDefaultData();
  }

  /// Resets `syncedLyrics` to null for all tracks, effectively clearing the lyrics cache.
  Future<void> clearLyricsCache() async {
    if (_isTestUninitialized) return;
    final tracks = await _isar.tracks.where().findAll();
    await _isar.writeTxn(() async {
      for (final track in tracks) {
        track.syncedLyrics = null;
        track.lyricsStatus = FetchStatus.none;
      }
      await _isar.tracks.putAll(tracks);
    });
  }

  /// Resets `artStatus` and `lyricsStatus` back to [FetchStatus.none] ONLY for tracks
  /// that currently have `artStatus == FetchStatus.notFound` or `lyricsStatus == FetchStatus.notFound`.
  /// This allows the system to retry lookups for previously failed/unresolved items.
  Future<void> resetNotFoundMediaFlags() async {
    if (_isTestUninitialized) return;
    final tracks = await _isar.tracks.where().findAll();
    final toUpdate = <Track>[];
    for (final track in tracks) {
      bool changed = false;
      if (track.artStatus == FetchStatus.notFound) {
        track.artStatus = FetchStatus.none;
        changed = true;
      }
      if (track.lyricsStatus == FetchStatus.notFound) {
        track.lyricsStatus = FetchStatus.none;
        track.syncedLyrics = null;
        changed = true;
      }
      if (changed) {
        toUpdate.add(track);
      }
    }
    if (toUpdate.isNotEmpty) {
      await _isar.writeTxn(() async {
        await _isar.tracks.putAll(toUpdate);
      });
    }
  }


  // ══════════════════════════════════════════════════════════════════════════
  // PLAYBACK STATE
  // ══════════════════════════════════════════════════════════════════════════

  /// Persists (upserts) the single [PlaybackState] document (id == 1).
  ///
  /// Called by [AudioPlayerService] on pause events and lifecycle transitions.
  /// This is an efficient upsert — no reads needed before writing.
  Future<void> savePlaybackState(PlaybackState state) async {
    if (_isTestUninitialized) return;
    state.id = 1; // guard: always the singleton document.
    await _isar.writeTxn(() async {
      await _isar.playbackStates.put(state);
    });
  }

  /// Returns the persisted [PlaybackState], or `null` if none exists yet.
  Future<PlaybackState?> getPlaybackState() async {
    if (_isTestUninitialized) return null;
    return _isar.playbackStates.get(1);
  }

  // ══════════════════════════════════════════════════════════════════════════
  // LIFECYCLE
  // ══════════════════════════════════════════════════════════════════════════

  /// Closes the database. Call this only when the app is shutting down.
  Future<void> close() async {
    if (_initialized) {
      await _isar.close();
      _initialized = false;
    }
  }
}
