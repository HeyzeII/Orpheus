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

  group('RemoteControlView Playlists UI', () {
    testWidgets('shows contextName, loads playlists on demand, and plays selected track',
        (tester) async {
      PlatformCapabilities.setOperatingSystemOverride('android');

      final sentCommands = <RemoteCommand>[];
      var playlistFetchCount = 0;

      final host = DiscoveredNode(
        deviceId: 'host-ui',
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
          sessionToken: 'tok-ui',
        ),
        fetchSnapshot: (_, __) async => RemotePlaybackSnapshot(
          isPlaying: true,
          positionMs: 10000,
          durationMs: 180000,
          contextName: 'Chill Mix',
          currentTrack: RemoteTrackInfo(
            id: 't0',
            title: 'Current Song',
            artist: 'Artist 0',
            durationMs: 180000,
          ),
        ),
        fetchPlaylists: (_, __) async {
          playlistFetchCount++;
          return [
            RemotePlaylistSummary(
              playlistId: 'pl-chill',
              name: 'Chill Mix',
              tracks: [
                RemoteQueueItem(id: 't1', title: 'Track Alpha', artist: 'A1', durationMs: 120000),
                RemoteQueueItem(id: 't2', title: 'Track Beta', artist: 'A2', durationMs: 150000),
              ],
            ),
          ];
        },
        sendCommand: (_, __, cmd) async => sentCommands.add(cmd),
      );

      await manager.connectToHost(host);
      tester.view.physicalSize = const Size(430, 932);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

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

      // Context name pill is shown
      expect(find.text('Chill Mix'), findsOneWidget);
      expect(playlistFetchCount, 0);

      // Scroll to bottom section and switch to Playlists tab -> fetches on demand
      await tester.ensureVisible(find.text('Playlists'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Playlists'));
      await tester.pumpAndSettle();

      expect(playlistFetchCount, 1);
      await tester.ensureVisible(find.text('2 pistas'));
      await tester.pumpAndSettle();
      expect(find.text('2 pistas'), findsOneWidget);

      // Expand playlist and tap second track
      await tester.tap(find.text('2 pistas'));
      await tester.pumpAndSettle();

      await tester.ensureVisible(find.text('Track Beta'));
      await tester.pumpAndSettle();
      expect(find.text('Track Beta'), findsOneWidget);
      await tester.tap(find.text('Track Beta'));
      await tester.pumpAndSettle();

      expect(sentCommands, hasLength(1));
      expect(sentCommands.first.type, RemoteCommandType.playPlaylist);
      expect(sentCommands.first.playlistId, 'pl-chill');
      expect(sentCommands.first.index, 1);

      // Verify RemoteControlView activates adaptive UI polling while mounted
      expect(manager.isRemoteUiActive, isTrue);

      // Updating only positionMs updates the isolated seekbar timestamp without
      // resetting the active Playlists tab state.
      expect(find.text('0:10'), findsOneWidget);
      manager.snapshotNotifier.value = RemotePlaybackSnapshot(
        isPlaying: true,
        positionMs: 45000,
        durationMs: 180000,
        contextName: 'Chill Mix',
        currentTrack: RemoteTrackInfo(
          id: 't0',
          title: 'Current Song',
          artist: 'Artist 0',
          durationMs: 180000,
        ),
      );
      await tester.pump();
      expect(find.text('0:45'), findsOneWidget);
      expect(find.text('Track Beta'), findsOneWidget);

      // Unmounting RemoteControlView restores background-chip polling cadence.
      await tester.pumpWidget(const SizedBox.shrink());
      expect(manager.isRemoteUiActive, isFalse);

      manager.dispose();
    });
  });
}
