import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:orpheus/core/network/ephemeral_remote_art_store.dart';
import 'package:orpheus/core/network/orpheus_beacon_service.dart';
import 'package:orpheus/core/network/remote_control_models.dart';
import 'package:orpheus/core/network/remote_control_session_manager.dart';
import 'package:orpheus/core/utils/platform_capabilities.dart';
import 'package:orpheus/ui/views/remote_control_view.dart';

void main() {
  tearDown(() {
    PlatformCapabilities.setOperatingSystemOverride(null);
  });

  group('RemoteControlView Like, Shuffle, and Repeat Controls', () {
    testWidgets('renders state icons and sends toggleLike, toggleShuffle, and toggleRepeat commands',
        (tester) async {
      PlatformCapabilities.setOperatingSystemOverride('android');

      final sentCommands = <RemoteCommand>[];
      final host = DiscoveredNode(
        deviceId: 'host-p2-ui',
        deviceName: 'Desktop',
        platform: 'linux',
        port: 50505,
        address: InternetAddress.loopbackIPv4,
        version: '1.0.0',
        lastSeen: DateTime.now(),
      );

      final artStore = EphemeralRemoteArtStore();
      final manager = RemoteControlSessionManager(
        artStore: artStore,
        pollInterval: const Duration(hours: 1),
        requestPair: (_) async => const RemotePairResult(
          status: RemotePairStatus.approved,
          sessionToken: 'tok-p2-ui',
        ),
        fetchSnapshot: (_, __) async => RemotePlaybackSnapshot(
          isPlaying: true,
          positionMs: 5000,
          durationMs: 180000,
          shuffle: false,
          repeatMode: 'single',
          currentTrack: RemoteTrackInfo(
            id: 'trk-ui-1',
            title: 'Starlight',
            artist: 'Muse',
            durationMs: 180000,
            isLiked: true,
          ),
        ),
        sendCommand: (_, __, cmd) async => sentCommands.add(cmd),
      );

      await manager.connectToHost(host);

      await tester.pumpWidget(
        MaterialApp(
          home: RemoteControlView(
            sessionManager: manager,
            artStore: artStore,
            initialHost: host,
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Verify initial icons reflect isLiked=true, repeatMode='single', shuffle=false
      expect(find.byIcon(Icons.favorite_rounded), findsOneWidget);
      expect(find.byIcon(Icons.repeat_one_rounded), findsOneWidget);
      expect(find.byIcon(Icons.shuffle_rounded), findsOneWidget);

      await tester.tap(find.byIcon(Icons.favorite_rounded));
      await tester.tap(find.byIcon(Icons.shuffle_rounded));
      await tester.tap(find.byIcon(Icons.repeat_one_rounded));
      await tester.pumpAndSettle();

      expect(sentCommands.map((c) => c.type).toList(), [
        RemoteCommandType.toggleLike,
        RemoteCommandType.toggleShuffle,
        RemoteCommandType.toggleRepeat,
      ]);
      expect(sentCommands.first.trackId, 'trk-ui-1');

      manager.dispose();
    });
  });
}
