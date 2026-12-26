import 'dart:async';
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
      tester.view.physicalSize = const Size(430, 932);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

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
      // Appears in main header and in the "Reproduciendo ahora" queue card
      expect(find.text('Midnight Echo'), findsNWidgets(2));
      expect(find.text('Orpheus Band • LAN Sessions'), findsOneWidget);
      expect(find.text('65%'), findsOneWidget);
      expect(find.text('Reproduciendo ahora'), findsOneWidget);
      expect(find.text('Reproduciendo'), findsOneWidget);
      expect(find.text('A continuación'), findsOneWidget);

      // Verify main cover and queue card use MemoryImage from EphemeralRemoteArtStore,
      // and queue item without hasArt uses safe fallback (coverPath == null).
      final covers = tester.widgetList<TrackCoverArt>(find.byType(TrackCoverArt)).toList();
      expect(covers.length, 3);
      expect(covers[0].memoryBytes, equals(_kSamplePngBytes));
      expect(covers[1].memoryBytes, equals(_kSamplePngBytes));
      expect(covers[2].width, 40);
      expect(covers[2].height, 40);
      expect(covers[2].cacheWidth, 96);
      expect(covers[2].coverPath, isNull);

      // Trigger play/pause and queue skip (ensure queue item is visible first)
      await tester.tap(find.byIcon(Icons.pause_rounded));
      await tester.pump();
      expect(sentCommands.any((c) => c.type == RemoteCommandType.togglePlayPause), isTrue);

      await tester.ensureVisible(find.text('Next Horizon'));
      await tester.pumpAndSettle();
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

    testWidgets('RemoteControlView builds /api/v1/art/<id> thumbnail URL when hasArt is true and host is active', (tester) async {
      PlatformCapabilities.setOperatingSystemOverride('android');
      final artStore = EphemeralRemoteArtStore();
      final host = _makeDesktopNode(id: 'desk-art');

      final manager = RemoteControlSessionManager(
        pollInterval: const Duration(minutes: 5),
        artStore: artStore,
        requestPair: (_) async => const RemotePairResult(
          status: RemotePairStatus.approved,
          sessionToken: 'tok-art',
        ),
        fetchSnapshot: (_, __) async => RemotePlaybackSnapshot(
          isPlaying: false,
          positionMs: 10000,
          durationMs: 180000,
          currentTrack: RemoteTrackInfo(
            id: 'trk-now',
            title: 'Current Track',
            artist: 'Artist',
            durationMs: 180000,
          ),
          upcomingQueue: [
            RemoteQueueItem(
              id: 'trk-with-art',
              title: 'Art Queue Track',
              artist: 'Artist',
              durationMs: 120000,
              hasArt: true,
            ),
            RemoteQueueItem(
              id: 'trk-no-art',
              title: 'No Art Queue Track',
              artist: 'Artist',
              durationMs: 120000,
              hasArt: false,
            ),
          ],
        ),
      );
      addTearDown(manager.dispose);

      await manager.connectToHost(host);
      tester.view.physicalSize = const Size(430, 932);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      // Pump without a live HTTP server by mocking HttpClient via HttpOverrides
      // so Image.network resolves cleanly in widget tests.
      await HttpOverrides.runZoned(() async {
        await tester.pumpWidget(
          MaterialApp(
            home: RemoteControlView(
              sessionManager: manager,
              artStore: artStore,
              initialHost: host,
            ),
          ),
        );
        await tester.pump();
      }, createHttpClient: (_) => _MockImageHttpClient());

      final covers = tester.widgetList<TrackCoverArt>(find.byType(TrackCoverArt)).toList();
      // covers[0]: main, covers[1]: now playing card, covers[2]: with art, covers[3]: no art
      expect(covers.length, 4);
      expect(covers[2].coverPath, 'http://192.168.1.40:50505/api/v1/art/trk-with-art');
      expect(covers[3].coverPath, isNull);
      manager.dispose();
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

    test('RemoteQueueItem.hasArt defaults to false and roundtrips in JSON/copyWith', () {
      final item = RemoteQueueItem(
        id: 'trk-q1',
        title: 'Queue Track',
        artist: 'Queue Artist',
        durationMs: 150000,
      );
      expect(item.hasArt, isFalse);

      final withArt = item.copyWith(hasArt: true);
      final parsed = RemoteQueueItem.fromJson(withArt.toJson());
      expect(parsed.hasArt, isTrue);
      expect(parsed.id, 'trk-q1');
    });
  });
}

class _MockImageHttpClient extends Fake implements HttpClient {
  @override
  bool autoUncompress = true;

  @override
  Future<HttpClientRequest> getUrl(Uri url) async => _MockImageHttpClientRequest();
}

class _MockImageHttpClientRequest extends Fake implements HttpClientRequest {
  @override
  final HttpHeaders headers = _MockImageHttpHeaders();

  @override
  Future<HttpClientResponse> close() async => _MockImageHttpClientResponse();
}

class _MockImageHttpHeaders extends Fake implements HttpHeaders {}

class _MockImageHttpClientResponse extends Fake implements HttpClientResponse {
  @override
  int get statusCode => HttpStatus.ok;

  @override
  int get contentLength => _kSamplePngBytes.length;

  @override
  HttpClientResponseCompressionState get compressionState =>
      HttpClientResponseCompressionState.notCompressed;

  @override
  StreamSubscription<List<int>> listen(
    void Function(List<int> event)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) {
    return Stream<List<int>>.fromIterable([_kSamplePngBytes]).listen(
      onData,
      onError: onError,
      onDone: onDone,
      cancelOnError: cancelOnError,
    );
  }
}
