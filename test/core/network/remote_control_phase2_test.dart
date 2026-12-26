import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:orpheus/core/models/custom_metadata.dart';
import 'package:orpheus/core/models/track.dart';
import 'package:orpheus/core/network/local_sync_client.dart';
import 'package:orpheus/core/network/local_sync_server.dart';
import 'package:orpheus/core/network/orpheus_beacon_service.dart';
import 'package:orpheus/core/network/remote_control_models.dart';
import 'package:orpheus/core/network/remote_control_session_manager.dart';
import 'package:orpheus/core/network/remote_host_controller.dart';
import 'package:orpheus/core/services/audio_player_service.dart';
import 'package:orpheus/core/utils/platform_capabilities.dart';

class _FakePlayerAdapter implements RemotePlayerAdapter {
  @override
  bool isPlaying = false;
  @override
  Duration position = const Duration(seconds: 10);
  @override
  Duration duration = const Duration(seconds: 210);
  @override
  double volume = 0.8;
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

  int playCalls = 0;
  int pauseCalls = 0;
  int nextCalls = 0;
  int previousCalls = 0;

  @override
  Future<void> play() async {
    playCalls++;
    isPlaying = true;
  }

  @override
  Future<void> pause() async {
    pauseCalls++;
    isPlaying = false;
  }

  @override
  Future<void> next() async {
    nextCalls++;
  }

  @override
  Future<void> previous() async {
    previousCalls++;
  }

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
  Future<void> seek(Duration pos) async {
    position = pos;
  }

  @override
  Future<void> setVolume(double vol) async {
    volume = vol.clamp(0.0, 1.0);
  }

  @override
  Future<void> playUserQueueItem(int index) async {}

  @override
  Future<void> playContextQueueItem(int relativeIndex) async {}
}

final Uint8List _kSampleArt = Uint8List.fromList([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A]);

Track _makeTrack({String id = 'trk-1', String title = 'Track One', String? coverPath}) {
  final t = Track()
    ..trackId = id
    ..filePath = '/music/$id.flac'
    ..title = title
    ..artist = 'Artist One'
    ..album = 'Album One'
    ..duration = 210
    ..customMetadata = (CustomMetadata()..customCoverPath = coverPath);
  return t;
}

