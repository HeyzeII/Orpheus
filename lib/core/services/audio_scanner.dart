import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:metadata_god/metadata_god.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../database/local_database.dart';
import '../models/playlist.dart';
import '../models/track.dart';
import '../utils/fuzzy_matcher.dart';
import '../utils/string_sanitizer.dart';
import '../utils/vorbis_lyrics_reader.dart';
import 'media_cache_service.dart';
import 'scan_result.dart';

export 'scan_result.dart';

/// Supported media file extensions (lowercase, without the leading dot).
const _kSupportedExtensions = {
  'mp3',
  'flac',
  'm4a',
  'mp4',
  'm4v', // Apple video container (identical to MP4)
  'wav',
  'ogg',
  'opus',
  'aac',
  'wma',
  'aiff',
  'aif',
  'm4b',
  'webm',
  'mka',
  'mkv',
};

/// Batch size: how many tracks are committed in a single Isar transaction.
/// Keeps individual write transactions short to avoid blocking the main thread.
const _kBatchSize = 50;

/// Service that recursively scans a directory, extracts audio/video metadata
/// with [metadata_god], applies fuzzy-artist deduplication, and persists
/// tracks to [LocalDatabase] in efficient batches.
///
/// ### Threading model
/// [scanDirectory] is an `async*` generator that yields [ScanResult] objects
/// as each file is processed. Run it on a caller-controlled isolate if you
/// want to keep the UI completely jank-free for very large libraries; for
/// typical library sizes (<10 k files) the async I/O is sufficient on macOS.
///
/// ### Usage
/// ```dart
/// final scanner = AudioScannerService();
/// await for (final result in scanner.scanDirectory('/Users/me/Music')) {
///   setState(() => _results.add(result));
/// }
/// ```
class AudioScannerService {
  AudioScannerService({LocalDatabase? db})
      : _db = db ?? LocalDatabase.instance;

  final LocalDatabase _db;

  /// Reactive notifier indicating whether a library scan is currently in progress.
  static final ValueNotifier<bool> isScanningNotifier = ValueNotifier<bool>(false);

  /// Current scan state convenience getter.
  static bool get isScanning => isScanningNotifier.value;

  // ── Public API ─────────────────────────────────────────────────────────────

