import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../database/local_database.dart';
import '../models/playlist.dart';
import '../models/track.dart';
import '../network/local_sync_client.dart';
import '../utils/debug_logger.dart';
import '../utils/string_sanitizer.dart';
import 'media_cache_service.dart';

/// Status of an offline synchronization download task.
enum SyncDownloadStatus {
  queued,
  downloading,
  verifying,
  completed,
  failed,
  cancelled,
}

/// Represents an individual track download task managed by [SyncDownloadManager].
class SyncDownloadTask {
  final String trackId;
  final Track track;
  final LocalSyncClient client;

  SyncDownloadStatus status;
  int bytesDownloaded;
  int totalBytes;
  double progress;
  double bytesPerSecond;
  String? error;
  String? localFilePath;

  final DateTime queuedAt;
  DateTime? startedAt;
  DateTime? completedAt;

  SyncDownloadTask({
    required this.trackId,
    required this.track,
    required this.client,
    this.status = SyncDownloadStatus.queued,
    this.bytesDownloaded = 0,
    this.totalBytes = 0,
    this.progress = 0.0,
    this.bytesPerSecond = 0.0,
    this.error,
    this.localFilePath,
    DateTime? queuedAt,
    this.startedAt,
    this.completedAt,
  }) : queuedAt = queuedAt ?? DateTime.now();

  /// Whether the task is actively downloading or verifying.
  bool get isRunning =>
      status == SyncDownloadStatus.downloading ||
      status == SyncDownloadStatus.verifying;

  /// Whether the task has reached a terminal state.
  bool get isFinished =>
      status == SyncDownloadStatus.completed ||
      status == SyncDownloadStatus.failed ||
      status == SyncDownloadStatus.cancelled;

  /// Current percentage (0 to 100).
  int get percentage => (progress * 100).clamp(0, 100).round();

  /// Formatted human-readable download speed.
  String get formattedSpeed {
    if (bytesPerSecond <= 0) return '0 B/s';
    if (bytesPerSecond < 1024) {
      return '${bytesPerSecond.toStringAsFixed(0)} B/s';
    }
    if (bytesPerSecond < 1024 * 1024) {
      return '${(bytesPerSecond / 1024).toStringAsFixed(1)} KB/s';
    }
    return '${(bytesPerSecond / (1024 * 1024)).toStringAsFixed(2)} MB/s';
  }
}

/// Aggregate summary of all sync download tasks.
class SyncProgressSummary {
  final int totalTasks;
  final int queuedTasks;
  final int activeTasks;
  final int completedTasks;
  final int failedTasks;
  final int cancelledTasks;
  final int totalBytesDownloaded;
  final int totalExpectedBytes;
  final double overallProgress;
  final double overallSpeedBytesPerSec;

  const SyncProgressSummary({
    required this.totalTasks,
    required this.queuedTasks,
    required this.activeTasks,
    required this.completedTasks,
    required this.failedTasks,
    required this.cancelledTasks,
    required this.totalBytesDownloaded,
    required this.totalExpectedBytes,
    required this.overallProgress,
    required this.overallSpeedBytesPerSec,
  });

  factory SyncProgressSummary.empty() => const SyncProgressSummary(
        totalTasks: 0,
        queuedTasks: 0,
        activeTasks: 0,
        completedTasks: 0,
        failedTasks: 0,
        cancelledTasks: 0,
        totalBytesDownloaded: 0,
        totalExpectedBytes: 0,
        overallProgress: 0.0,
        overallSpeedBytesPerSec: 0.0,
      );

  /// Whether no tasks are currently queued or running.
  bool get isIdle => activeTasks == 0 && queuedTasks == 0;
}

/// Orchestrates batch and selective track downloads from remote Orpheus desktop
/// nodes to local storage, validating SHA-256 checksums and automatically updating
/// the local Isar database.
class SyncDownloadManager {
  // ── Singleton Boilerplate ──────────────────────────────────────────────────

  SyncDownloadManager._internal({
    LocalDatabase? db,
    this.customDownloadDirectory,
    this.maxConcurrentDownloads = 1,
    this.chunkTimeout = const Duration(seconds: 12),
  }) : _db = db ?? LocalDatabase.instance;

  static final SyncDownloadManager instance = SyncDownloadManager._internal();

  factory SyncDownloadManager({
    LocalDatabase? db,
    Directory? customDownloadDirectory,
    int maxConcurrentDownloads = 1,
    Duration chunkTimeout = const Duration(seconds: 12),
  }) {
    if (db != null ||
        customDownloadDirectory != null ||
        chunkTimeout != const Duration(seconds: 12)) {
      return SyncDownloadManager._internal(
        db: db,
        customDownloadDirectory: customDownloadDirectory,
        maxConcurrentDownloads: maxConcurrentDownloads,
        chunkTimeout: chunkTimeout,
      );
    }
    return instance;
  }

