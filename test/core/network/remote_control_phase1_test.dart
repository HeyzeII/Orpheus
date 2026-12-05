import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:orpheus/core/network/ephemeral_remote_art_store.dart';
import 'package:orpheus/core/network/orpheus_beacon_service.dart';
import 'package:orpheus/core/network/remote_control_models.dart';
import 'package:orpheus/core/network/remote_control_session_manager.dart';
import 'package:orpheus/core/utils/platform_capabilities.dart';
import 'package:orpheus/ui/widgets/track_cover_art.dart';

// Minimal valid 1x1 transparent PNG bytes for Image.memory widget testing.
final Uint8List _kSamplePngBytes = Uint8List.fromList([
  0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D,
  0x49, 0x48, 0x44, 0x52, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01,
  0x08, 0x06, 0x00, 0x00, 0x00, 0x1F, 0x15, 0xC4, 0x89, 0x00, 0x00, 0x00,
  0x0A, 0x49, 0x44, 0x41, 0x54, 0x78, 0x9C, 0x63, 0x00, 0x01, 0x00, 0x00,
  0x05, 0x00, 0x01, 0x0D, 0x0A, 0x2D, 0xB4, 0x00, 0x00, 0x00, 0x00, 0x49,
  0x45, 0x4E, 0x44, 0xAE, 0x42, 0x60, 0x82,
]);

DiscoveredNode _makeNode({
  String deviceId = 'host-1',
  String deviceName = 'MacBook Pro',
  String platform = 'macos',
}) {
  return DiscoveredNode(
    deviceId: deviceId,
    deviceName: deviceName,
    platform: platform,
    port: 50505,
    address: InternetAddress('192.168.1.50'),
    version: '1.0.0',
    lastSeen: DateTime.now(),
  );
}