  /// Recursively scans [directoryPath] for supported media files and persists
  /// them to the database using resilient BFS queue traversal.
  ///
  /// Yields a [ScanResult] for every file encountered (including skipped ones)
  /// so the caller can drive a progress UI.
  ///
  /// Throws [ArgumentError] if [directoryPath] does not exist or is not a
  /// directory.
  Stream<ScanResult> scanDirectory(String directoryPath) async* {
    isScanningNotifier.value = true;
    try {
      if (!directoryPath.startsWith('/')) {
        throw ArgumentError(
            'El escáner requiere una ruta POSIX nativa válida que inicie con "/": $directoryPath');
      }
      final rootDir = Directory(directoryPath);
      if (!rootDir.existsSync()) {
        throw ArgumentError('Directory does not exist: $directoryPath');
      }

      final mediaCache = MediaCacheService.instance;
      final scanDir = directoryPath;

    // Load config once for the entire scan (artist ignore list + scan dirs).
    final config = await _db.getConfig();
    final ignoredPairs = config.conflictResolution.ignoredPairs;

    // Load portable library_state.json if available in scan directory.
    final libraryState = await mediaCache.readLibraryState(directoryPath);
    final deletedPlaylistIds = <String>{
      ...mediaCache.deletedPlaylistIds,
      if (libraryState['deletedPlaylistIds'] is List)
        for (final item in (libraryState['deletedPlaylistIds'] as List))
          if (item is String) item,
    };
    mediaCache.markPlaylistsAsDeleted(deletedPlaylistIds);

    final likedEntries = <Map<String, dynamic>>[
      if (libraryState['likedTracks'] is List)
        for (final item in (libraryState['likedTracks'] as List))
          if (item is Map) Map<String, dynamic>.from(item),
    ];

    final portablePlaylists = <String, Map<String, dynamic>>{};
    if (libraryState['playlists'] is List) {
      for (final pl in (libraryState['playlists'] as List)) {
        if (pl is Map && pl['playlistId'] is String) {
          final plId = pl['playlistId'] as String;
          final trackList = pl['tracks'];
          final trackEntries = <Map<String, dynamic>>[];
          if (trackList is List) {
            for (final tr in trackList) {
              if (tr is Map) {
                trackEntries.add(Map<String, dynamic>.from(tr));
              }
            }
          }
          portablePlaylists[plId] = {
            'name': pl['name'] as String? ?? 'Playlist',
            'description': pl['description'] as String?,
            'customCoverPath': pl['customCoverPath'] as String?,
            'updatedAt': pl['updatedAt'] is int ? pl['updatedAt'] as int : null,
            'trackEntries': trackEntries,
          };
        }
      }
    }

    // Load portable library_stats.json if available in scan directory.
    final libraryStatsData = await mediaCache.readLibraryStats(directoryPath);
    final statsMap = (libraryStatsData['stats'] as Map<String, dynamic>?) ?? <String, dynamic>{};

    // Collect all known artist names for fuzzy comparison.
    final knownArtists = await _collectKnownArtists();

    // Cover-art cache directory inside the app support folder.
    final coverCacheDir = await _coverArtCacheDir();

    // Pending batch for bulk Isar writes.
    final batch = <Track>[];

    // Resilient BFS traversal queue to prevent subfolder permission errors from aborting the scan.
    final dirQueue = <Directory>[rootDir];
    final visitedPaths = <String>{};

    while (dirQueue.isNotEmpty) {
      final currentDir = dirQueue.removeAt(0);
      final currentPath = currentDir.path;
      if (visitedPaths.contains(currentPath)) continue;
      visitedPaths.add(currentPath);

      if (_isIgnoredDirectory(currentPath) && currentPath != rootDir.path) continue;

      List<FileSystemEntity> entities;
      try {
        entities = await currentDir.list(recursive: false, followLinks: false).toList();
      } catch (e) {
        // Silently skip inaccessible or permission-restricted subfolders (e.g. .thumbnails)
        continue;
      }

      for (final entity in entities) {
        if (entity is Directory) {
          if (!_isIgnoredDirectory(entity.path)) {
            dirQueue.add(entity);
          }
          continue;
        }

        if (entity is! File) continue;
        if (_isIgnoredFile(entity.path)) continue;

        final extension = _extensionOf(entity.path);
        if (!_kSupportedExtensions.contains(extension)) continue;

        // ── Extract metadata (Non-fatal with fallback) ───────────────────────
        Metadata? meta;
        try {
          meta = await MetadataGod.readMetadata(file: entity.path);
        } catch (e) {
          // Tag reading failure is non-fatal: fallback to filename parsing.
          meta = null;
        }

        // ── Resolve duration ─────────────────────────────────────────────────
        final durationSec = meta?.durationMs != null
            ? (meta!.durationMs! / 1000).round()
            : 0;

        // ── Detect file type ─────────────────────────────────────────────────
        final fileType = _fileTypeFromExtension(extension);

        // ── Check for existing track (update vs insert) ───────────────────────
        final existingTrack = await _db.getTrackByFilePath(entity.path);
        final trackId = existingTrack?.trackId ?? _buildTrackId(entity.path);
        final isUpdate = existingTrack != null;

        final isTrackEdited = existingTrack != null &&
            (existingTrack.customMetadata.isEdited ||
                (existingTrack.customMetadata.customCoverPath != null &&
                    existingTrack.customMetadata.customCoverPath!.isNotEmpty));

        String cleanTitle;
        String cleanArtist;
        String? cleanAlbum;
        List<String> individualArtists;
        ScanOutcome outcome = isUpdate ? ScanOutcome.updated : ScanOutcome.added;
        String? mergeExistingArtist;
        String? mergeCandidateArtist;
        String? coverPath;

        final track = existingTrack ?? Track();
        track
          ..trackId = trackId
          ..filePath = entity.path
          ..fileType = fileType
          ..duration = durationSec;

        if (isTrackEdited) {
          // ── PRESERVE USER-EDITED METADATA COMPLETELY ───────────────────────
          // Never overwrite with ID3 tags, filename stems, or StringSanitizer
          cleanTitle = existingTrack.displayTitle;
          cleanArtist = existingTrack.displayArtist;
          cleanAlbum = existingTrack.displayAlbum;
          individualArtists = List<String>.from(existingTrack.artists);
          if (individualArtists.isEmpty && cleanArtist.isNotEmpty) {
            individualArtists = StringSanitizer.splitArtists(cleanArtist);
          }

          track
            ..title = existingTrack.title ?? cleanTitle
            ..artist = existingTrack.artist ?? cleanArtist
            ..album = existingTrack.album ?? cleanAlbum
            ..artists = individualArtists
            ..customMetadata = existingTrack.customMetadata
            ..hasCustomMetadata = true
            ..artStatus = existingTrack.artStatus
            ..lyricsStatus = existingTrack.lyricsStatus
            ..syncedLyrics = existingTrack.syncedLyrics;

          if (existingTrack.customMetadata.customCoverPath != null &&
              existingTrack.customMetadata.customCoverPath!.isNotEmpty) {
            coverPath = existingTrack.customMetadata.customCoverPath;
          }

          // Register known artists
          for (final a in individualArtists) {
            if (!knownArtists.contains(a)) knownArtists.add(a);
          }
          if (!knownArtists.contains(cleanArtist)) {
            knownArtists.add(cleanArtist);
          }
        } else {
          // ── Extract metadata (tags or fallback parsing) ─────────────────────
          var rawTitle = meta?.title?.trim();
          var rawArtist = meta?.artist?.trim();

          // If both metadata title and artist are empty, fall back to file name parsing
          if ((rawTitle == null || rawTitle.isEmpty) && (rawArtist == null || rawArtist.isEmpty)) {
            final stem = _stemFromPath(entity.path);
            final hyphenIndex = stem.indexOf(' - ');
            if (hyphenIndex != -1) {
              rawArtist = stem.substring(0, hyphenIndex).trim();
              rawTitle = stem.substring(hyphenIndex + 3).trim();
            } else {
              rawTitle = stem;
            }
          }

          if (rawTitle == null || rawTitle.isEmpty) {
            rawTitle = _stemFromPath(entity.path);
          }
          if (rawArtist == null || rawArtist.isEmpty) {
            rawArtist = 'Artista Desconocido';
          }

          // Check persistent .orpheus_cache/metadata_index.json first.
          // findMetadataEntry uses a multi-step fallback: file path → relative
          // path → stem → raw ID3 hash, so it works even after a reinstall.
          final Map<String, dynamic>? metaEntry =
              await mediaCache.findMetadataEntry(
            filePath: entity.path,
            scanRootPath: scanDir,
            rawArtist: rawArtist,
            rawTitle: rawTitle,
          );

          if (metaEntry != null && metaEntry['isEdited'] == true) {
            // Restore persistent user edits from index
            final editedTitle = metaEntry['title'] as String?;
            final editedArtist = metaEntry['artist'] as String?;
            final editedAlbum = metaEntry['album'] as String?;
            final editedCover = metaEntry['customCoverPath'] as String?;
            final editedArtists = (metaEntry['artists'] as List<dynamic>?)
                ?.map((e) => e.toString())
                .toList();

            cleanTitle = (editedTitle != null && editedTitle.isNotEmpty)
                ? editedTitle
                : StringSanitizer.sanitize(rawTitle);
            cleanArtist = (editedArtist != null && editedArtist.isNotEmpty)
                ? editedArtist
                : StringSanitizer.sanitize(rawArtist);
            cleanAlbum = editedAlbum ?? meta?.album?.trim();
            if (fileType == FileType.mp4 &&
                (cleanAlbum == null ||
                    cleanAlbum.isEmpty ||
                    cleanAlbum == 'Unknown Album')) {
              cleanAlbum = 'Vídeos';
            }
            individualArtists = editedArtists ??
                (cleanArtist.isNotEmpty && cleanArtist != 'Artista Desconocido'
                    ? StringSanitizer.splitArtists(cleanArtist)
                    : <String>[]);

            track.customMetadata.title = cleanTitle;
            track.customMetadata.artist = cleanArtist;
            track.customMetadata.album = cleanAlbum;
            track.customMetadata.isEdited = true;
            track.hasCustomMetadata = true;

            if (editedCover != null &&
                editedCover.isNotEmpty &&
                File(editedCover).existsSync()) {
              track.customMetadata.customCoverPath = editedCover;
              track.artStatus = FetchStatus.custom;
              coverPath = editedCover;
            }
          } else {
            // Standard sanitization
            cleanTitle = StringSanitizer.sanitize(rawTitle);
            cleanArtist = StringSanitizer.sanitize(rawArtist);
            cleanAlbum = meta?.album?.trim();
            if (fileType == FileType.mp4 &&
                (cleanAlbum == null ||
                    cleanAlbum.isEmpty ||
                    cleanAlbum == 'Unknown Album')) {
              cleanAlbum = 'Vídeos';
            }
            individualArtists = cleanArtist.isNotEmpty && cleanArtist != 'Artista Desconocido'
                ? StringSanitizer.splitArtists(cleanArtist)
                : <String>[];

            // Fuzzy artist deduplication (only for non-edited tracks)
            if (cleanArtist.isNotEmpty && cleanArtist != 'Artista Desconocido') {
              final match = _findSimilarArtist(cleanArtist, knownArtists);
              if (match != null && match != cleanArtist) {
                final isIgnored = ignoredPairs.any(
                  (p) =>
                      (p.artistA == cleanArtist && p.artistB == match) ||
                      (p.artistA == match && p.artistB == cleanArtist),
                );
                if (!isIgnored) {
                  outcome = ScanOutcome.pendingArtistMerge;
                  mergeExistingArtist = match;
                  mergeCandidateArtist = cleanArtist;
                }
              }
            }
          }

          // Detect download source from path or raw metadata fields
          final downloadSource = StringSanitizer.detectDownloadSource(entity.path) ??
              (rawTitle.isNotEmpty ? StringSanitizer.detectDownloadSource(rawTitle) : null) ??
              (rawArtist.isNotEmpty ? StringSanitizer.detectDownloadSource(rawArtist) : null);

          track
            ..title = cleanTitle
            ..artist = cleanArtist
            ..artists = individualArtists
            ..album = cleanAlbum
            ..genre = meta?.genre?.trim()
            ..downloadSource = downloadSource
            ..audioQuality = fileType == FileType.mp4
                ? 'VIDEO'
                : (fileType == FileType.flac || fileType == FileType.wav
                    ? 'HI-FI'
                    : 'HQ');

          for (final a in individualArtists) {
            if (!knownArtists.contains(a)) knownArtists.add(a);
          }
          if (!knownArtists.contains(cleanArtist)) knownArtists.add(cleanArtist);
        }

        final lookupArtist = track.displayArtist;
        final lookupTitle = track.displayTitle;

        // ── JERARQUÍA DE CARÁTULAS ──────────────────────────────────────────
        // 1. Archivo persistente en .orpheus_cache/covers/ (o customCoverPath existente)
        if (track.customMetadata.customCoverPath == null ||
            track.customMetadata.customCoverPath!.isEmpty ||
            !File(track.customMetadata.customCoverPath!).existsSync()) {
          final cachedCover =
              await mediaCache.getCachedCover(lookupArtist, lookupTitle, scanDir);
          if (cachedCover != null) {
            coverPath = cachedCover.path;
            track.customMetadata.customCoverPath = coverPath;
            track.artStatus = FetchStatus.success;
          }
        }

        // 2. Tags ID3 / metadatos embebidos en el archivo
        if ((coverPath == null || coverPath.isEmpty) &&
            (track.customMetadata.customCoverPath == null ||
                track.customMetadata.customCoverPath!.isEmpty)) {
          if (meta?.picture != null) {
            try {
              coverPath = await _saveCoverArt(
                picture: meta!.picture,
                filePath: entity.path,
                cacheDir: coverCacheDir,
              );
              if (coverPath != null && meta.picture?.data != null) {
                try {
                  await mediaCache.saveCover(
                    lookupArtist,
                    lookupTitle,
                    meta.picture!.data,
                    scanDir,
                  );
                } catch (_) {}
              }
            } catch (_) {}
          }
        }

        // 3. Archivo de imagen local en la misma carpeta del audio (cover.jpg, folder.jpg, {stem}.jpg)
        if ((coverPath == null || coverPath.isEmpty) &&
            (track.customMetadata.customCoverPath == null ||
                track.customMetadata.customCoverPath!.isEmpty)) {
          final localCover = await mediaCache.findLocalCoverFile(entity.path);
          if (localCover != null) {
            try {
              final bytes = await localCover.readAsBytes();
              if (bytes.isNotEmpty) {
                coverPath = await mediaCache.saveCover(
                  lookupArtist,
                  lookupTitle,
                  bytes,
                  scanDir,
                );
              } else {
                coverPath = localCover.path;
              }
            } catch (_) {
              coverPath = localCover.path;
            }
          }
        }

        if (coverPath != null &&
            (track.customMetadata.customCoverPath == null ||
                track.customMetadata.customCoverPath!.isEmpty)) {
          track.customMetadata.customCoverPath = coverPath;
          if (track.artStatus == FetchStatus.none) {
            track.artStatus = FetchStatus.success;
          }
        }

        // ── JERARQUÍA DE LETRAS ─────────────────────────────────────────────
        // 1. Archivo persistente en .orpheus_cache/lyrics/ (o ya en Isar)
        if (track.syncedLyrics == null || track.syncedLyrics!.isEmpty) {
          final cachedLyrics =
              await mediaCache.getCachedLyrics(lookupArtist, lookupTitle, scanDir);
          if (cachedLyrics != null && cachedLyrics.isNotEmpty) {
            track.syncedLyrics = cachedLyrics;
            track.lyricsStatus = FetchStatus.success;
          }
        }

        // 2. Archivo .lrc local en la misma carpeta física del audio
        if (track.syncedLyrics == null || track.syncedLyrics!.isEmpty) {
          final localLrc = await mediaCache.findLocalLrcFile(entity.path);
          if (localLrc != null) {
            try {
              final content = await localLrc.readAsString();
              if (content.trim().isNotEmpty) {
                track.syncedLyrics = content;
                track.lyricsStatus = FetchStatus.success;
                try {
                  await mediaCache.saveLyrics(
                    lookupArtist,
                    lookupTitle,
                    content,
                    scanDir,
                  );
                } catch (_) {}
              }
            } catch (_) {}
          }
        }

        // 3. Letras embebidas en Vorbis comments (archivos FLAC)
        if ((track.syncedLyrics == null || track.syncedLyrics!.isEmpty) && extension == 'flac') {
          try {
            final embeddedLyrics = await VorbisLyricsReader.extractLyricsFromFile(entity.path);
            if (embeddedLyrics != null && embeddedLyrics.trim().isNotEmpty) {
              track.syncedLyrics = embeddedLyrics;
              track.lyricsStatus = FetchStatus.success;
              try {
                await mediaCache.saveLyrics(
                  lookupArtist,
                  lookupTitle,
                  embeddedLyrics,
                  scanDir,
                );
              } catch (_) {}
            }
          } catch (_) {}
        }

        // Rehydrate stats & acoustic vectors from portable library_stats.json
        final trackFp = StringSanitizer.generateTrackFingerprint(
          artist: track.displayArtist,
          title: track.displayTitle,
          durationMs: track.duration * 1000,
        );
        final statsEntry = statsMap[trackFp] ?? statsMap[track.filePath];
        if (statsEntry is Map) {
          if (track.playCount == 0 && statsEntry['playCount'] is int) {
            final pc = statsEntry['playCount'] as int;
            track.playCount = pc;
            track.stats.totalPlays = pc;
          }
          if (track.skipCount == 0 && statsEntry['skipCount'] is int) {
            track.skipCount = statsEntry['skipCount'] as int;
          }
          if (track.lastPlayedAt == null && statsEntry['lastPlayedAt'] is int) {
            track.lastPlayedAt = DateTime.fromMillisecondsSinceEpoch(statsEntry['lastPlayedAt'] as int);
          }
          if (!track.isLiked && statsEntry['isLiked'] == true) {
            track.isLiked = true;
          }
          final acoustic = statsEntry['acoustic'];
          if (acoustic is Map && !track.isScanned) {
            if (acoustic['isScanned'] == true) {
              track.isScanned = true;
              track.rmsEnergy = (acoustic['rmsEnergy'] as num?)?.toDouble() ?? -1.0;
              track.peakDensity = (acoustic['peakDensity'] as num?)?.toDouble() ?? -1.0;
              track.spectralBalance = (acoustic['spectralBalance'] as num?)?.toDouble() ?? -1.0;
            }
          }
        }

        batch.add(track);

        // Flush batch when it reaches the configured size.
        if (batch.length >= _kBatchSize) {
          await _db.saveTracks(batch);
          batch.clear();
          // Yield execution to the event loop so UI animations stay at 60/120fps.
          await Future.delayed(Duration.zero);
        }

        yield ScanResult(
          filePath: entity.path,
          outcome: outcome,
          existingArtist: mergeExistingArtist,
          candidateArtist: mergeCandidateArtist,
        );
      }
    }

    // Flush the remaining batch.
    if (batch.isNotEmpty) {
      await _db.saveTracks(batch);
    }

    // Auto-recover Liked Tracks & Custom Playlists from library_state.json
    if (likedEntries.isNotEmpty || portablePlaylists.isNotEmpty) {
      final allDbTracks = await _db.getAllTracks();
      final fpToTrack = <String, Track>{};
      final trackIdToTrack = <String, Track>{};
      final filenamePrefixToTrack = <String, Track>{};
      final relPathToTrack = <String, Track>{};
      final normalizedRoot = p.normalize(directoryPath);

      for (final t in allDbTracks) {
        final fp = StringSanitizer.generateTrackFingerprint(
          artist: t.displayArtist,
          title: t.displayTitle,
          durationMs: t.duration * 1000,
        );
        fpToTrack[fp] = t;
        trackIdToTrack[t.trackId] = t;

        final fileName = p.basename(t.filePath);
        final underscoreIdx = fileName.indexOf('_');
        if (underscoreIdx > 0) {
          final prefixId = fileName.substring(0, underscoreIdx);
          filenamePrefixToTrack.putIfAbsent(prefixId, () => t);
        }

        try {
          final normPath = p.normalize(t.filePath);
          if (p.isWithin(normalizedRoot, normPath)) {
            relPathToTrack[p.relative(normPath, from: normalizedRoot)] = t;
          }
        } catch (_) {}
      }

      // 1. Recover Liked Tracks
      if (likedEntries.isNotEmpty) {
        final likedPlaylist = await _db.getPlaylistById('__liked__');
        final currentLikedIds = likedPlaylist != null
            ? List<int>.from(likedPlaylist.trackIds)
            : <int>[];
        final newlyLikedTrackIds = Set<String>.from(_db.likedTrackIdsNotifier.value);
        final tracksToMarkLiked = <Track>[];
        var likedChanged = false;

        for (final entry in likedEntries) {
          final matchedTrack = _matchPortableTrack(
            entry,
            fpToTrack: fpToTrack,
            trackIdToTrack: trackIdToTrack,
            filenamePrefixToTrack: filenamePrefixToTrack,
            relPathToTrack: relPathToTrack,
          );
          if (matchedTrack != null) {
            if (!currentLikedIds.contains(matchedTrack.id)) {
              currentLikedIds.add(matchedTrack.id);
              likedChanged = true;
            }
            if (!matchedTrack.isLiked) {
              matchedTrack.isLiked = true;
              tracksToMarkLiked.add(matchedTrack);
            }
            if (newlyLikedTrackIds.add(matchedTrack.trackId)) {
              likedChanged = true;
            }
          }
        }

        if (tracksToMarkLiked.isNotEmpty) {
          await _db.saveTracks(tracksToMarkLiked);
        }

        if (likedPlaylist != null && likedChanged) {
          likedPlaylist.trackIds = currentLikedIds;
          await _db.savePlaylist(likedPlaylist);
          _db.likedTrackIdsNotifier.value = newlyLikedTrackIds;
        }
      }

      // 2. Recover Custom Playlists
      for (final entry in portablePlaylists.entries) {
        final plId = entry.key;
        if (deletedPlaylistIds.contains(plId)) {
          // Skip permanently deleted playlists to prevent resurrection
          continue;
        }
        final plData = entry.value;
        final trackEntries = plData['trackEntries'] as List<Map<String, dynamic>>;

        var playlist = await _db.getPlaylistById(plId);
        playlist ??= Playlist()
          ..playlistId = plId
          ..name = plData['name'] as String
          ..description = plData['description'] as String?
          ..customCoverPath = plData['customCoverPath'] as String?
          ..isDefault = false
          ..updatedAt = plData['updatedAt'] != null
              ? DateTime.fromMillisecondsSinceEpoch(plData['updatedAt'] as int)
              : null;

        final targetIntIds = <int>[];
        for (final item in trackEntries) {
          final matched = _matchPortableTrack(
            item,
            fpToTrack: fpToTrack,
            trackIdToTrack: trackIdToTrack,
            filenamePrefixToTrack: filenamePrefixToTrack,
            relPathToTrack: relPathToTrack,
          );
          if (matched != null) {
            targetIntIds.add(matched.id);
          }
        }

        if (targetIntIds.isNotEmpty) {
          playlist.trackIds = targetIntIds;
          await _db.savePlaylist(playlist);
        }
      }
    }

    // Sync current library state back to .orpheus_cache/library_state.json
    try {
      final allTracks = await _db.getAllTracks();
      final allPlaylists = await _db.getAllPlaylists();
      await mediaCache.exportLibraryState(
        allTracks: allTracks,
        likedTrackIds: _db.likedTrackIdsNotifier.value,
        customPlaylists: allPlaylists,
        musicDirectoryPath: directoryPath,
      );
      await mediaCache.exportLibraryStats(
        allTracks: allTracks,
        musicDirectoryPath: directoryPath,
      );
    } catch (_) {}
    } finally {
      isScanningNotifier.value = false;
    }
  }

