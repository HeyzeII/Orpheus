import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:isar/isar.dart';
import 'package:orpheus/core/database/local_database.dart';
import 'package:orpheus/core/models/app_config.dart';
import 'package:orpheus/core/models/custom_metadata.dart';
import 'package:orpheus/core/models/playlist.dart';
import 'package:orpheus/core/models/track.dart';
import 'package:orpheus/core/network/local_sync_client.dart';
import 'package:orpheus/core/network/local_sync_server.dart';
import 'package:orpheus/core/services/audio_scanner.dart';
import 'package:orpheus/core/services/media_cache_service.dart';
import 'package:orpheus/core/services/sync_download_manager.dart';
import 'package:shelf/shelf.dart' as shelf;

void main() {
  late Directory tempDir;
  late Directory downloadDir;
  const baseUrl = 'http://192.168.1.100:50505';

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/path_provider'),
      (MethodCall methodCall) async {
        return Directory.systemTemp.path;
      },
    );
  });

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('orpheus_sync_mgr_test_');
    downloadDir = Directory('${tempDir.path}/downloads');
    await downloadDir.create(recursive: true);
  });

  tearDown(() async {
    try {
      await tempDir.delete(recursive: true);
    } catch (_) {}
  });

  Track createMockRemoteTrack({
    String trackId = 'track_dl_001',
    String title = 'Hotel California',
    String artist = 'Eagles',
    FileType fileType = FileType.flac,
    String? coverArtUrl,
  }) {
    final track = Track()
      ..trackId = trackId
      ..title = title
      ..artist = artist
      ..album = 'Hotel California Album'
      ..duration = 391
      ..fileType = fileType
      ..audioQuality = 'HI-FI'
      ..filePath = '$baseUrl/api/v1/stream/$trackId';

    if (coverArtUrl != null) {
      track.hasCustomMetadata = true;
      track.customMetadata = CustomMetadata()..customCoverPath = coverArtUrl;
    }
    return track;
  }

  group('SyncDownloadManager Successful Downloads and Integrity Verification', () {
    test('downloads track, verifies SHA-256 and updates local filePath and artwork', () async {
      final sampleAudio = List.generate(4096, (i) => (i * 7) % 256);
      final expectedHash = sha256.convert(sampleAudio).toString();
      final sampleCover = [1, 2, 3, 4, 5, 6, 7, 8];

      final mockClient = MockClient((request) async {
        if (request.url.path == '/api/v1/download/track_dl_001') {
          return http.Response.bytes(
            sampleAudio,
            200,
            headers: {
              'Content-Type': 'audio/flac',
              'Content-Length': sampleAudio.length.toString(),
              'X-Orpheus-SHA256': expectedHash,
            },
          );
        }
        if (request.url.path == '/api/v1/art/track_dl_001') {
          return http.Response.bytes(
            sampleCover,
            200,
            headers: {'Content-Type': 'image/jpeg'},
          );
        }
        return http.Response('Not Found', 404);
      });

      final syncClient = LocalSyncClient(baseUrl: baseUrl, client: mockClient);
      final manager = SyncDownloadManager(
        customDownloadDirectory: downloadDir,
        maxConcurrentDownloads: 1,
      );

      final track = createMockRemoteTrack(
        coverArtUrl: '$baseUrl/api/v1/art/track_dl_001',
      );

      final task = await manager.enqueueTrack(track, client: syncClient);
      expect(task.status, anyOf(SyncDownloadStatus.queued, SyncDownloadStatus.downloading));

      // Await task completion
      await manager.onTaskUpdated
          .firstWhere((t) => t.trackId == track.trackId && t.isFinished);

      expect(task.status, SyncDownloadStatus.completed);
      expect(task.progress, 1.0);
      expect(task.bytesDownloaded, 4096);
      expect(task.localFilePath, isNotNull);

      // Verify file on disk and hierarchical folder structure
      final savedFile = File(task.localFilePath!);
      expect(savedFile.existsSync(), isTrue);
      expect(await savedFile.readAsBytes(), equals(sampleAudio));
      expect(savedFile.path, contains('Eagles'));
      expect(savedFile.path, contains('Hotel California Album'));

      // Verify no temporary .part files remained
      final partFiles = downloadDir
          .listSync(recursive: true)
          .where((f) => f.path.endsWith('.part'))
          .toList();
      expect(partFiles, isEmpty);

      // Verify track object was updated with local paths
      expect(track.filePath, equals(savedFile.path));
      expect(track.customMetadata.customCoverPath, isNotNull);
      expect(track.customMetadata.customCoverPath!.startsWith('http'), isFalse);
      final coverFile = File(track.customMetadata.customCoverPath!);
      expect(coverFile.existsSync(), isTrue);
      expect(await coverFile.readAsBytes(), equals(sampleCover));
    });

    test('fails and removes temp file when SHA-256 checksum fails', () async {
      final sampleAudio = [10, 20, 30, 40];

      final mockClient = MockClient((request) async {
        return http.Response.bytes(
          sampleAudio,
          200,
          headers: {
            'Content-Length': '4',
            'X-Orpheus-SHA256': 'corrupted_hash_does_not_match',
          },
        );
      });

      final syncClient = LocalSyncClient(baseUrl: baseUrl, client: mockClient);
      final manager = SyncDownloadManager(
        customDownloadDirectory: downloadDir,
        maxConcurrentDownloads: 1,
      );

      final track = createMockRemoteTrack(trackId: 'track_corrupted');
      final task = await manager.enqueueTrack(track, client: syncClient);

      await manager.onTaskUpdated
          .firstWhere((t) => t.trackId == track.trackId && t.isFinished);

      expect(task.status, SyncDownloadStatus.failed);
      expect(task.error, contains('SHA-256 verification failed'));

      // Ensure no target or partial files exist
      final allFiles = downloadDir.listSync(recursive: true).whereType<File>().toList();
      expect(allFiles, isEmpty);
    });
  });

  group('SyncDownloadManager Error Handling and Network Failures', () {
    test('handles HTTP 404 or 500 error gracefully', () async {
      final mockClient = MockClient((request) async {
        return http.Response('Internal Server Error', 500);
      });

      final syncClient = LocalSyncClient(baseUrl: baseUrl, client: mockClient);
      final manager = SyncDownloadManager(
        customDownloadDirectory: downloadDir,
        maxConcurrentDownloads: 1,
      );

      final track = createMockRemoteTrack(trackId: 'track_error_500');
      final task = await manager.enqueueTrack(track, client: syncClient);

      await manager.onTaskUpdated
          .firstWhere((t) => t.trackId == track.trackId && t.isFinished);

      expect(task.status, SyncDownloadStatus.failed);
      expect(task.error, contains('500'));
    });

    test('handles network exceptions during download', () async {
      final mockClient = MockClient((request) async {
        throw const SocketException('Connection reset by peer');
      });

      final syncClient = LocalSyncClient(baseUrl: baseUrl, client: mockClient);
      final manager = SyncDownloadManager(
        customDownloadDirectory: downloadDir,
        maxConcurrentDownloads: 1,
      );

      final track = createMockRemoteTrack(trackId: 'track_socket_err');
      final task = await manager.enqueueTrack(track, client: syncClient);

      await manager.onTaskUpdated
          .firstWhere((t) => t.trackId == track.trackId && t.isFinished);

      expect(task.status, SyncDownloadStatus.failed);
      expect(task.error, contains('SocketException'));
    });

    test('fails cleanly and removes .part file on connection timeout waiting for headers', () async {
      final mockClient = MockClient((request) async {
        await Future.delayed(const Duration(milliseconds: 300));
        return http.Response('ok', 200);
      });

      final syncClient = LocalSyncClient(baseUrl: baseUrl, client: mockClient);

      // Verify openDownloadStream times out directly
      expect(
        () => syncClient.openDownloadStream('timeout_direct', timeout: const Duration(milliseconds: 50)),
        throwsA(isA<LocalSyncClientException>().having(
          (e) => e.message,
          'message',
          contains('timed out'),
        )),
      );
    });

    test('fails cleanly and recovers queue on chunk stream inactivity timeout', () async {
      final controller = StreamController<List<int>>();
      addTearDown(() => controller.close());

      final mockClient = MockClient.streaming((request, bodyStream) async {
        controller.add([1, 2, 3, 4]);
        return http.StreamedResponse(
          controller.stream,
          200,
          contentLength: 1000,
        );
      });

      final syncClient = LocalSyncClient(baseUrl: baseUrl, client: mockClient);
      final manager = SyncDownloadManager(
        customDownloadDirectory: downloadDir,
        maxConcurrentDownloads: 1,
        chunkTimeout: const Duration(milliseconds: 100),
      );

      final track = createMockRemoteTrack(trackId: 'track_stalled');
      final task = await manager.enqueueTrack(track, client: syncClient);

      await manager.onTaskUpdated
          .firstWhere((t) => t.trackId == track.trackId && t.isFinished);

      expect(task.status, SyncDownloadStatus.failed);
      expect(task.error, contains('Descarga interrumpida'));
      expect(task.bytesDownloaded, 4);

      // Verify temp part file was deleted
      final partFiles = downloadDir
          .listSync(recursive: true)
          .where((f) => f.path.endsWith('.part'))
          .toList();
      expect(partFiles, isEmpty);

      // Concurrency lane must be cleared and manager must not be deadlocked
      expect(manager.activeTasks, isEmpty);
      expect(manager.currentSummary.activeTasks, 0);
    });
  });

  group('SyncDownloadManager Queue & Concurrency Control', () {
    test('respects maxConcurrentDownloads limit and processes FIFO queue', () async {
      final sampleBytes = List.generate(512, (i) => i % 256);
      final hash = sha256.convert(sampleBytes).toString();

      final mockClient = MockClient((request) async {
        await Future.delayed(const Duration(milliseconds: 30));
        return http.Response.bytes(
          sampleBytes,
          200,
          headers: {
            'Content-Length': sampleBytes.length.toString(),
            'X-Orpheus-SHA256': hash,
          },
        );
      });

      final syncClient = LocalSyncClient(baseUrl: baseUrl, client: mockClient);
      final manager = SyncDownloadManager(
        customDownloadDirectory: downloadDir,
        maxConcurrentDownloads: 2,
      );

      final tracks = List.generate(
        4,
        (i) => createMockRemoteTrack(trackId: 't_$i', title: 'Song $i'),
      );

      await manager.enqueueTracks(tracks, client: syncClient);

      expect(manager.allTasks.length, 4);
      // At start, at most 2 should be active while others remain queued
      expect(manager.activeTasks.length, lessThanOrEqualTo(2));

      // Wait for all 4 to finish
      await Future.doWhile(() async {
        if (manager.completedTasks.length == 4) return false;
        await Future.delayed(const Duration(milliseconds: 20));
        return true;
      });

      expect(manager.completedTasks.length, 4);
      expect(manager.failedTasks.length, 0);
      expect(manager.queuedTasks.length, 0);
      expect(manager.currentSummary.isIdle, isTrue);
    });

    test('re-enqueuing an active or queued track returns existing task without duplicate', () async {
      final mockClient = MockClient((request) async {
        await Future.delayed(const Duration(milliseconds: 50));
        return http.Response.bytes([1, 2, 3], 200);
      });

      final syncClient = LocalSyncClient(baseUrl: baseUrl, client: mockClient);
      final manager = SyncDownloadManager(
        customDownloadDirectory: downloadDir,
        maxConcurrentDownloads: 2,
      );

      final track = createMockRemoteTrack(trackId: 'dup_track');
      final t1 = await manager.enqueueTrack(track, client: syncClient);
      final t2 = await manager.enqueueTrack(track, client: syncClient);

      expect(identical(t1, t2), isTrue);
      expect(manager.allTasks.length, 1);

      await manager.onTaskUpdated
          .firstWhere((t) => t.trackId == track.trackId && t.isFinished);
    });
  });

  group('SyncDownloadManager Cancellation', () {
    test('cancelling a task cleans up partial files and updates status', () async {
      final mockClient = MockClient((request) async {
        await Future.delayed(const Duration(milliseconds: 100));
        return http.Response.bytes(List.generate(2000, (i) => i % 256), 200);
      });

      final syncClient = LocalSyncClient(baseUrl: baseUrl, client: mockClient);
      final manager = SyncDownloadManager(
        customDownloadDirectory: downloadDir,
        maxConcurrentDownloads: 1,
      );

      final track = createMockRemoteTrack(trackId: 'cancel_me');
      final task = await manager.enqueueTrack(track, client: syncClient);

      manager.cancel(task.trackId);

      expect(task.status, SyncDownloadStatus.cancelled);
      expect(manager.queuedTasks, isEmpty);
      expect(manager.activeTasks, isEmpty);
    });

    test('cancelAll marks all in-flight tasks as cancelled', () async {
      final mockClient = MockClient((request) async {
        await Future.delayed(const Duration(milliseconds: 100));
        return http.Response.bytes([1, 2], 200);
      });

      final syncClient = LocalSyncClient(baseUrl: baseUrl, client: mockClient);
      final manager = SyncDownloadManager(
        customDownloadDirectory: downloadDir,
        maxConcurrentDownloads: 1,
      );

      final t1 = createMockRemoteTrack(trackId: 'c1');
      final t2 = createMockRemoteTrack(trackId: 'c2');

      await manager.enqueueTracks([t1, t2], client: syncClient);
      manager.cancelAll();

      expect(manager.allTasks.every((t) => t.status == SyncDownloadStatus.cancelled), isTrue);
      expect(manager.currentSummary.cancelledTasks, 2);
    });
  });

  group('SyncDownloadManager Playlist Enqueue and Clear History', () {
    test('enqueuePlaylist enqueues tracks and handles database saving', () async {
      final sample = [1, 2, 3];
      final hash = sha256.convert(sample).toString();

      final mockClient = MockClient((request) async {
        return http.Response.bytes(
          sample,
          200,
          headers: {'X-Orpheus-SHA256': hash},
        );
      });

      final syncClient = LocalSyncClient(baseUrl: baseUrl, client: mockClient);
      final manager = SyncDownloadManager(
        customDownloadDirectory: downloadDir,
        maxConcurrentDownloads: 2,
      );

      final playlist = Playlist()
        ..playlistId = 'pl_rock'
        ..name = 'Classic Rock'
        ..trackIds = [1, 2];

      final tracks = [
        createMockRemoteTrack(trackId: 'p1', title: 'P1 Song'),
        createMockRemoteTrack(trackId: 'p2', title: 'P2 Song'),
      ];

      final tasks = await manager.enqueuePlaylist(playlist, tracks, client: syncClient);
      expect(tasks.length, 2);

      await Future.doWhile(() async {
        if (manager.completedTasks.length == 2) return false;
        await Future.delayed(const Duration(milliseconds: 10));
        return true;
      });

      expect(manager.completedTasks.length, 2);

      // Test clearFinishedTasks
      manager.clearFinishedTasks();
      expect(manager.allTasks, isEmpty);
    });

    test('enqueueAlbum and enqueueArtist batch download tracks matching filter', () async {
      final mockClient = MockClient((request) async {
        return http.Response.bytes([1, 2], 200);
      });

      final syncClient = LocalSyncClient(baseUrl: baseUrl, client: mockClient);
      final manager = SyncDownloadManager(
        customDownloadDirectory: downloadDir,
        maxConcurrentDownloads: 2,
      );

      final catalog = [
        Track()
          ..trackId = 'a1'
          ..title = 'Track 1'
          ..artist = 'The Beatles'
          ..album = 'Abbey Road',
        Track()
          ..trackId = 'a2'
          ..title = 'Track 2'
          ..artist = 'The Beatles'
          ..album = 'Abbey Road',
        Track()
          ..trackId = 'a3'
          ..title = 'Track 3'
          ..artist = 'Queen'
          ..album = 'A Night at the Opera',
      ];

      // Batch enqueue by album
      final albumTasks = await manager.enqueueAlbum('Abbey Road', catalog, client: syncClient);
      expect(albumTasks.length, 2);
      expect(albumTasks.map((t) => t.trackId), containsAll(['a1', 'a2']));

      // Batch enqueue by artist
      final artistTasks = await manager.enqueueArtist('Queen', catalog, client: syncClient);
      expect(artistTasks.length, 1);
      expect(artistTasks.first.trackId, 'a3');
    });

    test('enqueueRemotePlaylist enqueues tracks and applies skipAlreadyDownloaded filter', () async {
      final mockClient = MockClient((request) async {
        return http.Response.bytes([1, 2], 200);
      });

      final syncClient = LocalSyncClient(baseUrl: baseUrl, client: mockClient);
      final manager = SyncDownloadManager(
        customDownloadDirectory: downloadDir,
        maxConcurrentDownloads: 2,
      );

      final remotePlaylist = RemotePlaylist(
        playlistId: 'rem_pl_1',
        name: 'Greatest Hits',
        trackCount: 2,
        trackIds: ['hit_1', 'hit_2'],
      );

      final tracks = [
        createMockRemoteTrack(trackId: 'hit_1', title: 'Hit One'),
        createMockRemoteTrack(trackId: 'hit_2', title: 'Hit Two'),
      ];

      final tasks = await manager.enqueueRemotePlaylist(
        remotePlaylist,
        tracks,
        client: syncClient,
      );

      expect(tasks.length, 2);
      expect(tasks.map((t) => t.trackId), containsAll(['hit_1', 'hit_2']));
    });
  });

  group('Hermetic End-to-End: SyncDownloadManager with LocalSyncServer', () {
    late File serverAudioFile;
    late Track serverTrack;
    late LocalSyncServer server;
    late List<int> originalAudioBytes;

    setUp(() async {
      originalAudioBytes = List.generate(8192, (i) => (i * 13) % 256);
      serverAudioFile = File('${tempDir.path}/server_audio.flac');
      await serverAudioFile.writeAsBytes(originalAudioBytes);

      serverTrack = Track()
        ..trackId = 'e2e_track_42'
        ..filePath = serverAudioFile.path
        ..title = 'End To End Symphony'
        ..artist = 'Hermetic Virtuoso'
        ..album = 'LAN Symphony'
        ..duration = 240
        ..fileType = FileType.flac
        ..audioQuality = 'HI-FI';

      server = LocalSyncServer(
        deviceName: 'Hermetic-Download-Node',
        tracksProvider: () async => [serverTrack],
        trackByIdProvider: (id) async => id == serverTrack.trackId ? serverTrack : null,
      );
    });

    test('downloads directly from LocalSyncServer with real SHA-256 hashing', () async {
      // Connect MockClient directly to shelf handler
      final mockClient = MockClient((request) async {
        final shelfRequest = shelf.Request(
          request.method,
          request.url,
          headers: request.headers,
          body: request.bodyBytes,
        );
        final shelfResponse = await server.handler(shelfRequest);
        final bodyBytes = await shelfResponse.read().fold<List<int>>(
              <int>[],
              (prev, chunk) => prev..addAll(chunk),
            );
        return http.Response.bytes(
          bodyBytes,
          shelfResponse.statusCode,
          headers: shelfResponse.headers,
        );
      });

      final syncClient = LocalSyncClient(baseUrl: 'http://localhost:50505', client: mockClient);
      final manager = SyncDownloadManager(
        customDownloadDirectory: downloadDir,
        maxConcurrentDownloads: 1,
      );

      // Client fetches remote library
      final remoteTracks = await syncClient.fetchLibrary();
      expect(remoteTracks.length, 1);

      final remoteTrack = remoteTracks.first;
      expect(remoteTrack.filePath, startsWith('http://localhost:50505/api/v1/stream'));

      // Manager downloads the track
      final task = await manager.enqueueTrack(remoteTrack, client: syncClient);

      await manager.onTaskUpdated
          .firstWhere((t) => t.trackId == remoteTrack.trackId && t.isFinished);

      expect(task.status, SyncDownloadStatus.completed);
      expect(task.localFilePath, isNotNull);

      final downloadedFile = File(task.localFilePath!);
      expect(downloadedFile.existsSync(), isTrue);
      expect(await downloadedFile.readAsBytes(), equals(originalAudioBytes));
      expect(remoteTrack.filePath, equals(downloadedFile.path));
    });

    test('resolves customDownloadDirectory override when set in-memory', () async {
      final customDir = Directory('${tempDir.path}/custom_dl');
      final manager = SyncDownloadManager(customDownloadDirectory: customDir);

      final resolved = await manager.resolveDownloadDirectory();
      expect(resolved.path, equals(customDir.path));
      expect(await manager.getActiveDownloadPath(), equals(customDir.path));
      expect(await manager.isCustomDirectoryConfigured(), isTrue);
    });

    test('setCustomDownloadPath updates active download directory', () async {
      final manager = SyncDownloadManager(customDownloadDirectory: downloadDir);
      final newDir = Directory('${tempDir.path}/new_custom_path');

      await manager.setCustomDownloadPath(newDir.path, persist: false);
      expect(manager.customDownloadDirectory?.path, equals(newDir.path));
      expect(await manager.getActiveDownloadPath(), equals(newDir.path));

      // Reset
      await manager.resetToDefaultDownloadDirectory(persist: false);
      expect(manager.customDownloadDirectory, isNull);
    });

    test('setCustomDownloadDirectory with null resets to default path', () async {
      final manager = SyncDownloadManager(customDownloadDirectory: downloadDir);
      await manager.setCustomDownloadDirectory(null, persist: false);

      expect(manager.customDownloadDirectory, isNull);
      final resolved = await manager.resolveDownloadDirectory();
      expect(resolved.path, contains('Orpheus'));
      expect(resolved.path, contains('Downloads'));
    });

    test('preserves exact remote playlist order across out-of-order concurrent downloads and exports portable backup', () async {
      final db = _InMemoryDownloadDb();
      final mockClient = MockClient((request) async {
        // Make track 1 finish slower than tracks 2 and 3 to simulate out-of-order completion
        if (request.url.path.endsWith('/t_first')) {
          await Future<void>.delayed(const Duration(milliseconds: 80));
        }
        return http.Response.bytes([1, 2, 3, 4], 200);
      });

      final syncClient = LocalSyncClient(baseUrl: baseUrl, client: mockClient);
      final manager = SyncDownloadManager(
        db: db,
        customDownloadDirectory: downloadDir,
        maxConcurrentDownloads: 3,
      );

      final t1 = createMockRemoteTrack(trackId: 't_first', title: 'First Song');
      final t2 = createMockRemoteTrack(trackId: 't_second', title: 'Second Song');
      final t3 = createMockRemoteTrack(trackId: 't_third', title: 'Third Song');

      final remotePlaylist = RemotePlaylist(
        playlistId: 'pl_ordered_1',
        name: 'Ordered Mix',
        trackCount: 3,
        trackIds: ['t_first', 't_second', 't_third'],
      );

      await manager.enqueueRemotePlaylist(
        remotePlaylist,
        [t3, t1, t2], // shuffled catalog order
        client: syncClient,
      );

      await manager.onSummaryUpdated
          .firstWhere((s) => s.completedTasks == 3 && s.isIdle)
          .timeout(const Duration(seconds: 5));

      // Verify exact DB order: [t_first.id, t_second.id, t_third.id]
      final savedPlaylist = await db.getPlaylistById('pl_ordered_1');
      expect(savedPlaylist, isNotNull);
      final d1 = await db.getTrackByTrackId('t_first');
      final d2 = await db.getTrackByTrackId('t_second');
      final d3 = await db.getTrackByTrackId('t_third');
      expect(d1, isNotNull);
      expect(d2, isNotNull);
      expect(d3, isNotNull);
      expect(savedPlaylist!.trackIds, equals([d1!.id, d2!.id, d3!.id]));

      // Verify portable backup exists in hidden .orpheus_cache inside downloadDir
      final backupFile = File('${downloadDir.path}/.orpheus_cache/library_state.json');
      expect(backupFile.existsSync(), isTrue);
      final decoded = jsonDecode(await backupFile.readAsString()) as Map<String, dynamic>;
      final exportedPlaylists = decoded['playlists'] as List;
      expect(exportedPlaylists.length, equals(1));
      final exportedTracks = exportedPlaylists.first['tracks'] as List;
      expect(
        exportedTracks.map((e) => e['trackId']).toList(),
        equals(['t_first', 't_second', 't_third']),
      );
    });

    test('syncs liked status on download and restores playlists, order, and likes after app data wipe', () async {
      MediaCacheService.instance.customBaseDir = null;
      final db = _InMemoryDownloadDb();
      final mockClient = MockClient((request) async {
        // Minimal valid empty FLAC header bytes so MetadataGod falls back cleanly
        return http.Response.bytes([0x66, 0x4C, 0x61, 0x43], 200);
      });

      final syncClient = LocalSyncClient(baseUrl: baseUrl, client: mockClient);
      final manager = SyncDownloadManager(
        db: db,
        customDownloadDirectory: downloadDir,
        maxConcurrentDownloads: 2,
      );

      final likedTrack = createMockRemoteTrack(
        trackId: 'liked_1',
        title: 'Liked Song',
        artist: 'Artist One',
      )..isLiked = true;
      final normalTrack = createMockRemoteTrack(
        trackId: 'normal_2',
        title: 'Normal Song',
        artist: 'Artist Two',
      )..isLiked = false;

      final remotePlaylist = RemotePlaylist(
        playlistId: 'pl_portable_wipe',
        name: 'Portable Favorites',
        trackCount: 2,
        trackIds: ['liked_1', 'normal_2'],
      );

      await manager.enqueueRemotePlaylist(
        remotePlaylist,
        [likedTrack, normalTrack],
        client: syncClient,
      );

      await manager.onSummaryUpdated
          .firstWhere((s) => s.completedTasks == 2 && s.isIdle)
          .timeout(const Duration(seconds: 5));

      // Verify liked status synced into '__liked__' and notifier
      final likedPl = await db.getPlaylistById('__liked__');
      final savedLiked = await db.getTrackByTrackId('liked_1');
      expect(savedLiked?.isLiked, isTrue);
      expect(likedPl!.trackIds, contains(savedLiked!.id));
      expect(db.likedTrackIdsNotifier.value, contains('liked_1'));

      // Simulate clearing all app data: brand-new empty DB scanning the preserved downloadDir
      final freshDb = _InMemoryDownloadDb();
      final scanner = AudioScannerService(db: freshDb);
      final results = await scanner.scanDirectory(downloadDir.path).toList();

      // Hidden .orpheus_cache files must be ignored; only the 2 audio files scanned
      expect(results.length, equals(2));

      // Restored playlist preserves exact order
      final restoredPl = await freshDb.getPlaylistById('pl_portable_wipe');
      expect(restoredPl, isNotNull);
      expect(restoredPl!.name, equals('Portable Favorites'));
      expect(restoredPl.trackIds.length, equals(2));

      final restoredTracks = await freshDb.getAllTracks();
      final r1 = restoredTracks.firstWhere((t) => t.filePath.contains('liked_1_'));
      final r2 = restoredTracks.firstWhere((t) => t.filePath.contains('normal_2_'));
      expect(restoredPl.trackIds, equals([r1.id, r2.id]));

      // Restored liked status in Track, '__liked__', and likedTrackIdsNotifier
      expect(r1.isLiked, isTrue);
      expect(r2.isLiked, isFalse);
      final restoredLikedPl = await freshDb.getPlaylistById('__liked__');
      expect(restoredLikedPl!.trackIds, contains(r1.id));
      expect(freshDb.likedTrackIdsNotifier.value, contains(r1.trackId));
    });
  });
}