  // ── Dependencies & State ───────────────────────────────────────────────────

  final LocalDatabase _db;

  /// Custom destination directory override (useful for testing or user config).
  Directory? customDownloadDirectory;

  /// Maximum number of simultaneous downloads.
  int maxConcurrentDownloads;

  /// Inactivity timeout between streaming data chunks (defaults to 12 seconds).
  Duration chunkTimeout;

  final Map<String, SyncDownloadTask> _tasks = {};
  final List<String> _queue = [];
  final Set<String> _activeTrackIds = {};
  final Map<String, bool> _cancellationFlags = {};
  final Map<String, IOSink> _activeSinks = {};
  final Map<String, Set<String>> _pendingPlaylistTracks = {};
  final Map<String, List<String>> _pendingPlaylistTrackOrder = {};
  Future<void> _reconcileChain = Future<void>.value();

  bool _isDisposed = false;

  // ── Streams and Notifiers ──────────────────────────────────────────────────

  final _taskUpdateController = StreamController<SyncDownloadTask>.broadcast();
  Stream<SyncDownloadTask> get onTaskUpdated => _taskUpdateController.stream;

  final _summaryUpdateController =
      StreamController<SyncProgressSummary>.broadcast();
  Stream<SyncProgressSummary> get onSummaryUpdated =>
      _summaryUpdateController.stream;

  final _downloadNoticeController = StreamController<String>.broadcast();
  Stream<String> get downloadNoticeStream => _downloadNoticeController.stream;

  final summaryNotifier =
      ValueNotifier<SyncProgressSummary>(SyncProgressSummary.empty());

  // ── Directory Resolution ───────────────────────────────────────────────────
  // ── Directory Resolution & Custom Path Management ─────────────────────────

  /// Resolves the absolute directory on disk where synchronized files will be stored.
  ///
  /// Priority:
  /// 1. In-memory [customDownloadDirectory] override (e.g. for unit tests or transient sessions).
  /// 2. Persisted custom download path in [LocalDatabase] ([AppConfig.customDownloadPath]).
  /// 3. Default clean documents path: `<ApplicationDocumentsDirectory>/Orpheus/Downloads`.
  /// 4. Fallback support path: `<ApplicationSupportDirectory>/downloads`.
  /// 5. Temporary directory fallback.
  Future<Directory> resolveDownloadDirectory() async {
    if (customDownloadDirectory != null) {
      if (!customDownloadDirectory!.existsSync()) {
        try {
          await customDownloadDirectory!.create(recursive: true);
        } catch (_) {}
      }
      return customDownloadDirectory!;
    }

    try {
      final persistedPath = await _db.getCustomDownloadPath();
      if (persistedPath != null && persistedPath.trim().isNotEmpty) {
        final dir = Directory(persistedPath.trim());
        if (!dir.existsSync()) {
          await dir.create(recursive: true);
        }
        return dir;
      }
    } catch (_) {}

    try {
      final docDir = await getApplicationDocumentsDirectory();
      final baseDir = Directory(p.join(docDir.path, 'Orpheus', 'Downloads'));
      if (!baseDir.existsSync()) {
        await baseDir.create(recursive: true);
      }
      return baseDir;
    } catch (_) {
      try {
        final supportDir = await getApplicationSupportDirectory();
        final fallbackDir = Directory(p.join(supportDir.path, 'downloads'));
        if (!fallbackDir.existsSync()) {
          await fallbackDir.create(recursive: true);
        }
        return fallbackDir;
      } catch (_) {
        return Directory.systemTemp.createTempSync('orpheus_downloads_');
      }
    }
  }

  /// Sets a custom download directory, optionally persisting it in the local database.
  ///
  /// If [directory] is `null`, resets to the default Documents/Orpheus/Downloads directory.
  /// If [persist] is `true` (default), the preference is saved in [LocalDatabase] for future sessions.
  Future<void> setCustomDownloadDirectory(Directory? directory, {bool persist = true}) async {
    customDownloadDirectory = directory;
    if (directory != null && !directory.existsSync()) {
      try {
        await directory.create(recursive: true);
      } catch (_) {}
    }
    if (persist) {
      try {
        await _db.setCustomDownloadPath(directory?.path);
      } catch (_) {}
    }
  }

  /// Sets a custom download directory by path string, optionally persisting it in the local database.
  Future<void> setCustomDownloadPath(String? path, {bool persist = true}) async {
    final clean = path?.trim();
    final dir = (clean != null && clean.isNotEmpty) ? Directory(clean) : null;
    await setCustomDownloadDirectory(dir, persist: persist);
  }

  /// Returns the current active download directory path on disk.
  Future<String> getActiveDownloadPath() async {
    final dir = await resolveDownloadDirectory();
    return dir.path;
  }

