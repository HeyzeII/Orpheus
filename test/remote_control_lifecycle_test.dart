import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:orpheus/core/network/local_sync_client.dart';
import 'package:orpheus/core/network/orpheus_beacon_service.dart';
import 'package:orpheus/core/network/remote_control_models.dart';
import 'package:orpheus/core/network/remote_control_session_manager.dart';
import 'package:orpheus/core/utils/platform_capabilities.dart';

void main() {
  final testHost = DiscoveredNode(
    deviceId: 'desktop-host-1',
    deviceName: 'Studio-PC',
    platform: 'macos',
    port: 50505,
    address: InternetAddress('192.168.1.50'),
    version: '1.0.0',
    lastSeen: DateTime.now(),
  );

  RemotePlaybackSnapshot makeSnapshot({bool isPlaying = true}) {
    return RemotePlaybackSnapshot(
      isPlaying: isPlaying,
      positionMs: 12000,
      durationMs: 240000,
      volume: 0.8,
      shuffle: false,
      repeatMode: 'off',
      currentTrack: RemoteTrackInfo(
        id: 'trk-1',
        title: 'Test Track',
        artist: 'Test Artist',
        album: 'Test Album',
        durationMs: 240000,
        artHash: null,
        hasArt: false,
      ),
      upcomingQueue: const [],
      updatedAtMs: 123456789,
    );
  }

  setUp(() {
    PlatformCapabilities.setOperatingSystemOverride('android');
  });

  tearDown(() {
    PlatformCapabilities.setOperatingSystemOverride(null);
  });

  group('RemoteControlSessionManager background lifecycle', () {
    test('preserves sessionToken across pause > graceWindow and recovers on resume', () async {
      var now = DateTime(2026, 12, 7, 23, 0, 0);
      var disconnectCalls = 0;
      var fetchCalls = 0;

      final manager = RemoteControlSessionManager(
        graceWindow: const Duration(seconds: 15),
        pollInterval: const Duration(hours: 1),
        reconnectInterval: const Duration(hours: 1),
        nowProvider: () => now,
        requestPair: (_) async => const RemotePairResult(
          status: RemotePairStatus.approved,
          sessionToken: 'tok-bg-123',
        ),
        fetchSnapshot: (_, token) async {
          fetchCalls++;
          expect(token, 'tok-bg-123');
          return makeSnapshot();
        },
        notifyDisconnect: (_, __) async {
          disconnectCalls++;
        },
      );

      await manager.connectToHost(testHost);
      expect(manager.state, RemoteSessionState.connected);
      expect(manager.sessionToken, 'tok-bg-123');
      final fetchesBeforePause = fetchCalls;

      // App goes to background / screen off
      manager.onAppPaused();
      expect(manager.isBackgroundSuspended, isTrue);

      // Advance clock well past the 15s grace window (e.g. 2 minutes)
      now = now.add(const Duration(minutes: 2));
      await manager.refreshSnapshot();
      await manager.attemptReconnectTick();

      expect(fetchCalls, fetchesBeforePause);
      expect(disconnectCalls, 0);
      expect(manager.sessionToken, 'tok-bg-123');
      expect(manager.activeHost?.deviceId, testHost.deviceId);

      // App resumes and host responds immediately
      await manager.onAppResumed();
      expect(manager.isBackgroundSuspended, isFalse);
      expect(manager.state, RemoteSessionState.connected);
      expect(manager.sessionToken, 'tok-bg-123');
      expect(fetchCalls, fetchesBeforePause + 1);

      manager.dispose();
    });

    test('tolerates transient network wakeup failure on resume using fresh graceWindow', () async {
      var now = DateTime(2026, 12, 7, 23, 0, 0);
      var shouldFail = false;

      final manager = RemoteControlSessionManager(
        graceWindow: const Duration(seconds: 15),
        pollInterval: const Duration(hours: 1),
        reconnectInterval: const Duration(hours: 1),
        nowProvider: () => now,
        requestPair: (_) async => const RemotePairResult(
          status: RemotePairStatus.approved,
          sessionToken: 'tok-wakeup-456',
        ),
        fetchSnapshot: (_, __) async {
          if (shouldFail) {
            throw LocalSyncClientException('Network waking up');
          }
          return makeSnapshot(isPlaying: false);
        },
      );

      await manager.connectToHost(testHost);
      manager.onAppPaused();

      // Advance 5 minutes in background
      now = now.add(const Duration(minutes: 5));

      // Wake up while Wi-Fi is still offline for the first attempt
      shouldFail = true;
      await manager.onAppResumed();
      expect(manager.state, RemoteSessionState.reconnecting);
      expect(manager.sessionToken, 'tok-wakeup-456');

      // 3 seconds later Wi-Fi is back
      now = now.add(const Duration(seconds: 3));
      shouldFail = false;
      await manager.attemptReconnectTick();

      expect(manager.state, RemoteSessionState.connected);
      expect(manager.sessionToken, 'tok-wakeup-456');
      expect(manager.snapshot?.isPlaying, isFalse);

      manager.dispose();
    });

    test('disconnects immediately without retrying when host returns 401/403', () async {
      var return401 = false;
      var fetchAttempts = 0;

      final manager = RemoteControlSessionManager(
        graceWindow: const Duration(seconds: 15),
        pollInterval: const Duration(hours: 1),
        reconnectInterval: const Duration(hours: 1),
        requestPair: (_) async => const RemotePairResult(
          status: RemotePairStatus.approved,
          sessionToken: 'tok-revoked-789',
        ),
        fetchSnapshot: (_, __) async {
          fetchAttempts++;
          if (return401) {
            throw LocalSyncClientException('Unauthorized', statusCode: 401);
          }
          return makeSnapshot();
        },
      );

      await manager.connectToHost(testHost);
      expect(manager.state, RemoteSessionState.connected);

      return401 = true;
      await manager.refreshSnapshot();

      expect(manager.state, RemoteSessionState.disconnected);
      expect(manager.sessionToken, isNull);
      expect(fetchAttempts, 2);

      manager.dispose();
    });
  });
}