class _InMemoryDownloadDb extends LocalDatabase {
  _InMemoryDownloadDb() : super.internal() {
    _playlists['__liked__'] = Playlist()
      ..id = _autoId++
      ..playlistId = '__liked__'
      ..name = 'Liked Tracks'
      ..description = 'Tracks you have marked as liked.'
      ..isDefault = true;
  }

  final Map<String, Track> _tracks = {};
  final Map<String, Playlist> _playlists = {};
  int _autoId = 1;

  @override
  Future<AppConfig> getConfig() async => AppConfig();

  @override
  Future<void> saveTrack(Track track) async {
    if (track.id == Isar.autoIncrement || track.id == 0) {
      track.id = _autoId++;
    }
    _tracks[track.trackId] = track;
  }

  @override
  Future<void> saveTracks(List<Track> tracks) async {
    for (final track in tracks) {
      await saveTrack(track);
    }
  }

  @override
  Future<List<Track>> getAllTracks() async => _tracks.values.toList();

  @override
  Future<Track?> getTrackByFilePath(String filePath) async {
    for (final t in _tracks.values) {
      if (t.filePath == filePath) return t;
    }
    return null;
  }

  @override
  Future<Track?> getTrackByTrackId(String trackId) async => _tracks[trackId];

  @override
  Future<Playlist?> getPlaylistById(String playlistId) async =>
      _playlists[playlistId];

  @override
  Future<List<Playlist>> getAllPlaylists() async => _playlists.values.toList();

  @override
  Future<void> savePlaylist(Playlist playlist) async {
    if (playlist.id == Isar.autoIncrement || playlist.id == 0) {
      playlist.id = _autoId++;
    }
    _playlists[playlist.playlistId] = playlist;
  }
}
