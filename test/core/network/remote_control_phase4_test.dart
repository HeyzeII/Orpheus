import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:orpheus/core/models/custom_metadata.dart';
import 'package:orpheus/core/models/track.dart';
import 'package:orpheus/core/network/ephemeral_remote_art_store.dart';
import 'package:orpheus/core/network/local_sync_client.dart';
import 'package:orpheus/core/network/local_sync_server.dart';
import 'package:orpheus/core/network/orpheus_beacon_service.dart';
import 'package:orpheus/core/network/remote_control_models.dart';
import 'package:orpheus/core/network/remote_control_session_manager.dart';
import 'package:orpheus/core/network/remote_host_controller.dart';
import 'package:orpheus/core/services/audio_player_service.dart';
import 'package:orpheus/core/utils/platform_capabilities.dart';

class _LifecyclePlayerAdapter implements RemotePlayerAdapter {
  @override
  bool isPlaying = true;
  @override
  Duration position = const Duration(seconds: 5);
  @override
  Duration duration = const Duration(seconds: 180);
  @override
  double volume = 0.75;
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

  final List<Track> playlist;
  int _idx = 0;

  _LifecyclePlayerAdapter(this.playlist) {
    if (playlist.isNotEmpty) currentTrack = playlist.first;
  }

  @override
  Future<void> play() async => isPlaying = true;

