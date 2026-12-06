import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:orpheus/core/network/ephemeral_remote_art_store.dart';
import 'package:orpheus/core/network/local_sync_server.dart';
import 'package:orpheus/core/network/orpheus_beacon_service.dart';
import 'package:orpheus/core/network/remote_control_models.dart';
import 'package:orpheus/core/network/remote_control_session_manager.dart';
import 'package:orpheus/core/utils/platform_capabilities.dart';
import 'package:orpheus/ui/views/nearby_devices_view.dart';
import 'package:orpheus/ui/views/nexus_view.dart';
import 'package:orpheus/ui/views/remote_control_view.dart';
import 'package:orpheus/ui/widgets/remote_control_prompts.dart';
import 'package:orpheus/ui/widgets/track_cover_art.dart';

final Uint8List _kSamplePngBytes = Uint8List.fromList([
  0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D,
  0x49, 0x48, 0x44, 0x52, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01,
  0x08, 0x06, 0x00, 0x00, 0x00, 0x1F, 0x15, 0xC4, 0x89, 0x00, 0x00, 0x00,
  0x0A, 0x49, 0x44, 0x41, 0x54, 0x78, 0x9C, 0x63, 0x00, 0x01, 0x00, 0x00,
  0x05, 0x00, 0x01, 0x0D, 0x0A, 0x2D, 0xB4, 0x00, 0x00, 0x00, 0x00, 0x49,
  0x45, 0x4E, 0x44, 0xAE, 0x42, 0x60, 0x82,
]);

DiscoveredNode _makeDesktopNode({
  String id = 'mac-1',
  String name = 'MacBook Studio',
  String platform = 'macos',
  bool canBeControlled = true,
  bool isPlaying = true,
}) {
  return DiscoveredNode(
    deviceId: id,
    deviceName: name,
    platform: platform,
    port: 50505,
    address: InternetAddress('192.168.1.40'),
    version: '1.0.0',
    lastSeen: DateTime.now(),
    canBeControlled: canBeControlled,
    isPlaying: isPlaying,
  );
}