  /// Resets the download directory to the default Documents/Orpheus/Downloads directory.
  Future<void> resetToDefaultDownloadDirectory({bool persist = true}) async {
    await setCustomDownloadDirectory(null, persist: persist);
  }

  /// Returns `true` if a custom download directory is currently active (in-memory or in database).
  Future<bool> isCustomDirectoryConfigured() async {
    if (customDownloadDirectory != null) return true;
    try {
      final persisted = await _db.getCustomDownloadPath();
      return persisted != null && persisted.trim().isNotEmpty;
    } catch (_) {
      return false;
    }
  }

  // ── Task Queries ───────────────────────────────────────────────────────────

  SyncDownloadTask? getTask(String trackId) => _tasks[trackId];

  List<SyncDownloadTask> get allTasks => _tasks.values.toList();

  List<SyncDownloadTask> get activeTasks =>
      _tasks.values.where((t) => t.isRunning).toList();

  List<SyncDownloadTask> get queuedTasks => _tasks.values
      .where((t) => t.status == SyncDownloadStatus.queued)
      .toList();

  List<SyncDownloadTask> get completedTasks => _tasks.values
      .where((t) => t.status == SyncDownloadStatus.completed)
      .toList();

  List<SyncDownloadTask> get failedTasks => _tasks.values
      .where((t) => t.status == SyncDownloadStatus.failed)
      .toList();

  SyncProgressSummary get currentSummary => _calculateSummary();

  /// Checks whether [trackId] is already downloaded and present on the local filesystem.
  Future<bool> isTrackDownloadedLocally(String trackId) async {
    final task = _tasks[trackId];
    if (task != null && task.status == SyncDownloadStatus.completed) {
      if (task.localFilePath != null && File(task.localFilePath!).existsSync()) {
        return true;
      }
    }
    try {
      final inDb = await _db.getTrackByTrackId(trackId);
      if (inDb != null) {
        final path = inDb.filePath;
        if (!path.startsWith('http://') && !path.startsWith('https://')) {
          if (File(path).existsSync()) {
            return true;
          }
        }
      }
    } catch (_) {}
    return false;
  }

  /// For testing: registers a task directly in memory and emits updates.
  void registerTaskForTesting(SyncDownloadTask task) {
    _tasks[task.trackId] = task;
    _emitTaskUpdate(task);
  }

  /// For testing: clears all tasks and resets state.
  void clearTasksForTesting() {
    _tasks.clear();
    _queue.clear();
    _activeTrackIds.clear();
    summaryNotifier.value = SyncProgressSummary.empty();
  }

  // ── Enqueue Operations ─────────────────────────────────────────────────────

  LocalSyncClient _resolveClient(Track track, LocalSyncClient? client) {
    if (client != null) return client;
    final uri = Uri.tryParse(track.filePath);
    if (uri != null && uri.hasAuthority && uri.host.isNotEmpty) {
      final port = uri.hasPort ? uri.port : 50505;
      return LocalSyncClient(
        baseUrl: 'http://${uri.host}:$port',
      );
    }
    return LocalSyncClient();
  }

  /// Enqueues a single [remoteTrack] for offline download using [client].
  Future<SyncDownloadTask> enqueueTrack(
    Track remoteTrack, {
    LocalSyncClient? client,
    bool startImmediately = true,
  }) async {
    final trackId = remoteTrack.trackId;
    final effectiveClient = _resolveClient(remoteTrack, client);

    // If already active or queued, return existing task
    final existing = _tasks[trackId];
    if (existing != null && (existing.isRunning || existing.status == SyncDownloadStatus.queued)) {
      return existing;
    }

    final task = SyncDownloadTask(
      trackId: trackId,
      track: remoteTrack,
      client: effectiveClient,
      status: SyncDownloadStatus.queued,
    );

    _tasks[trackId] = task;
    _cancellationFlags.remove(trackId);
    _queue.add(trackId);

    _emitTaskUpdate(task);

    if (startImmediately) {
      _processQueue();
    }

    return task;
  }

  /// Enqueues a collection of [remoteTracks] for batch download.
  ///
  /// If [skipAlreadyDownloaded] is `true` (default), tracks that already exist
  /// on disk are omitted to avoid duplicate network transfers.
  Future<List<SyncDownloadTask>> enqueueTracks(
    List<Track> remoteTracks, {
    LocalSyncClient? client,
    bool skipAlreadyDownloaded = true,
  }) async {
    final List<SyncDownloadTask> enqueued = [];
    for (final track in remoteTracks) {
      if (skipAlreadyDownloaded) {
        final isDownloaded = await isTrackDownloadedLocally(track.trackId);
        if (isDownloaded) continue;
      }

      final task = await enqueueTrack(
        track,
        client: client,
        startImmediately: false,
      );
      enqueued.add(task);
    }

    _processQueue();
    return enqueued;
  }

