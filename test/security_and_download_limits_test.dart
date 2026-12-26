import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:orpheus/core/models/track.dart';
import 'package:orpheus/core/network/download_concurrency_controller.dart';
import 'package:orpheus/core/network/local_sync_client.dart';
import 'package:orpheus/core/network/local_sync_server.dart';
import 'package:orpheus/core/network/orpheus_beacon_service.dart';
import 'package:orpheus/core/network/remote_control_models.dart';
import 'package:orpheus/core/network/remote_control_session_manager.dart';
import 'package:orpheus/core/network/remote_host_controller.dart';
import 'package:orpheus/core/services/audio_player_service.dart';
import 'package:orpheus/core/utils/platform_capabilities.dart';

class _SecPlayerAdapter implements RemotePlayerAdapter {
  @override
  bool isPlaying = false;
  @override
  Duration position = Duration.zero;
  @override
  Duration duration = const Duration(seconds: 180);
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
    bool? shuffle,
  }) async {}
  @override
  bool isTrackLiked(String trackId) => false;
  @override
  Future<bool> toggleTrackLike(String trackId) async => true;
  @override
  Future<void> toggleShuffle() async => shuffleEnabled = !shuffleEnabled;
  @override
  Future<void> toggleRepeat() async {}
}

void main() {
  tearDown(() {
    PlatformCapabilities.setOperatingSystemOverride(null);
  });

  group('Phase 1A Security Hardening', () {
    test('rejects oversized POST bodies (413), query sessionToken (401), and CORS preflight on remote routes', () async {
      PlatformCapabilities.setOperatingSystemOverride('macos');

      final controller = RemoteHostController(playerAdapter: _SecPlayerAdapter());
      final server = LocalSyncServer(
        tracksProvider: () async => [],
        remoteHostController: controller,
      );
      await server.start(port: 0);
      final baseUrl = 'http://127.0.0.1:${server.port}';

      // Pair and approve
      final req = controller.submitPairingRequest(
        controllerDeviceId: 'mob-sec',
        controllerDeviceName: 'Phone',
        controllerPlatform: 'android',
      );
      final token = controller.approvePairing(req.requestId)!;

      // 1. Oversized POST body -> 413
      final hugeBody = jsonEncode({'type': 'play', 'pad': 'a' * (20 * 1024)});
      final oversizedResp = await http.post(
        Uri.parse('$baseUrl/api/v1/remote/command'),
        headers: {
          'Content-Type': 'application/json',
          LocalSyncServer.kSessionTokenHeader: token,
        },
        body: hugeBody,
      );
      expect(oversizedResp.statusCode, 413);

      // 2. Query-string sessionToken is rejected -> 401
      final queryTokenResp = await http.get(
        Uri.parse('$baseUrl/api/v1/remote/state?sessionToken=$token'),
      );
      expect(queryTokenResp.statusCode, 401);

      // 3. Valid header succeeds -> 200
      final validResp = await http.get(
        Uri.parse('$baseUrl/api/v1/remote/state'),
        headers: {LocalSyncServer.kSessionTokenHeader: token},
      );
      expect(validResp.statusCode, 200);
      expect(validResp.headers['access-control-allow-origin'], isNull);

      // 4. OPTIONS preflight on /api/v1/remote/* is rejected -> 403
      final optionsReq = http.Request(
        'OPTIONS',
        Uri.parse('$baseUrl/api/v1/remote/state'),
      );
      final optionsStream = await http.Client().send(optionsReq);
      expect(optionsStream.statusCode, 403);

      await server.stop();
      controller.dispose();
    });

    test('enforces pair/request cooldown (429) and inactivity session timeout', () async {
      PlatformCapabilities.setOperatingSystemOverride('macos');

      var now = DateTime.utc(2026, 12, 11, 13, 0, 0);
      final controller = RemoteHostController(
        playerAdapter: _SecPlayerAdapter(),
        nowProvider: () => now,
        pairRequestCooldown: const Duration(seconds: 5),
        rejectedPairCooldown: const Duration(seconds: 20),
        sessionInactivityTimeout: const Duration(minutes: 60),
      );
      final server = LocalSyncServer(
        tracksProvider: () async => [],
        remoteHostController: controller,
      );
      await server.start(port: 0);
      final baseUrl = 'http://127.0.0.1:${server.port}';

      // First pair request succeeds
      final firstResp = await http.post(
        Uri.parse('$baseUrl/api/v1/remote/pair/request'),
        headers: {'Content-Type': 'application/json'},
        body: jsonEncode({
          'controllerDeviceId': 'dev-a',
          'controllerDeviceName': 'Phone A',
          'controllerPlatform': 'android',
        }),
      );
      expect(firstResp.statusCode, 200);
      final firstId = jsonDecode(firstResp.body)['requestId'] as String;

      // Second request while first is still pending -> 429
      final secondResp = await http.post(
        Uri.parse('$baseUrl/api/v1/remote/pair/request'),
        headers: {'Content-Type': 'application/json'},
        body: jsonEncode({
          'controllerDeviceId': 'dev-b',
          'controllerDeviceName': 'Phone B',
          'controllerPlatform': 'android',
        }),
      );
      expect(secondResp.statusCode, 429);

      // Reject first request -> triggers 20s cooldown for dev-a / 127.0.0.1
      controller.rejectPairing(firstId);
      now = now.add(const Duration(seconds: 6));
      final retryDuringRejectCooldown = await http.post(
        Uri.parse('$baseUrl/api/v1/remote/pair/request'),
        headers: {'Content-Type': 'application/json'},
        body: jsonEncode({
          'controllerDeviceId': 'dev-a',
          'controllerDeviceName': 'Phone A',
          'controllerPlatform': 'android',
        }),
      );
      expect(retryDuringRejectCooldown.statusCode, 429);

      // After cooldown expires -> new pair request succeeds and approves
      now = now.add(const Duration(seconds: 20));
      final approvedReqResp = await http.post(
        Uri.parse('$baseUrl/api/v1/remote/pair/request'),
        headers: {'Content-Type': 'application/json'},
        body: jsonEncode({
          'controllerDeviceId': 'dev-a',
          'controllerDeviceName': 'Phone A',
          'controllerPlatform': 'android',
        }),
      );
      expect(approvedReqResp.statusCode, 200);
      final reqId2 = jsonDecode(approvedReqResp.body)['requestId'] as String;
      final token = controller.approvePairing(reqId2)!;

      // Activity at +40m refreshes session
      now = now.add(const Duration(minutes: 40));
      expect(controller.validateSessionToken(token), isTrue);

      // +40m more (total 80m, only 40m since last activity) -> still valid
      now = now.add(const Duration(minutes: 40));
      expect(controller.validateSessionToken(token), isTrue);

      // +61m without activity -> expires
      now = now.add(const Duration(minutes: 61));
      expect(controller.validateSessionToken(token), isFalse);

      await server.stop();
      controller.dispose();
    });

    test('RemoteControlSessionManager resolves updated host IP via beacon only on reconnect failure', () async {
      PlatformCapabilities.setOperatingSystemOverride('android');

      final oldHost = DiscoveredNode(
        deviceId: 'host-dhcp-1',
        deviceName: 'Mac',
        platform: 'macos',
        port: 50505,
        address: InternetAddress('192.168.1.10'),
        version: '1.0.0',
        lastSeen: DateTime.now(),
      );
      final newHost = DiscoveredNode(
        deviceId: 'host-dhcp-1',
        deviceName: 'Mac',
        platform: 'macos',
        port: 50505,
        address: InternetAddress('192.168.1.77'),
        version: '1.0.0',
        lastSeen: DateTime.now(),
      );

      var oldIpAlive = true;
      DiscoveredNode? beaconNode;
      final mgr = RemoteControlSessionManager(
        graceWindow: const Duration(seconds: 20),
        pollInterval: const Duration(hours: 1),
        reconnectInterval: const Duration(hours: 1),
        requestPair: (_) async => const RemotePairResult(
          status: RemotePairStatus.approved,
          sessionToken: 'tok-dhcp',
        ),
        fetchSnapshot: (host, _) async {
          if (host.address.address == '192.168.1.10' && !oldIpAlive) {
            throw LocalSyncClientException('Host unreachable');
          }
          return RemotePlaybackSnapshot(isPlaying: true);
        },
        resolveHostById: (id) => id == 'host-dhcp-1' ? beaconNode : null,
      );

      await mgr.connectToHost(oldHost);
      expect(mgr.state, RemoteSessionState.connected);
      expect(mgr.activeHost?.address.address, '192.168.1.10');

      // Host IP changes on LAN
      oldIpAlive = false;
      beaconNode = newHost;

      // Poll fails -> enters reconnecting
      await mgr.refreshSnapshot();
      expect(mgr.state, RemoteSessionState.reconnecting);

      // First reconnect tick fails on old IP and updates activeHost to newHost
      await mgr.attemptReconnectTick();
      expect(mgr.activeHost?.address.address, '192.168.1.77');

      // Next reconnect tick succeeds on newHost with same sessionToken
      await mgr.attemptReconnectTick();
      expect(mgr.state, RemoteSessionState.connected);
      expect(mgr.sessionToken, 'tok-dhcp');

      mgr.dispose();
    });
  });

  group('Phase 1A Tiered Concurrent Download Control', () {
    test('1st auto-starts, 2nd & 3rd require host approval, 4th returns 429, and release frees slot', () async {
      final tempDir = await Directory.systemTemp.createTemp('orpheus_dl_test_');
      final audioFile = File('${tempDir.path}/sample.flac');
      await audioFile.writeAsBytes(List<int>.filled(8 * 1024 * 1024, 7));

      final track = Track()
        ..trackId = 'trk-dl-1'
        ..filePath = audioFile.path
        ..title = 'Sample Track'
        ..artist = 'Sample Artist'
        ..fileType = FileType.flac;

      final approvalDecisions = <String, Completer<bool>>{};
      final controller = DownloadConcurrencyController(
        approvalTimeout: const Duration(seconds: 5),
        approvalHandler: (req) {
          final c = Completer<bool>();
          approvalDecisions[req.clientId] = c;
          return c.future;
        },
      );

      final server = LocalSyncServer(
        tracksProvider: () async => [track],
        trackByIdProvider: (id) async => id == track.trackId ? track : null,
        downloadConcurrencyController: controller,
      );
      await server.start(port: 0);
      final uri = Uri.parse('http://127.0.0.1:${server.port}/api/v1/download/trk-dl-1');

      final httpClient = http.Client();

      // 1st device: starts automatically without entering approvalDecisions
      final req1 = http.Request('GET', uri)
        ..headers[LocalSyncServer.kDeviceIdHeader] = 'dev-1';
      final resp1 = await httpClient.send(req1);
      expect(resp1.statusCode, 200);
      expect(approvalDecisions, isEmpty);
      expect(controller.activeCount, 1);

      // Same 1st device trying a 2nd concurrent download -> 429
      final dupReq1 = http.Request('GET', uri)
        ..headers[LocalSyncServer.kDeviceIdHeader] = 'dev-1';
      final dupResp1 = await httpClient.send(dupReq1);
      expect(dupResp1.statusCode, 429);
      await dupResp1.stream.drain<void>();

      // 2nd device: waits for host approval
      final req2 = http.Request('GET', uri)
        ..headers[LocalSyncServer.kDeviceIdHeader] = 'dev-2';
      final futureResp2 = httpClient.send(req2);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(approvalDecisions.containsKey('dev-2'), isTrue);
      expect(controller.totalOccupiedSlots, 2);

      // 3rd device: waits for host approval
      final req3 = http.Request('GET', uri)
        ..headers[LocalSyncServer.kDeviceIdHeader] = 'dev-3';
      final futureResp3 = httpClient.send(req3);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(approvalDecisions.containsKey('dev-3'), isTrue);
      expect(controller.totalOccupiedSlots, 3);

      // 4th device: rejected immediately with 429 Too Many Requests
      final req4 = http.Request('GET', uri)
        ..headers[LocalSyncServer.kDeviceIdHeader] = 'dev-4';
      final resp4 = await httpClient.send(req4);
      expect(resp4.statusCode, 429);
      final body4 = jsonDecode(await resp4.stream.bytesToString()) as Map<String, dynamic>;
      expect(body4['error'], 'download_limit_reached');

      // Approve 2nd device, reject 3rd device
      approvalDecisions['dev-2']!.complete(true);
      approvalDecisions['dev-3']!.complete(false);

      final resp2 = await futureResp2;
      final resp3 = await futureResp3;
      expect(resp2.statusCode, 200);
      expect(resp3.statusCode, 403);
      await resp3.stream.drain<void>();

      // Drain dev-1 and dev-2 streams -> slots are released cleanly
      await resp1.stream.drain<void>();
      await resp2.stream.drain<void>();
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(controller.activeCount, 0);
      expect(controller.totalOccupiedSlots, 0);

      // Now dev-4 can start automatically as 1st active device
      final retryReq4 = http.Request('GET', uri)
        ..headers[LocalSyncServer.kDeviceIdHeader] = 'dev-4';
      final retryResp4 = await httpClient.send(retryReq4);
      expect(retryResp4.statusCode, 200);
      await retryResp4.stream.drain<void>();
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(controller.activeCount, 0);

      httpClient.close();
      await server.stop();
      controller.dispose();
      await tempDir.delete(recursive: true);
    });
  });
}