void main() {
  tearDown(() {
    PlatformCapabilities.setOperatingSystemOverride(null);
  });

  group('Phase 3 Remote Control UI', () {
    testWidgets('RemoteHostDetectionBanner shows host name and triggers connect/dismiss', (tester) async {
      var connected = false;
      var dismissed = false;
      final node = _makeDesktopNode(name: 'PC Sala');

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: RemoteHostDetectionBanner(
              node: node,
              onConnect: () => connected = true,
              onDismiss: () => dismissed = true,
            ),
          ),
        ),
      );

      expect(
        find.text('Se ha detectado PC Sala reproduciendo música, ¿desea conectarse?'),
        findsOneWidget,
      );

      await tester.tap(find.text('Descartar'));
      await tester.pump();
      expect(dismissed, isTrue);

      await tester.tap(find.text('Conectar'));
      await tester.pump();
      expect(connected, isTrue);
    });

    testWidgets('RemotePairingApprovalDialog displays requester and handles accept/reject', (tester) async {
      var accepted = false;
      var rejected = false;
      final req = RemotePairingRequest(
        requestId: 'req-99',
        controllerDeviceId: 'mob-99',
        controllerDeviceName: 'Pixel 9 Pro',
        controllerPlatform: 'android',
      );

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: RemotePairingApprovalDialog(
              request: req,
              onAccept: () => accepted = true,
              onReject: () => rejected = true,
            ),
          ),
        ),
      );

      expect(find.text('Solicitud de control remoto'), findsOneWidget);
      expect(find.textContaining('Pixel 9 Pro (android)'), findsOneWidget);

      await tester.tap(find.text('Rechazar'));
      await tester.pump();
      expect(rejected, isTrue);

      await tester.tap(find.text('Aceptar'));
      await tester.pump();
      expect(accepted, isTrue);
    });

    testWidgets('RemoteControlView renders memory cover, controls, queue, and purges art on disconnect', (tester) async {
      PlatformCapabilities.setOperatingSystemOverride('android');
      final artStore = EphemeralRemoteArtStore();
      final sentCommands = <RemoteCommand>[];

      final manager = RemoteControlSessionManager(
        pollInterval: const Duration(minutes: 5),
        artStore: artStore,
        requestPair: (_) async => const RemotePairResult(
          status: RemotePairStatus.approved,
          sessionToken: 'tok-ui',
        ),
        fetchSnapshot: (_, __) async => RemotePlaybackSnapshot(
          isPlaying: true,
          positionMs: 30000,
          durationMs: 180000,
          volume: 0.65,
          currentTrack: RemoteTrackInfo(
            id: 'trk-1',
            title: 'Midnight Echo',
            artist: 'Orpheus Band',
            album: 'LAN Sessions',
            durationMs: 180000,
            hasArt: true,
            artHash: 'hash-1',
          ),
          upcomingQueue: [
            RemoteQueueItem(
              id: 'trk-2',
              title: 'Next Horizon',
              artist: 'Orpheus Band',
              durationMs: 210000,
            ),
          ],
        ),
        fetchArt: (_, __, ___, ____) async => _kSamplePngBytes,
        sendCommand: (_, __, cmd) async {
          sentCommands.add(cmd);
        },
      );
      addTearDown(manager.dispose);

      await manager.connectToHost(_makeDesktopNode());

      await tester.pumpWidget(
        MaterialApp(
          home: RemoteControlView(
            sessionManager: manager,
            artStore: artStore,
          ),
        ),
      );
      await tester.pump();

      expect(find.text('MacBook Studio'), findsOneWidget);
      expect(find.text('Conectado'), findsOneWidget);
      expect(find.text('Midnight Echo'), findsOneWidget);
      expect(find.text('Orpheus Band • LAN Sessions'), findsOneWidget);
      expect(find.text('65%'), findsOneWidget);

      // Verify TrackCoverArt uses MemoryImage from EphemeralRemoteArtStore
      final coverWidget = tester.widget<TrackCoverArt>(find.byType(TrackCoverArt));
      expect(coverWidget.memoryBytes, equals(_kSamplePngBytes));

      // Trigger play/pause and queue skip (scroll to queue item first)
      await tester.tap(find.byIcon(Icons.pause_rounded));
      await tester.pump();
      expect(sentCommands.any((c) => c.type == RemoteCommandType.togglePlayPause), isTrue);

      await tester.scrollUntilVisible(find.text('Next Horizon'), 200);
      expect(find.text('Next Horizon'), findsOneWidget);
      await tester.tap(find.text('Next Horizon'));
      await tester.pump();
      expect(
        sentCommands.any((c) => c.type == RemoteCommandType.skipToIndex && c.index == 0),
        isTrue,
      );

      // Disconnect purges EphemeralRemoteArtStore
      await tester.tap(find.text('Desvincular'));
      await tester.pumpAndSettle();
      expect(manager.state, RemoteSessionState.disconnected);
      expect(artStore.bytes, isNull);
    });

    testWidgets('NearbyDevicesView shows Controlar only on mobile for controllable desktop nodes', (tester) async {
      PlatformCapabilities.setOperatingSystemOverride('android');

      final beacon = OrpheusBeaconService(deviceId: 'self-mob', platform: 'android');
      beacon.addOrUpdateNode(_makeDesktopNode(id: 'desk-1', name: 'Desktop Host'));
      beacon.addOrUpdateNode(
        DiscoveredNode(
          deviceId: 'mob-2',
          deviceName: 'Other Phone',
          platform: 'android',
          port: 50505,
          address: InternetAddress('192.168.1.41'),
          version: '1.0.0',
          lastSeen: DateTime.now(),
          canBeControlled: false,
        ),
      );

      await tester.pumpWidget(
        MaterialApp(
          home: NearbyDevicesView(
            beaconService: beacon,
            autoStartScan: false,
            localIpsOverride: const ['192.168.1.20'],
          ),
        ),
      );
      await tester.pump();

      expect(find.text('Desktop Host'), findsOneWidget);
      expect(find.text('Other Phone'), findsOneWidget);
      expect(find.text('Controlar'), findsOneWidget);
      expect(find.text('Reproduciendo'), findsOneWidget);

      await tester.runAsync(() async {
        await LocalSyncServer.instance.stop();
        beacon.dispose();
      });
    });

    testWidgets('NexusView shows Controlar reproducción on mobile for eligible desktop host', (tester) async {
      PlatformCapabilities.setOperatingSystemOverride('android');

      final beacon = OrpheusBeaconService(deviceId: 'self-mob-nx', platform: 'android');
      beacon.addOrUpdateNode(_makeDesktopNode(id: 'desk-nx', name: 'Linux Studio', platform: 'linux'));

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: NexusView(
              beaconService: beacon,
            ),
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 500));

      expect(find.text('Linux Studio'), findsOneWidget);
      expect(find.text('Controlar reproducción'), findsOneWidget);

      await tester.runAsync(() async {
        beacon.dispose();
      });
    });

    testWidgets('Popping RemoteControlView returns cleanly to underlying route', (tester) async {
      PlatformCapabilities.setOperatingSystemOverride('android');

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (ctx) => Center(
                child: ElevatedButton(
                  onPressed: () => RemoteControlView.open(
                    ctx,
                    host: _makeDesktopNode(name: 'PC Hogar'),
                  ),
                  child: const Text('Abrir Control'),
                ),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('Abrir Control'));
      await tester.pumpAndSettle();
      expect(find.text('PC Hogar'), findsOneWidget);

      // Simulate system back pop
      await tester.pageBack();
      await tester.pumpAndSettle();
      expect(find.text('Abrir Control'), findsOneWidget);
    });
  });
}