  /// Matches a portable `library_state.json` entry against scanned DB tracks,
  /// using `fingerprint` first and falling back to `trackId` (or downloaded
  /// filename prefix `<trackId>_`) and `relativePath`.
  Track? _matchPortableTrack(
    Map<String, dynamic> entry, {
    required Map<String, Track> fpToTrack,
    required Map<String, Track> trackIdToTrack,
    required Map<String, Track> filenamePrefixToTrack,
    required Map<String, Track> relPathToTrack,
  }) {
    final fp = entry['fingerprint'] as String?;
    if (fp != null && fpToTrack.containsKey(fp)) {
      return fpToTrack[fp];
    }
    final trackId = entry['trackId'] as String?;
    if (trackId != null && trackId.isNotEmpty) {
      final byId = trackIdToTrack[trackId] ?? filenamePrefixToTrack[trackId];
      if (byId != null) return byId;
    }
    final relPath = entry['relativePath'] as String?;
    if (relPath != null && relPathToTrack.containsKey(relPath)) {
      return relPathToTrack[relPath];
    }
    return null;
  }

  // ── Private helpers ────────────────────────────────────────────────────────

  /// Collects all unique artist names already in the database.
  /// Used as the corpus for fuzzy matching during the scan.
  Future<Set<String>> _collectKnownArtists() async {
    final tracks = await _db.getAllTracks();
    return {
      for (final t in tracks) ...t.individualArtists,
    };
  }