  /// Enqueues all tracks belonging to [albumName] for batch download.
  Future<List<SyncDownloadTask>> enqueueAlbum(
    String albumName,
    List<Track> catalogTracks, {
    LocalSyncClient? client,
    bool skipAlreadyDownloaded = true,
  }) async {
    final albumTracks = catalogTracks
        .where((t) => t.displayAlbum.toLowerCase() == albumName.toLowerCase())
        .toList();
    return enqueueTracks(
      albumTracks,
      client: client,
      skipAlreadyDownloaded: skipAlreadyDownloaded,
    );
  }

  /// Enqueues all tracks belonging to [artistName] for batch download.
  Future<List<SyncDownloadTask>> enqueueArtist(
    String artistName,
    List<Track> catalogTracks, {
    LocalSyncClient? client,
    bool skipAlreadyDownloaded = true,
  }) async {
    final artistTracks = catalogTracks
        .where((t) => t.displayArtist.toLowerCase() == artistName.toLowerCase())
        .toList();
    return enqueueTracks(
      artistTracks,
      client: client,
      skipAlreadyDownloaded: skipAlreadyDownloaded,
    );
  }

  /// Enqueues all tracks in a local [playlist] and associates them upon download.
  Future<List<SyncDownloadTask>> enqueuePlaylist(
    Playlist playlist,
    List<Track> playlistTracks, {
    LocalSyncClient? client,
    bool skipAlreadyDownloaded = true,
  }) async {
    final tasks = await enqueueTracks(
      playlistTracks,
      client: client,
      skipAlreadyDownloaded: skipAlreadyDownloaded,
    );

    try {
      await _db.savePlaylist(playlist);
    } catch (_) {}

    return tasks;
  }

  /// Enqueues all tracks in a [RemotePlaylist] for download and safely creates or reconciles
  /// the local [Playlist] in the Isar database, preserving exact track order regardless
  /// of asynchronous download completion order.
  Future<List<SyncDownloadTask>> enqueueRemotePlaylist(
    RemotePlaylist remotePlaylist,
    List<Track> allRemoteTracks, {
    LocalSyncClient? client,
    bool skipAlreadyDownloaded = true,
  }) async {
    final trackByUuid = <String, Track>{
      for (final t in allRemoteTracks) t.trackId: t,
    };
    final orderedTracks = <Track>[
      for (final id in remotePlaylist.trackIds)
        if (trackByUuid[id] != null) trackByUuid[id]!,
    ];

    final tasks = await enqueueTracks(
      orderedTracks,
      client: client,
      skipAlreadyDownloaded: skipAlreadyDownloaded,
    );

    try {
      final playlist = await _db.getPlaylistById(remotePlaylist.playlistId) ??
          (Playlist()
            ..playlistId = remotePlaylist.playlistId
            ..name = remotePlaylist.name
            ..description = remotePlaylist.description
            ..trackIds = []);

      playlist.name = remotePlaylist.name;
      playlist.description = remotePlaylist.description;
      playlist.updatedAt = DateTime.now();

      _pendingPlaylistTrackOrder[remotePlaylist.playlistId] =
          List<String>.from(remotePlaylist.trackIds);

      final resolvedRemoteIds = <int>[];
      final expectedSet = remotePlaylist.trackIds.toSet();
      final allResolvedIdsForExpected = <int>{};
      bool hasPending = false;

      for (final trackId in remotePlaylist.trackIds) {
        final existingTrack = await _db.getTrackByTrackId(trackId);
        if (existingTrack != null) {
          resolvedRemoteIds.add(existingTrack.id);
          allResolvedIdsForExpected.add(existingTrack.id);
        } else {
          hasPending = true;
          _pendingPlaylistTracks
              .putIfAbsent(trackId, () => {})
              .add(remotePlaylist.playlistId);
        }
      }

      // Preserve any existing local entries not covered by this remote snapshot,
      // then append the resolved remote tracks in exact remotePlaylist.trackIds order.
      final preservedLocalIds = playlist.trackIds
          .where((id) => !allResolvedIdsForExpected.contains(id))
          .toList();
      playlist.trackIds = [...preservedLocalIds, ...resolvedRemoteIds];
      await _db.savePlaylist(playlist);

      if (!hasPending || expectedSet.isEmpty) {
        _pendingPlaylistTrackOrder.remove(remotePlaylist.playlistId);
      }
      await _persistPendingPlaylistOrder();
      await _syncPortableBackup();
    } catch (e) {
      DebugLogger.log('SyncDownloadManager: Error reconciling remote playlist: $e');
    }

    return tasks;
  }

  // ── Cancellation and Queue Management ──────────────────────────────────────