  @override
  Future<void> loadPlaylist(
    List<Track> tracks, {
    int initialIndex = 0,
    String? contextName,
    bool? shuffle,
  }) async {
    if (contextName != null) this.contextName = contextName;
    contextQueue = List<Track>.from(tracks);
    if (tracks.isNotEmpty) {
      currentTrack = tracks[initialIndex.clamp(0, tracks.length - 1)];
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

  @override
  Future<void> pause() async => isPlaying = false;

  @override
  Future<void> next() async {
    if (_idx + 1 < playlist.length) {
      _idx++;
      currentTrack = playlist[_idx];
      position = Duration.zero;
    }
  }

  @override
  Future<void> previous() async {
    if (_idx > 0) {
      _idx--;
      currentTrack = playlist[_idx];
      position = Duration.zero;
    }
  }

  @override
  Future<void> seek(Duration pos) async => position = pos;

  @override
  Future<void> setVolume(double vol) async => volume = vol.clamp(0.0, 1.0);

  @override
  Future<void> playUserQueueItem(int index) async {}

  @override
  Future<void> playContextQueueItem(int relativeIndex) async {}
}

final Uint8List _kArtTrack1 = Uint8List.fromList([0x89, 0x50, 0x4E, 0x47, 0x01]);
final Uint8List _kArtTrack2 = Uint8List.fromList([0x89, 0x50, 0x4E, 0x47, 0x02]);

Track _makeTrack(String id, String title, {String? coverPath}) {
  return Track()
    ..trackId = id
    ..filePath = '/music/$id.flac'
    ..title = title
    ..artist = 'Artist'
    ..album = 'Album'
    ..duration = 180
    ..customMetadata = (CustomMetadata()..customCoverPath = coverPath);
}

void main() {
  tearDown(() {
    PlatformCapabilities.setOperatingSystemOverride(null);
  });

  group('Phase 4 End-to-End Lifecycle & Edge Cases', () {
    test('track change on desktop updates EphemeralRemoteArtStore in RAM and clears when track has no art', () async {
      final track1 = _makeTrack('t1', 'Song One', coverPath: '/mem/t1.png');
      final track2 = _makeTrack('t2', 'Song Two', coverPath: '/mem/t2.png');
      final track3NoArt = _makeTrack('t3', 'Song Three', coverPath: null);

      final player = _LifecyclePlayerAdapter([track1, track2, track3NoArt]);
      final hostController = RemoteHostController(
        playerAdapter: player,
        coverArtReader: (t) async {
          if (t.trackId == 't1') return (bytes: _kArtTrack1, mimeType: 'image/png');
          if (t.trackId == 't2') return (bytes: _kArtTrack2, mimeType: 'image/png');
          return null;
        },
      );

      PlatformCapabilities.setOperatingSystemOverride('macos');
      final server = LocalSyncServer(
        remoteHostController: hostController,
        deviceName: 'Mac Host',
        deviceId: 'host-e2e',
      );
      await server.start(port: 0, bindAddress: InternetAddress.loopbackIPv4);

      final hostNode = DiscoveredNode(
        deviceId: 'host-e2e',
        deviceName: 'Mac Host',
        platform: 'macos',
        port: server.port,
        address: InternetAddress.loopbackIPv4,
        version: '1.0.0',
        lastSeen: DateTime.now(),
        canBeControlled: true,
        isPlaying: true,
      );
      final client = LocalSyncClient(baseUrl: hostNode.baseUrl);
      final artStore = EphemeralRemoteArtStore();

      final manager = RemoteControlSessionManager(
        pollInterval: const Duration(minutes: 5),
        artStore: artStore,
        requestPair: (h) async {
          PlatformCapabilities.setOperatingSystemOverride('macos');
          final req = await client.requestRemotePairing(
            h,
            controllerDeviceId: 'mob-e2e',
            controllerDeviceName: 'Android Phone',
            controllerPlatform: 'android',
          );
          hostController.approvePairing(req.requestId!);
          final res = await client.getRemotePairingStatus(h, req.requestId!);
          PlatformCapabilities.setOperatingSystemOverride('android');
          return res;
        },
        fetchSnapshot: (h, tok) async {
          PlatformCapabilities.setOperatingSystemOverride('macos');
          try {
            return await client.fetchRemotePlaybackState(h, tok);
          } finally {
            PlatformCapabilities.setOperatingSystemOverride('android');
          }
        },
        sendCommand: (h, tok, cmd) async {
          PlatformCapabilities.setOperatingSystemOverride('macos');
          try {
            await client.sendRemoteCommand(h, tok, cmd);
          } finally {
            PlatformCapabilities.setOperatingSystemOverride('android');
          }
        },
        fetchArt: (h, tok, _, __) async {
          PlatformCapabilities.setOperatingSystemOverride('macos');
          try {
            return await client.fetchRemoteCoverArtBytes(h, tok);
          } finally {
            PlatformCapabilities.setOperatingSystemOverride('android');
          }
        },
      );

      addTearDown(() async {
        manager.dispose();
        client.close();
        await server.stop();
        hostController.dispose();
      });

      PlatformCapabilities.setOperatingSystemOverride('android');
      await manager.connectToHost(hostNode);
      expect(manager.isConnected, isTrue);
      expect(artStore.bytes, equals(_kArtTrack1));

      // Advance to Track 2 -> artStore replaces Track 1 bytes with Track 2 bytes
      await manager.sendCommand(const RemoteCommand.next());
      await manager.refreshSnapshot();
      expect(manager.snapshot?.currentTrack?.id, 't2');
      expect(artStore.bytes, equals(_kArtTrack2));

      // Advance to Track 3 (no cover) -> artStore purges previous bytes cleanly
      await manager.sendCommand(const RemoteCommand.next());
      await manager.refreshSnapshot();
      expect(manager.snapshot?.currentTrack?.id, 't3');
      expect(artStore.bytes, isNull);
      expect(artStore.hasArt, isFalse);
    });

    test('desktop server shutdown triggers 15s grace window then disconnects and purges art', () async {
      final track = _makeTrack('t1', 'Song One', coverPath: '/mem/t1.png');
      final player = _LifecyclePlayerAdapter([track]);
      final hostController = RemoteHostController(
        playerAdapter: player,
        coverArtReader: (_) async => (bytes: _kArtTrack1, mimeType: 'image/png'),
      );

      PlatformCapabilities.setOperatingSystemOverride('linux');
      final server = LocalSyncServer(
        remoteHostController: hostController,
        deviceName: 'Linux Host',
        deviceId: 'host-linux',
      );
      await server.start(port: 0, bindAddress: InternetAddress.loopbackIPv4);

      final hostNode = DiscoveredNode(
        deviceId: 'host-linux',
        deviceName: 'Linux Host',
        platform: 'linux',
        port: server.port,
        address: InternetAddress.loopbackIPv4,
        version: '1.0.0',
        lastSeen: DateTime.now(),
        canBeControlled: true,
        isPlaying: true,
      );
      final client = LocalSyncClient(
        baseUrl: hostNode.baseUrl,
        timeout: const Duration(milliseconds: 500),
      );
      final artStore = EphemeralRemoteArtStore();
      var now = DateTime.utc(2026, 12, 6, 10, 0, 0);

      final manager = RemoteControlSessionManager(
        graceWindow: const Duration(seconds: 15),
        reconnectInterval: const Duration(seconds: 30),
        pollInterval: const Duration(minutes: 5),
        artStore: artStore,
        nowProvider: () => now,
        requestPair: (h) async {
          PlatformCapabilities.setOperatingSystemOverride('linux');
          final req = await client.requestRemotePairing(
            h,
            controllerDeviceId: 'mob-1',
            controllerDeviceName: 'Pixel',
            controllerPlatform: 'android',
          );
          hostController.approvePairing(req.requestId!);
          final res = await client.getRemotePairingStatus(h, req.requestId!);
          PlatformCapabilities.setOperatingSystemOverride('android');
          return res;
        },
        fetchSnapshot: (h, tok) async {
          PlatformCapabilities.setOperatingSystemOverride('linux');
          try {
            return await client.fetchRemotePlaybackState(h, tok);
          } finally {
            PlatformCapabilities.setOperatingSystemOverride('android');
          }
        },
        fetchArt: (h, tok, _, __) async {
          PlatformCapabilities.setOperatingSystemOverride('linux');
          try {
            return await client.fetchRemoteCoverArtBytes(h, tok);
          } finally {
            PlatformCapabilities.setOperatingSystemOverride('android');
          }
        },
      );

      addTearDown(() async {
        manager.dispose();
        client.close();
        await server.stop();
        hostController.dispose();
      });

      PlatformCapabilities.setOperatingSystemOverride('android');
      await manager.connectToHost(hostNode);
      expect(manager.state, RemoteSessionState.connected);
      expect(artStore.hasArt, isTrue);

      // Desktop shuts down
      await server.stop();
      await manager.refreshSnapshot();
      expect(manager.state, RemoteSessionState.reconnecting);
      expect(artStore.hasArt, isTrue);

      // Grace window expires (16s) -> clean disconnect + RAM purge
      now = now.add(const Duration(seconds: 16));
      await manager.attemptReconnectTick();
      expect(manager.state, RemoteSessionState.disconnected);
      expect(manager.sessionToken, isNull);
      expect(artStore.bytes, isNull);
    });

    test('mobile host controller refuses pairing requests', () {
      PlatformCapabilities.setOperatingSystemOverride('android');
      final controller = RemoteHostController();
      addTearDown(controller.dispose);

      expect(
        () => controller.submitPairingRequest(
          controllerDeviceId: 'mob-x',
          controllerDeviceName: 'Other Phone',
          controllerPlatform: 'ios',
        ),
        throwsStateError,
      );
    });
  });
}