void main() {
  tearDown(() {
    PlatformCapabilities.setOperatingSystemOverride(null);
  });

  group('DiscoveredNode extended beacon payload', () {
    test('parses can_be_controlled and is_playing with safe defaults for legacy packets', () {
      final legacyBytes = utf8.encode(jsonEncode({
        'service': OrpheusBeaconService.kServiceName,
        'version': '1.0.0',
        'device_id': 'node-legacy',
        'device_name': 'Old Node',
        'platform': 'macos',
        'port': 50505,
      }));
      final legacyNode = DiscoveredNode.parse(
        rawBytes: legacyBytes,
        senderAddress: InternetAddress('192.168.1.10'),
      );
      expect(legacyNode, isNotNull);
      expect(legacyNode!.canBeControlled, isFalse);
      expect(legacyNode.isPlaying, isFalse);

      final extendedBytes = utf8.encode(jsonEncode({
        'service': OrpheusBeaconService.kServiceName,
        'version': '1.0.0',
        'device_id': 'node-new',
        'device_name': 'Desktop Studio',
        'platform': 'windows',
        'port': 50505,
        'can_be_controlled': true,
        'is_playing': true,
      }));
      final extendedNode = DiscoveredNode.parse(
        rawBytes: extendedBytes,
        senderAddress: InternetAddress('192.168.1.11'),
      );
      expect(extendedNode, isNotNull);
      expect(extendedNode!.canBeControlled, isTrue);
      expect(extendedNode.isPlaying, isTrue);
      expect(extendedNode.toJson()['can_be_controlled'], isTrue);
      expect(extendedNode.toJson()['is_playing'], isTrue);

      final copied = extendedNode.copyWith(isPlaying: false);
      expect(copied.canBeControlled, isTrue);
      expect(copied.isPlaying, isFalse);
    });
  });

  group('LocalSyncServer & LocalSyncClient remote control HTTP flow', () {
    late _FakePlayerAdapter player;
    late RemoteHostController hostController;
    late LocalSyncServer server;
    late LocalSyncClient client;
    late DiscoveredNode hostNode;
    Uint8List? currentCoverBytes;

    setUp(() async {
      PlatformCapabilities.setOperatingSystemOverride('macos');
      player = _FakePlayerAdapter()..currentTrack = _makeTrack(coverPath: '/tmp/cover.png');
      currentCoverBytes = _kSampleArt;

      hostController = RemoteHostController(
        playerAdapter: player,
        coverArtReader: (_) async => currentCoverBytes == null
            ? null
            : (bytes: currentCoverBytes!, mimeType: 'image/png'),
      );

      server = LocalSyncServer(
        remoteHostController: hostController,
        deviceName: 'Mac Studio',
        deviceId: 'mac-host-1',
      );
      await server.start(port: 0, bindAddress: InternetAddress.loopbackIPv4);

      hostNode = DiscoveredNode(
        deviceId: 'mac-host-1',
        deviceName: 'Mac Studio',
        platform: 'macos',
        port: server.port,
        address: InternetAddress.loopbackIPv4,
        version: '1.0.0',
        lastSeen: DateTime.now(),
        canBeControlled: true,
      );
      client = LocalSyncClient(baseUrl: hostNode.baseUrl);
    });

    tearDown(() async {
      client.close();
      await server.stop();
      hostController.dispose();
    });

    test('returns 403 on non-desktop host', () async {
      PlatformCapabilities.setOperatingSystemOverride('android');

      await expectLater(
        () => client.requestRemotePairing(
          hostNode,
          controllerDeviceId: 'mob-1',
          controllerDeviceName: 'Pixel',
          controllerPlatform: 'android',
        ),
        throwsA(
          isA<LocalSyncClientException>().having((e) => e.statusCode, 'statusCode', 403),
        ),
      );
    });

    test('returns 401 when session token is missing or invalid', () async {
      await expectLater(
        () => client.fetchRemotePlaybackState(hostNode, 'invalid-token'),
        throwsA(
          isA<LocalSyncClientException>().having((e) => e.statusCode, 'statusCode', 401),
        ),
      );

      await expectLater(
        () => client.sendRemoteCommand(hostNode, 'invalid-token', const RemoteCommand.play()),
        throwsA(
          isA<LocalSyncClientException>().having((e) => e.statusCode, 'statusCode', 401),
        ),
      );

      await expectLater(
        () => client.fetchRemoteCoverArtBytes(hostNode, 'invalid-token'),
        throwsA(
          isA<LocalSyncClientException>().having((e) => e.statusCode, 'statusCode', 401),
        ),
      );
    });

    test('handles pairing rejection cleanly', () async {
      final initial = await client.requestRemotePairing(
        hostNode,
        controllerDeviceId: 'mob-2',
        controllerDeviceName: 'iPhone',
        controllerPlatform: 'ios',
      );
      expect(initial.status, RemotePairStatus.pending);
      expect(initial.requestId, isNotNull);

      final rejected = hostController.rejectPairing(initial.requestId!);
      expect(rejected, isTrue);

      final polled = await client.getRemotePairingStatus(hostNode, initial.requestId!);
      expect(polled.status, RemotePairStatus.rejected);
      expect(polled.sessionToken, isNull);
    });

    test('full pairing approval, commands (play/pause/seek/setVolume), cover art, and disconnect', () async {
      final initial = await client.requestRemotePairing(
        hostNode,
        controllerDeviceId: 'mob-1',
        controllerDeviceName: 'Pixel 9',
        controllerPlatform: 'android',
      );
      expect(initial.status, RemotePairStatus.pending);
      final reqId = initial.requestId!;
      expect(hostController.pendingRequest?.requestId, reqId);

      final approvedToken = hostController.approvePairing(reqId);
      expect(approvedToken, isNotNull);

      final status = await client.getRemotePairingStatus(hostNode, reqId);
      expect(status.status, RemotePairStatus.approved);
      final token = status.sessionToken!;

      // Fetch initial state
      final s1 = await client.fetchRemotePlaybackState(hostNode, token);
      expect(s1.isPlaying, isFalse);
      expect(s1.currentTrack?.title, 'Track One');

      // Execute play, seek, setVolume, pause
      final sPlay = await client.sendRemoteCommand(hostNode, token, const RemoteCommand.play());
      expect(sPlay.isPlaying, isTrue);
      expect(player.playCalls, 1);

      final sSeek = await client.sendRemoteCommand(hostNode, token, RemoteCommand.seek(45000));
      expect(sSeek.positionMs, 45000);

      final sVol = await client.sendRemoteCommand(hostNode, token, RemoteCommand.setVolume(0.35));
      expect(sVol.volume, closeTo(0.35, 0.001));

      final sPause = await client.sendRemoteCommand(hostNode, token, const RemoteCommand.pause());
      expect(sPause.isPlaying, isFalse);
      expect(player.pauseCalls, 1);

      // Fetch cover art bytes into memory, then verify 204/null when absent
      final artBytes = await client.fetchRemoteCoverArtBytes(hostNode, token);
      expect(artBytes, equals(_kSampleArt));

      currentCoverBytes = null;
      final noArt = await client.fetchRemoteCoverArtBytes(hostNode, token);
      expect(noArt, isNull);

      // Disconnect invalidates token
      await client.disconnectRemoteSession(hostNode, token);
      await expectLater(
        () => client.fetchRemotePlaybackState(hostNode, token),
        throwsA(
          isA<LocalSyncClientException>().having((e) => e.statusCode, 'statusCode', 401),
        ),
      );
    });
  });
}