  /// Searches [knownArtists] for a name that is fuzzy-similar to [artist].
  /// Returns the matching known name, or `null` if none are similar enough.
  String? _findSimilarArtist(String artist, Set<String> knownArtists) {
    for (final known in knownArtists) {
      if (FuzzyMatcher.areArtistsSimilar(artist, known)) {
        return known;
      }
    }
    return null;
  }

  /// Returns the cover-art cache directory, creating it if necessary.
  Future<Directory> _coverArtCacheDir() async {
    final support = await getApplicationSupportDirectory();
    final dir = Directory('${support.path}/cover_art');
    if (!dir.existsSync()) {
      dir.createSync(recursive: true);
    }
    return dir;
  }

  /// Writes embedded cover art to disk and returns the saved file's path.
  ///
  /// Returns `null` if [picture] is null or its data is empty.
  /// The file name is derived from the source [filePath] so it is stable
  /// across re-scans (same file → same cover path, no duplicates on disk).
  Future<String?> _saveCoverArt({
    required Picture? picture,
    required String filePath,
    required Directory cacheDir,
  }) async {
    final data = picture?.data;
    if (data == null || data.isEmpty) return null;

    // Stable filename: sanitised version of the source path.
    final sanitised = filePath
        .replaceAll(RegExp(r'[^a-zA-Z0-9._-]'), '_')
        .replaceAll(RegExp(r'_+'), '_');
    final ext = _mimeToExtension(picture?.mimeType);
    final coverFile = File('${cacheDir.path}/$sanitised$ext');

    // Skip writing if the exact same file already exists (re-scan optimisation).
    if (!coverFile.existsSync()) {
      await coverFile.writeAsBytes(data);
    }

    return coverFile.path;
  }

