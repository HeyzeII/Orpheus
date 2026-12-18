import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:orpheus/core/models/playlist.dart';
import 'package:orpheus/core/models/track.dart';
import 'package:orpheus/core/network/local_sync_client.dart';
import 'package:orpheus/core/network/local_sync_server.dart';
import 'package:orpheus/core/network/orpheus_beacon_service.dart';
import 'package:orpheus/core/network/remote_control_models.dart';
import 'package:orpheus/core/network/remote_host_controller.dart';
import 'package:orpheus/core/services/audio_player_service.dart';
import 'package:orpheus/core/utils/platform_capabilities.dart';

class _PlaylistTestPlayerAdapter implements RemotePlayerAdapter {
  @override
  bool isPlaying = false;
  @override
  Duration position = Duration.zero;
  @override
  Duration duration = const Duration(seconds: 200);
  @override
  double volume = 1.0;
  @override
  bool shuffleEnabled = false;
  @override
  PlayerRepeatMode repeatMode = PlayerRepeatMode.off;
  @override
  String contextName = 'Biblioteca';
  @override
  Track? currentTrack;
  @override
  List<Track> userQueue = [];
  @override
  List<Track> contextQueue = [];

  @override
  Future<void> play() async => isPlaying = true;
  @override
  Future<void> pause() async => isPlaying = false;
  @override
  Future<void> next() async {}
  @override
  Future<void> previous() async {}
  @override
  Future<void> seek(Duration pos) async => position = pos;
  @override
  Future<void> setVolume(double vol) async => volume = vol;
  @override
  Future<void> playUserQueueItem(int index) async {}
  @override
  Future<void> playContextQueueItem(int relativeIndex) async {}

  @override
  Future<void> loadPlaylist(
    List<Track> tracks, {
    int initialIndex = 0,
    String? contextName,
  }) async {
    if (contextName != null) this.contextName = contextName;
    contextQueue = List<Track>.from(tracks);
    if (tracks.isNotEmpty) {
      currentTrack = tracks[initialIndex.clamp(0, tracks.length - 1)];
      isPlaying = true;
    }
  }
  @override
  bool isTrackLiked(String trackId) => false;
  @override
  Future<bool> toggleTrackLike(String trackId) async => true;
  @override
  Future<void> toggleShuffle() async => shuffleEnabled = !shuffleEnabled;
  @override
  Future<void> toggleRepeat() async {}
}

Track _makeTrack(String id, String title, String artist) {
  return Track()
    ..trackId = id
    ..filePath = '/tmp/$id.flac'
    ..title = title
    ..artist = artist
    ..album = 'Album'
    ..duration = 180;
}

Playlist _makePlaylist(String id, String name, {bool isDefault = false}) {
  return Playlist()
    ..playlistId = id
    ..name = name
    ..isDefault = isDefault;
}

void main() {
  tearDown(() {
    PlatformCapabilities.setOperatingSystemOverride(null);
  });

  group('Remote Playlist Models & Serialization', () {
    test('RemotePlaylistSummary and RemotePlaybackSnapshot.contextName roundtrip', () {
      final summary = RemotePlaylistSummary(
        playlistId: 'pl-1',
        name: 'Night Drive',
        isDefault: false,
        tracks: [
          RemoteQueueItem(id: 't1', title: 'Track 1', artist: 'Artist 1', durationMs: 120000),
          RemoteQueueItem(id: 't2', title: 'Track 2', artist: 'Artist 2', durationMs: 180000),
        ],
      );

      final parsedSummary = RemotePlaylistSummary.fromJson(summary.toJson());
      expect(parsedSummary.playlistId, 'pl-1');
      expect(parsedSummary.name, 'Night Drive');
      expect(parsedSummary.trackCount, 2);
      expect(parsedSummary.tracks.length, 2);
      expect(parsedSummary.tracks[1].title, 'Track 2');

      final snap = RemotePlaybackSnapshot(
        isPlaying: true,
        contextName: 'Night Drive',
      );
      final parsedSnap = RemotePlaybackSnapshot.fromJson(snap.toJson());
      expect(parsedSnap.contextName, 'Night Drive');
    });

    test('RemoteCommand.playPlaylist serializes and validates payload', () {
      final cmd = RemoteCommand.playPlaylist('pl-42', index: 3);
      final parsed = RemoteCommand.fromJson(cmd.toJson());
      expect(parsed.type, RemoteCommandType.playPlaylist);
      expect(parsed.playlistId, 'pl-42');
      expect(parsed.index, 3);

      expect(
        () => RemoteCommand.fromJson({'type': 'playPlaylist', 'playlistId': '   '}),
        throwsFormatException,
      );
    });
  });

  group('Remote Playlists HTTP Endpoint & Host Execution', () {
    test('GET /api/v1/remote/playlists requires valid session and playPlaylist loads queue', () async {
      PlatformCapabilities.setOperatingSystemOverride('macos');

      final tracks = [
        _makeTrack('t1', 'Intro', 'Synth'),
        _makeTrack('t2', 'Midnight', 'Synth'),
      ];
      final pl = _makePlaylist('pl-night', 'Night Mix');
      final adapter = _PlaylistTestPlayerAdapter();

      final controller = RemoteHostController(
        playerAdapter: adapter,
        playlistsProvider: () async => [(playlist: pl, tracks: tracks)],
      );

      final server = LocalSyncServer(
        tracksProvider: () async => tracks,
        playlistsProvider: () async => [pl],
        remoteHostController: controller,
      );
      await server.start(port: 0);

      final host = DiscoveredNode(
        deviceId: 'host-1',
        deviceName: 'Mac',
        platform: 'macos',
        port: server.port,
        address: InternetAddress.loopbackIPv4,
        version: '1.0.0',
        lastSeen: DateTime.now(),
      );

      final client = LocalSyncClient();

      // Unauthorized request must fail with 401
      await expectLater(
        () => client.fetchRemotePlaylists(host, 'invalid-token'),
        throwsA(
          isA<LocalSyncClientException>().having((e) => e.statusCode, 'statusCode', 401),
        ),
      );

      // Pair & approve
      final req = controller.submitPairingRequest(
        controllerDeviceId: 'mob-1',
        controllerDeviceName: 'Phone',
        controllerPlatform: 'android',
      );
      final token = controller.approvePairing(req.requestId)!;

      // Authorized fetch succeeds
      final playlists = await client.fetchRemotePlaylists(host, token);
      expect(playlists, hasLength(1));
      expect(playlists.first.playlistId, 'pl-night');
      expect(playlists.first.name, 'Night Mix');
      expect(playlists.first.tracks, hasLength(2));

      // Execute playPlaylist starting at index 1
      final updatedSnap = await client.sendRemoteCommand(
        host,
        token,
        RemoteCommand.playPlaylist('pl-night', index: 1),
      );
      expect(updatedSnap.contextName, 'Night Mix');
      expect(updatedSnap.currentTrack?.id, 't2');
      expect(adapter.currentTrack?.trackId, 't2');
      expect(adapter.contextName, 'Night Mix');

      await server.stop();
      controller.dispose();
    });
  });
}