void main() {
  tearDown(() {
    PlatformCapabilities.setOperatingSystemOverride(null);
  });

  group('PlatformCapabilities', () {
    test('desktop platforms can act as host only', () {
      for (final os in ['macos', 'windows', 'linux']) {
        PlatformCapabilities.setOperatingSystemOverride(os);
        expect(PlatformCapabilities.isDesktopPlatform, isTrue);
        expect(PlatformCapabilities.isMobilePlatform, isFalse);
        expect(PlatformCapabilities.canActAsRemoteHost, isTrue);
        expect(PlatformCapabilities.canActAsRemoteController, isFalse);
      }
    });

    test('mobile platforms can act as controller only', () {
      for (final os in ['android', 'ios']) {
        PlatformCapabilities.setOperatingSystemOverride(os);
        expect(PlatformCapabilities.isMobilePlatform, isTrue);
        expect(PlatformCapabilities.isDesktopPlatform, isFalse);
        expect(PlatformCapabilities.canActAsRemoteController, isTrue);
        expect(PlatformCapabilities.canActAsRemoteHost, isFalse);
      }
    });

    test('isEligibleRemoteHostPlatform accepts desktop and blocks mobile', () {
      expect(PlatformCapabilities.isEligibleRemoteHostPlatform('macOS'), isTrue);
      expect(PlatformCapabilities.isEligibleRemoteHostPlatform('Windows'), isTrue);
      expect(PlatformCapabilities.isEligibleRemoteHostPlatform('linux'), isTrue);

      expect(PlatformCapabilities.isEligibleRemoteHostPlatform('android'), isFalse);
      expect(PlatformCapabilities.isEligibleRemoteHostPlatform('iOS'), isFalse);
      expect(PlatformCapabilities.isEligibleRemoteHostPlatform(''), isFalse);
    });
  });

  group('RemoteControlModels', () {
    test('RemotePlaybackSnapshot clamps values and survives missing fields', () {
      final snap = RemotePlaybackSnapshot.fromJson({
        'isPlaying': true,
        'positionMs': -500,
        'durationMs': 180000,
        'volume': 1.8,
        'shuffle': true,
        'currentTrack': {
          'id': 'trk-1',
          'title': 'Song',
          'artist': 'Artist',
          'hasArt': true,
        },
        'upcomingQueue': [
          {'id': 'trk-2', 'title': 'Next', 'artist': 'Artist 2', 'durationMs': -10},
        ],
      });

      expect(snap.isPlaying, isTrue);
      expect(snap.positionMs, 0);
      expect(snap.durationMs, 180000);
      expect(snap.volume, 1.0);
      expect(snap.shuffle, isTrue);
      expect(snap.repeatMode, 'off');
      expect(snap.currentTrack?.id, 'trk-1');
      expect(snap.currentTrack?.hasArt, isTrue);
      expect(snap.upcomingQueue.length, 1);
      expect(snap.upcomingQueue.first.durationMs, 0);

      final roundTrip = RemotePlaybackSnapshot.fromJson(snap.toJson());
      expect(roundTrip.currentTrack?.title, 'Song');
      expect(roundTrip.upcomingQueue.first.id, 'trk-2');
    });

    test('RemoteCommand validates and clamps seek, setVolume, and skipToIndex', () {
      final volHigh = RemoteCommand.setVolume(2.5);
      final volLow = RemoteCommand.setVolume(-0.3);
      final seekNeg = RemoteCommand.seek(-100);
      final skipNeg = RemoteCommand.skipToIndex(-4);

      expect(volHigh.volume, 1.0);
      expect(volLow.volume, 0.0);
      expect(seekNeg.positionMs, 0);
      expect(skipNeg.index, 0);

      final parsedVol = RemoteCommand.fromJson({'type': 'setVolume', 'volume': 0.42});
      expect(parsedVol.type, RemoteCommandType.setVolume);
      expect(parsedVol.volume, closeTo(0.42, 0.0001));
    });

    test('RemotePairingRequest expires after 30s by default', () {
      final created = DateTime.utc(2026, 12, 4, 12, 0, 0);
      final req = RemotePairingRequest(
        requestId: 'req-1',
        controllerDeviceId: 'mob-1',
        controllerDeviceName: 'Pixel',
        controllerPlatform: 'android',
        createdAt: created,
      );

      expect(req.isExpired(created.add(const Duration(seconds: 29))), isFalse);
      expect(req.isExpired(created.add(const Duration(seconds: 30))), isTrue);
    });
  });

  group('RemoteControlSessionManager & EphemeralRemoteArtStore', () {
    test('rejects mobile-to-mobile pairing and desktop-as-controller', () async {
      final manager = RemoteControlSessionManager(
        requestPair: (_) async => const RemotePairResult(
          status: RemotePairStatus.approved,
          sessionToken: 'tok-1',
        ),
      );
      addTearDown(manager.dispose);

      PlatformCapabilities.setOperatingSystemOverride('macos');
      expect(
        () => manager.connectToHost(_makeNode(platform: 'windows')),
        throwsStateError,
      );

      PlatformCapabilities.setOperatingSystemOverride('android');
      expect(
        () => manager.connectToHost(_makeNode(platform: 'android')),
        throwsArgumentError,
      );
    });

    test('transitions connected -> reconnecting -> connected within grace window keeping token', () async {
      PlatformCapabilities.setOperatingSystemOverride('android');

      var now = DateTime.utc(2026, 12, 4, 12, 0, 0);
      var shouldFailSnapshot = false;
      var pairCalls = 0;

      final artStore = EphemeralRemoteArtStore();
      final manager = RemoteControlSessionManager(
        graceWindow: const Duration(seconds: 15),
        reconnectInterval: const Duration(seconds: 10),
        pollInterval: const Duration(minutes: 5),
        artStore: artStore,
        nowProvider: () => now,
        requestPair: (_) async {
          pairCalls++;
          return const RemotePairResult(
            status: RemotePairStatus.approved,
            sessionToken: 'session-abc',
          );
        },
        fetchSnapshot: (_, token) async {
          if (shouldFailSnapshot) {
            throw Exception('Transient network drop');
          }
          return RemotePlaybackSnapshot(
            isPlaying: true,
            positionMs: 12000,
            durationMs: 200000,
            currentTrack: RemoteTrackInfo(
              id: 'trk-1',
              title: 'Track 1',
              artist: 'Artist 1',
              hasArt: true,
              artHash: 'h1',
            ),
          );
        },
        fetchArt: (_, __, ___, ____) async => _kSamplePngBytes,
      );
      addTearDown(manager.dispose);

      await manager.connectToHost(_makeNode(platform: 'macos'));
      expect(manager.state, RemoteSessionState.connected);
      expect(manager.sessionToken, 'session-abc');
      expect(artStore.hasArt, isTrue);
      expect(pairCalls, 1);

      // Simulate transient failure -> enters reconnecting, preserves token
      shouldFailSnapshot = true;
      await manager.refreshSnapshot();
      expect(manager.state, RemoteSessionState.reconnecting);
      expect(manager.sessionToken, 'session-abc');

      // Recover 5s later (inside 15s grace window) -> returns to connected without re-pairing
      now = now.add(const Duration(seconds: 5));
      shouldFailSnapshot = false;
      await manager.attemptReconnectTick();

      expect(manager.state, RemoteSessionState.connected);
      expect(manager.sessionToken, 'session-abc');
      expect(pairCalls, 1);
    });

    test('transitions connected -> reconnecting -> disconnected and purges EphemeralRemoteArtStore when grace expires', () async {
      PlatformCapabilities.setOperatingSystemOverride('ios');

      var now = DateTime.utc(2026, 12, 4, 12, 0, 0);
      var shouldFailSnapshot = false;

      final artStore = EphemeralRemoteArtStore();
      final manager = RemoteControlSessionManager(
        graceWindow: const Duration(seconds: 15),
        reconnectInterval: const Duration(seconds: 10),
        pollInterval: const Duration(minutes: 5),
        artStore: artStore,
        nowProvider: () => now,
        requestPair: (_) async => const RemotePairResult(
          status: RemotePairStatus.approved,
          sessionToken: 'session-xyz',
        ),
        fetchSnapshot: (_, __) async {
          if (shouldFailSnapshot) {
            throw Exception('Host unreachable');
          }
          return RemotePlaybackSnapshot(
            isPlaying: true,
            currentTrack: RemoteTrackInfo(
              id: 'trk-9',
              title: 'Track 9',
              artist: 'Artist 9',
              hasArt: true,
            ),
          );
        },
        fetchArt: (_, __, ___, ____) async => _kSamplePngBytes,
      );
      addTearDown(manager.dispose);

      await manager.connectToHost(_makeNode(platform: 'windows'));
      expect(manager.state, RemoteSessionState.connected);
      expect(artStore.bytes, isNotNull);

      shouldFailSnapshot = true;
      await manager.refreshSnapshot();
      expect(manager.state, RemoteSessionState.reconnecting);

      // Advance past 15s grace window -> disconnects and purges artStore
      now = now.add(const Duration(seconds: 16));
      await manager.attemptReconnectTick();

      expect(manager.state, RemoteSessionState.disconnected);
      expect(manager.sessionToken, isNull);
      expect(manager.activeHost, isNull);
      expect(artStore.bytes, isNull);
      expect(artStore.hasArt, isFalse);
    });

    test('manual disconnect immediately clears sessionToken and EphemeralRemoteArtStore', () async {
      PlatformCapabilities.setOperatingSystemOverride('android');

      var notifiedDisconnect = false;
      final artStore = EphemeralRemoteArtStore();
      final manager = RemoteControlSessionManager(
        pollInterval: const Duration(minutes: 5),
        artStore: artStore,
        requestPair: (_) async => const RemotePairResult(
          status: RemotePairStatus.approved,
          sessionToken: 'session-manual',
        ),
        fetchSnapshot: (_, __) async => RemotePlaybackSnapshot(
          currentTrack: RemoteTrackInfo(
            id: 'trk-2',
            title: 'Track 2',
            artist: 'Artist 2',
            hasArt: true,
          ),
        ),
        fetchArt: (_, __, ___, ____) async => _kSamplePngBytes,
        notifyDisconnect: (_, __) async {
          notifiedDisconnect = true;
        },
      );
      addTearDown(manager.dispose);

      await manager.connectToHost(_makeNode(platform: 'linux'));
      expect(artStore.hasArt, isTrue);

      await manager.disconnect();
      expect(notifiedDisconnect, isTrue);
      expect(manager.state, RemoteSessionState.disconnected);
      expect(manager.sessionToken, isNull);
      expect(artStore.bytes, isNull);
    });
  });

  group('TrackCoverArt memoryBytes', () {
    testWidgets('prioritizes memoryBytes over coverPath when provided', (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: TrackCoverArt(
              coverPath: '/nonexistent/path/cover.jpg',
              memoryBytes: _kSamplePngBytes,
              width: 48,
              height: 48,
            ),
          ),
        ),
      );

      final imageFinder = find.byType(Image);
      expect(imageFinder, findsOneWidget);
      final imageWidget = tester.widget<Image>(imageFinder);
      expect(imageWidget.image, isA<MemoryImage>());
    });

    testWidgets('falls back to placeholder when memoryBytes is null and coverPath missing', (tester) async {
      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(
            body: TrackCoverArt(
              coverPath: null,
              memoryBytes: null,
              width: 48,
              height: 48,
            ),
          ),
        ),
      );

      expect(find.byType(Image), findsNothing);
      expect(find.byIcon(Icons.music_note_rounded), findsOneWidget);
    });
  });
}