  /// Returns a stable track identifier for [filePath].
  ///
  /// We use a deterministic string derived from the absolute path.
  /// SHA-256 would be ideal but requires dart:crypto — using a fast
  /// xxh3-style fingerprint is deferred to when we add the crypto package.
  /// For now we encode the path as a URL-safe base64 trimmed to 64 chars.
  String _buildTrackId(String filePath) {
    // Simple but stable: join char codes and format as hex.
    // Replace with a proper hash (crypto package) in a future sprint.
    final codeUnits = filePath.codeUnits;
    var hash = 0xcbf29ce484222325; // FNV-1a offset basis (64-bit).
    for (final unit in codeUnits) {
      hash ^= unit;
      hash = (hash * 0x100000001b3) & 0xFFFFFFFFFFFFFFFF;
    }
    return hash.toRadixString(16).padLeft(16, '0');
  }

  /// Returns the lowercase extension without the dot, or an empty string.
  static String _extensionOf(String path) {
    final dot = path.lastIndexOf('.');
    if (dot == -1 || dot == path.length - 1) return '';
    return path.substring(dot + 1).toLowerCase();
  }

  /// Maps a file extension to the [FileType] enum used by [Track].
  static FileType _fileTypeFromExtension(String ext) {
    return switch (ext.toLowerCase()) {
      'mp3' => FileType.mp3,
      'flac' => FileType.flac,
      'mp4' || 'm4v' || 'webm' || 'mkv' => FileType.mp4, // video containers
      'm4a' => FileType.m4a,
      'wav' => FileType.wav,
      _ => FileType.unknown,
    };
  }