  /// Cancels an active or queued download task for [trackId].
  void cancel(String trackId) {
    _cancellationFlags[trackId] = true;
    _queue.remove(trackId);

    final task = _tasks[trackId];
    if (task != null) {
      task.status = SyncDownloadStatus.cancelled;
      _emitTaskUpdate(task);
    }

    final sink = _activeSinks.remove(trackId);
    if (sink != null) {
      try {
        sink.close();
      } catch (_) {}
    }

    _activeTrackIds.remove(trackId);
    _processQueue();
  }

  /// Cancels all queued and active download tasks.
  void cancelAll() {
    for (final trackId in _tasks.keys.toList()) {
      _cancellationFlags[trackId] = true;
      final task = _tasks[trackId];
      if (task != null && !task.isFinished) {
        task.status = SyncDownloadStatus.cancelled;
        _emitTaskUpdate(task);
      }
    }

    _queue.clear();

    for (final sink in _activeSinks.values) {
      try {
        sink.close();
      } catch (_) {}
    }
    _activeSinks.clear();
    _activeTrackIds.clear();

    _emitSummary();
  }

  /// Removes finished (completed, failed, or cancelled) tasks from tracking.
  void clearFinishedTasks() {
    _tasks.removeWhere((_, task) => task.isFinished);
    _emitSummary();
  }

  // ── Queue Processing Engine ────────────────────────────────────────────────

  void _processQueue() {
    if (_isDisposed) return;

    while (_activeTrackIds.length < maxConcurrentDownloads && _queue.isNotEmpty) {
      final nextTrackId = _queue.removeAt(0);
      final task = _tasks[nextTrackId];

      if (task == null || task.status == SyncDownloadStatus.cancelled) {
        continue;
      }

      _activeTrackIds.add(nextTrackId);
      _executeDownload(task);
    }

    _emitSummary();
  }