  /// Maps a MIME type string to a file extension for cover art files.
  static String _mimeToExtension(String? mime) {
    return switch (mime) {
      'image/jpeg' || 'image/jpg' => '.jpg',
      'image/png' => '.png',
      'image/webp' => '.webp',
      _ => '.jpg', // safest fallback for embedded ID3 art.
    };
  }

  /// Strips directory and extension from a file path to derive a fallback title.
  static String _stemFromPath(String path) {
    final name = path.split('/').last;
    final dot = name.lastIndexOf('.');
    return dot == -1 ? name : name.substring(0, dot);
  }

  /// Known system or non-media directories to exclude from recursion.
  static const _kIgnoredDirectoryNames = {
    '__macosx',
    'node_modules',
    'lost+found',
    'android',
    '.trash',
    '.git',
    '.orpheus_cache',
    '.thumbnails',
    '.cache',
    '.stversions',
  };

  /// Returns `true` if [dirPath] corresponds to a hidden or system directory.
  static bool _isIgnoredDirectory(String dirPath) {
    final name = dirPath.split('/').last.trim();
    if (name.isEmpty) return false;
    if (name.startsWith('.')) return true;
    return _kIgnoredDirectoryNames.contains(name.toLowerCase());
  }

  /// Returns `true` if [filePath] corresponds to a hidden or system file (e.g. AppleDouble, .DS_Store).
  static bool _isIgnoredFile(String filePath) {
    final name = filePath.split('/').last.trim();
    if (name.isEmpty) return true;
    return name.startsWith('.');
  }
}