  Future<void> _executeDownload(SyncDownloadTask task) async {
    final trackId = task.trackId;
    File? tempFile;

    try {
      task.status = SyncDownloadStatus.downloading;
      task.startedAt = DateTime.now();
      task.bytesDownloaded = 0;
      task.progress = 0.0;
      task.bytesPerSecond = 0.0;
      _emitTaskUpdate(task);

      final downloadDir = await resolveDownloadDirectory();
      await downloadDir.create(recursive: true);

      final ext = task.track.fileType != FileType.unknown
          ? task.track.fileType.name
          : 'mp3';

      final safeArtist = StringSanitizer.sanitizePathSegment(
        task.track.displayArtist,
        fallback: 'Unknown Artist',
      );
      final safeAlbum = StringSanitizer.sanitizePathSegment(
        task.track.displayAlbum,
        fallback: 'Unknown Album',
      );
      final safeTitle = StringSanitizer.sanitizePathSegment(
        task.track.displayTitle,
        fallback: 'Track_${task.trackId}',
      );

      final targetDir = Directory(p.join(downloadDir.path, safeArtist, safeAlbum));
      await targetDir.create(recursive: true);

      final fileName = '${task.trackId}_$safeTitle.$ext';
      final targetFile = File(p.join(targetDir.path, fileName));
      tempFile = File(p.join(targetDir.path, '$fileName.part'));

      if (_cancellationFlags[trackId] == true) {
        if (tempFile.existsSync()) {
          await tempFile.delete();
        }
        try {
          if (targetDir.existsSync() && targetDir.listSync().isEmpty) {
            targetDir.deleteSync();
            final artistDir = targetDir.parent;
            if (artistDir.existsSync() &&
                artistDir.path != downloadDir.path &&
                artistDir.listSync().isEmpty) {
              artistDir.deleteSync();
            }
          }
        } catch (_) {}
        task.status = SyncDownloadStatus.cancelled;
        _emitTaskUpdate(task);
        return;
      }

      // Stream the media binary
      final streamedResponse =
          await task.client.openDownloadStream(task.trackId);

      if (streamedResponse.statusCode != 200) {
        throw LocalSyncClientException(
          'Download failed with HTTP ${streamedResponse.statusCode}',
          statusCode: streamedResponse.statusCode,
        );
      }

      task.totalBytes = streamedResponse.contentLength ?? 0;
      final expectedSha = streamedResponse.headers['x-orpheus-sha256'] ??
          streamedResponse.headers['X-Orpheus-SHA256'];

      if (tempFile.existsSync()) {
        await tempFile.delete();
      }

      final sink = tempFile.openWrite();
      _activeSinks[trackId] = sink;

      final stopwatch = Stopwatch()..start();
      DateTime lastEmitTime = DateTime.now();

      final timedStream = streamedResponse.stream.timeout(
        chunkTimeout,
        onTimeout: (EventSink<List<int>> eventSink) {
          eventSink.addError(
            TimeoutException('Descarga interrumpida: sin datos por más de ${chunkTimeout.inSeconds}s'),
          );
        },
      );

      await for (final chunk in timedStream) {
        if (_cancellationFlags[trackId] == true) {
          await sink.close();
          _activeSinks.remove(trackId);
          if (tempFile.existsSync()) {
            await tempFile.delete();
          }
          try {
            final parent = tempFile.parent;
            if (parent.existsSync() && parent.listSync().isEmpty) {
              parent.deleteSync();
              final grandParent = parent.parent;
              if (grandParent.existsSync() &&
                  grandParent.path != downloadDir.path &&
                  grandParent.listSync().isEmpty) {
                grandParent.deleteSync();
              }
            }
          } catch (_) {}
          task.status = SyncDownloadStatus.cancelled;
          _emitTaskUpdate(task);
          return;
        }

        sink.add(chunk);
        task.bytesDownloaded += chunk.length;

        if (task.totalBytes > 0) {
          task.progress = (task.bytesDownloaded / task.totalBytes).clamp(0.0, 1.0);
        }

        final elapsedMs = stopwatch.elapsedMilliseconds;
        if (elapsedMs > 0) {
          task.bytesPerSecond = (task.bytesDownloaded / elapsedMs) * 1000.0;
        }

        final now = DateTime.now();
        if (now.difference(lastEmitTime).inMilliseconds >= 120) {
          lastEmitTime = now;
          _emitTaskUpdate(task);
        }
      }

      await sink.flush();
      await sink.close();
      _activeSinks.remove(trackId);

      // Verify SHA-256 integrity
      task.status = SyncDownloadStatus.verifying;
      _emitTaskUpdate(task);

      final fileBytes = await tempFile.readAsBytes();
      final actualSha = sha256.convert(fileBytes).toString().toLowerCase();

      if (expectedSha != null && expectedSha.trim().isNotEmpty) {
        final cleanExpected = expectedSha.trim().toLowerCase();
        if (actualSha != cleanExpected) {
          if (tempFile.existsSync()) {
            await tempFile.delete();
          }
          throw LocalSyncClientException(
            'SHA-256 verification failed for track $trackId. Expected $cleanExpected but got $actualSha',
          );
        }
      }

      // Finalize destination file
      if (targetFile.existsSync()) {
        await targetFile.delete();
      }
      await tempFile.rename(targetFile.path);
      task.localFilePath = targetFile.path;

      // Optional: Fetch cover artwork and persist locally
      final remoteArtUrl = task.track.customMetadata.customCoverPath;
      if (remoteArtUrl != null &&
          (remoteArtUrl.startsWith('http://') || remoteArtUrl.startsWith('https://'))) {
        try {
          final artResponse = await task.client.httpClient.get(Uri.parse(remoteArtUrl));
          if (artResponse.statusCode == 200) {
            final coversDir = Directory(p.join(downloadDir.path, 'covers'));
            await coversDir.create(recursive: true);
            final artFile = File(p.join(coversDir.path, '$trackId.jpg'));
            await artFile.writeAsBytes(artResponse.bodyBytes);
            task.track.customMetadata.customCoverPath = artFile.path;
            task.track.hasCustomMetadata = true;
          }
        } catch (_) {}
      }

      // Update track file path and persist in Isar database
      task.track.filePath = targetFile.path;
      task.track.downloadSource = task.client.getDownloadUrl(task.trackId);

      try {
        final existing = await _db.getTrackByTrackId(task.trackId);
        if (existing != null) {
          existing.filePath = targetFile.path;
          existing.customMetadata = task.track.customMetadata;
          existing.hasCustomMetadata = task.track.hasCustomMetadata;
          existing.downloadSource = task.track.downloadSource;
          if (task.track.isLiked) existing.isLiked = true;
          if (task.track.title != null) existing.title = task.track.title;
          if (task.track.artist != null) existing.artist = task.track.artist;
          if (task.track.album != null) existing.album = task.track.album;
          if (task.track.duration > 0) existing.duration = task.track.duration;
          existing.fileType = task.track.fileType;
          await _db.saveTrack(existing);
        } else {
          await _db.saveTrack(task.track);
        }

        final savedTrack = existing ?? await _db.getTrackByTrackId(task.trackId);
        if (savedTrack != null) {
          await _syncLikedStatus(savedTrack);
          await _reconcilePendingPlaylists(savedTrack.id, task.trackId);
          await _syncPortableBackup();
        }
      } catch (e) {
        DebugLogger.log('SyncDownloadManager: Error saving track to DB: $e');
      }

      task.status = SyncDownloadStatus.completed;
      task.completedAt = DateTime.now();
      task.progress = 1.0;
      _emitTaskUpdate(task);
      DebugLogger.log(
        'SyncDownloadManager: Successfully downloaded track $trackId -> ${targetFile.path}',
      );
    } catch (e) {
      final sink = _activeSinks.remove(trackId);
      if (sink != null) {
        try {
          await sink.close();
        } catch (_) {}
      }
      if (tempFile != null && tempFile.existsSync()) {
        try {
          await tempFile.delete();
        } catch (_) {}
      }
      if (tempFile != null) {
        try {
          final parent = tempFile.parent;
          final downloadDir = await resolveDownloadDirectory();
          if (parent.existsSync() && parent.listSync().isEmpty) {
            parent.deleteSync();
            final grandParent = parent.parent;
            if (grandParent.existsSync() &&
                grandParent.path != downloadDir.path &&
                grandParent.listSync().isEmpty) {
              grandParent.deleteSync();
            }
          }
        } catch (_) {}
      }
      if (_cancellationFlags[trackId] != true && task.status != SyncDownloadStatus.cancelled) {
        task.status = SyncDownloadStatus.failed;
        if (e is TimeoutException) {
          task.error = e.message ?? 'Descarga interrumpida: tiempo de espera agotado';
        } else if (e is LocalSyncClientException) {
          if (e.statusCode == 429) {
            const msg =
                'Ya hay muchos dispositivos descargando. Por favor espera un momento.';
            task.error = msg;
            if (!_isDisposed) {
              _downloadNoticeController.add(msg);
            }
          } else {
            task.error = e.message;
          }
        } else {
          task.error = e.toString();
        }
        _emitTaskUpdate(task);
      }
      DebugLogger.log('SyncDownloadManager: Download error for $trackId: $e');
    } finally {
      _activeTrackIds.remove(trackId);
      _cancellationFlags.remove(trackId);
      _processQueue();
    }
  }

  // ── Summary & Emitters ─────────────────────────────────────────────────────

  void _emitTaskUpdate(SyncDownloadTask task) {
    if (_isDisposed) return;
    _taskUpdateController.add(task);
    _emitSummary();
  }

  void _emitSummary() {
    if (_isDisposed) return;
    final summary = _calculateSummary();
    summaryNotifier.value = summary;
    _summaryUpdateController.add(summary);
  }

  SyncProgressSummary _calculateSummary() {
    int queued = 0;
    int active = 0;
    int completed = 0;
    int failed = 0;
    int cancelled = 0;
    int downloadedBytes = 0;
    int expectedBytes = 0;
    double speedSum = 0.0;

    for (final task in _tasks.values) {
      switch (task.status) {
        case SyncDownloadStatus.queued:
          queued++;
          break;
        case SyncDownloadStatus.downloading:
        case SyncDownloadStatus.verifying:
          active++;
          downloadedBytes += task.bytesDownloaded;
          expectedBytes += task.totalBytes;
          speedSum += task.bytesPerSecond;
          break;
        case SyncDownloadStatus.completed:
          completed++;
          downloadedBytes += task.totalBytes > 0 ? task.totalBytes : task.bytesDownloaded;
          expectedBytes += task.totalBytes > 0 ? task.totalBytes : task.bytesDownloaded;
          break;
        case SyncDownloadStatus.failed:
          failed++;
          break;
        case SyncDownloadStatus.cancelled:
          cancelled++;
          break;
      }
    }

    final total = _tasks.length;
    double progress = 0.0;
    if (total > 0) {
      if (expectedBytes > 0) {
        progress = (downloadedBytes / expectedBytes).clamp(0.0, 1.0);
      } else {
        progress = completed / total;
      }
    }

    return SyncProgressSummary(
      totalTasks: total,
      queuedTasks: queued,
      activeTasks: active,
      completedTasks: completed,
      failedTasks: failed,
      cancelledTasks: cancelled,
      totalBytesDownloaded: downloadedBytes,
      totalExpectedBytes: expectedBytes,
      overallProgress: progress,
      overallSpeedBytesPerSec: speedSum,
    );
  }

  /// Synchronizes `isLiked` status for a freshly downloaded track with the
  /// `'__liked__'` system playlist and reactive notifier.
  Future<void> _syncLikedStatus(Track track) async {
    if (!track.isLiked) return;
    try {
      final likedPlaylist = await _db.getPlaylistById('__liked__');
      if (likedPlaylist != null && !likedPlaylist.trackIds.contains(track.id)) {
        likedPlaylist.trackIds = List<int>.from(likedPlaylist.trackIds)..add(track.id);
        likedPlaylist.updatedAt = DateTime.now();
        await _db.savePlaylist(likedPlaylist);
      }

      final updatedSet = Set<String>.from(_db.likedTrackIdsNotifier.value);
      if (updatedSet.add(track.trackId)) {
        _db.likedTrackIdsNotifier.value = updatedSet;
      }
    } catch (e) {
      DebugLogger.log('SyncDownloadManager: Error syncing liked status: $e');
    }
  }

  /// Persists portable playlists and liked tracks state into `<downloadDir>/.orpheus_cache/library_state.json`.
  Future<void> _syncPortableBackup() async {
    try {
      final downloadDir = await resolveDownloadDirectory();
      if (!downloadDir.existsSync()) return;

      final allTracks = await _db.getAllTracks();
      final allPlaylists = await _db.getAllPlaylists();
      final likedIds = <String>{
        ..._db.likedTrackIdsNotifier.value,
        for (final t in allTracks)
          if (t.isLiked) t.trackId,
      };

      await MediaCacheService.instance.exportLibraryState(
        allTracks: allTracks,
        likedTrackIds: likedIds,
        customPlaylists: allPlaylists,
        musicDirectoryPath: downloadDir.path,
      );
    } catch (e) {
      DebugLogger.log('SyncDownloadManager: Error exporting portable backup: $e');
    }
  }

  Future<File> _pendingPlaylistsFile() async {
    final downloadDir = await resolveDownloadDirectory();
    final cacheDir = Directory(p.join(downloadDir.path, '.orpheus_cache'));
    if (!cacheDir.existsSync()) {
      await cacheDir.create(recursive: true);
    }
    return File(p.join(cacheDir.path, 'pending_playlists.json'));
  }

  Future<void> _persistPendingPlaylistOrder() async {
    try {
      final file = await _pendingPlaylistsFile();
      if (_pendingPlaylistTrackOrder.isEmpty) {
        if (await file.exists()) {
          await file.delete();
        }
        return;
      }
      await file.writeAsString(jsonEncode(_pendingPlaylistTrackOrder));
    } catch (_) {}
  }

  Future<void> _hydratePendingPlaylistOrderIfEmpty() async {
    if (_pendingPlaylistTrackOrder.isNotEmpty) return;
    try {
      final file = await _pendingPlaylistsFile();
      if (!await file.exists()) return;
      final decoded = jsonDecode(await file.readAsString());
      if (decoded is Map<String, dynamic>) {
        for (final entry in decoded.entries) {
          if (entry.value is List) {
            _pendingPlaylistTrackOrder[entry.key] =
                (entry.value as List).map((e) => e.toString()).toList();
          }
        }
      }
    } catch (_) {}
  }

  /// Links a freshly downloaded and saved track into any local playlists that were
  /// downloaded from remote nodes, preserving the original playlist track order.
  Future<void> _reconcilePendingPlaylists(int localId, String trackId) {
    final completer = Completer<void>();
    _reconcileChain = _reconcileChain.then((_) async {
      try {
        await _hydratePendingPlaylistOrderIfEmpty();

        final waitingIds = <String>{
          ...?_pendingPlaylistTracks.remove(trackId),
          for (final entry in _pendingPlaylistTrackOrder.entries)
            if (entry.value.contains(trackId)) entry.key,
        };
        if (waitingIds.isEmpty) {
          completer.complete();
          return;
        }

        for (final playlistId in waitingIds) {
          try {
            final playlist = await _db.getPlaylistById(playlistId);
            if (playlist == null) continue;

            final expectedOrder = _pendingPlaylistTrackOrder[playlistId];
            if (expectedOrder != null && expectedOrder.isNotEmpty) {
              final resolvedOrderedIds = <int>[];
              final resolvedIdSet = <int>{};
              bool stillHasPending = false;

              for (final uuid in expectedOrder) {
                final t = await _db.getTrackByTrackId(uuid);
                if (t != null) {
                  resolvedOrderedIds.add(t.id);
                  resolvedIdSet.add(t.id);
                } else {
                  stillHasPending = true;
                }
              }

              final preservedLocalIds = playlist.trackIds
                  .where((id) => !resolvedIdSet.contains(id))
                  .toList();
              playlist.trackIds = [...preservedLocalIds, ...resolvedOrderedIds];
              playlist.updatedAt = DateTime.now();
              await _db.savePlaylist(playlist);

              if (!stillHasPending) {
                _pendingPlaylistTrackOrder.remove(playlistId);
              }
            } else if (!playlist.trackIds.contains(localId)) {
              playlist.trackIds = List<int>.from(playlist.trackIds)..add(localId);
              playlist.updatedAt = DateTime.now();
              await _db.savePlaylist(playlist);
            }
          } catch (_) {}
        }

        await _persistPendingPlaylistOrder();
        completer.complete();
      } catch (e, s) {
        completer.completeError(e, s);
      }
    });
    return completer.future;
  }

  /// Disposes active sinks and stream controllers.
  void dispose() {
    _isDisposed = true;
    cancelAll();
    _taskUpdateController.close();
    _summaryUpdateController.close();
    summaryNotifier.dispose();
  }
}
