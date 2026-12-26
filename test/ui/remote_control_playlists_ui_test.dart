import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:orpheus/core/network/ephemeral_remote_art_store.dart';
import 'package:orpheus/core/network/orpheus_beacon_service.dart';
import 'package:orpheus/core/network/remote_control_models.dart';
import 'package:orpheus/core/network/remote_control_session_manager.dart';
import 'package:orpheus/core/utils/platform_capabilities.dart';
import 'package:orpheus/ui/theme/app_theme.dart';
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

    testWidgets(
        'renders Liked Tracks blue-pink badge, expanded shuffle/play/close actions, and compact rows without overflow',
        (tester) async {
      PlatformCapabilities.setOperatingSystemOverride('android');

      final sentCommands = <RemoteCommand>[];
      final host = DiscoveredNode(
        deviceId: 'host-pl-design',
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
          sessionToken: 'tok-pl-design',
        ),
        fetchSnapshot: (_, __) async => RemotePlaybackSnapshot(
          isPlaying: true,
          positionMs: 10000,
          durationMs: 180000,
          currentTrack: RemoteTrackInfo(
            id: 't0',
            title: 'Current Song',
            artist: 'Artist 0',
            durationMs: 180000,
          ),
        ),
        fetchPlaylists: (_, __) async => [
          RemotePlaylistSummary(
            playlistId: '__liked__',
            name: 'Liked Tracks',
            isDefault: true,
            tracks: [
              RemoteQueueItem(
                id: 't-fav',
                title: 'Favorite Song',
                artist: 'Fav Artist',
                durationMs: 195000,
              ),
            ],
          ),
          RemotePlaylistSummary(
            playlistId: 'pl-normal',
            name: 'Focus Flow With A Long Title',
            isDefault: false,
            tracks: [
              RemoteQueueItem(
                id: 't-norm',
                title: 'Ambient One',
                artist: 'Deep Artist',
                durationMs: 125000,
              ),
            ],
          ),
        ],
        sendCommand: (_, __, cmd) async => sentCommands.add(cmd),
      );

      await manager.connectToHost(host);
      // Narrow mobile viewport to verify zero overflow on expanded header & compact rows
      tester.view.physicalSize = const Size(360, 800);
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

      await tester.ensureVisible(find.text('Playlists'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Playlists'));
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('playlist_card___liked__')), findsOneWidget);
      expect(find.byKey(const ValueKey('playlist_card_pl-normal')), findsOneWidget);
      expect(find.byIcon(Icons.queue_music_rounded), findsOneWidget);

      // Expand Liked Tracks and verify shuffle, play, close controls & compact row
      await tester.ensureVisible(find.text('Liked Tracks'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Liked Tracks'));
      await tester.pumpAndSettle();

      expect(find.byTooltip('Aleatorio en playlist'), findsOneWidget);
      expect(find.byTooltip('Cerrar playlist'), findsOneWidget);
      expect(find.text('Favorite Song'), findsOneWidget);
      expect(find.text('Fav Artist'), findsOneWidget);
      expect(find.text('3:15'), findsOneWidget);

      await tester.tap(find.byTooltip('Aleatorio en playlist'));
      await tester.pumpAndSettle();
      expect(sentCommands.last.type, RemoteCommandType.playPlaylist);
      expect(sentCommands.last.playlistId, '__liked__');
      expect(sentCommands.last.shuffle, isTrue);
      expect(sentCommands.last.index, isNull);

      // Exclusive accordion: expanding another playlist collapses Liked Tracks
      await tester.ensureVisible(find.text('Focus Flow With A Long Title'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Focus Flow With A Long Title'));
      await tester.pumpAndSettle();
      expect(find.text('Favorite Song'), findsNothing);
      expect(find.text('Ambient One'), findsOneWidget);

      // Updating positionMs updates seekbar without collapsing expanded playlist
      manager.snapshotNotifier.value = RemotePlaybackSnapshot(
        isPlaying: true,
        positionMs: 45000,
        durationMs: 180000,
        currentTrack: RemoteTrackInfo(
          id: 't0',
          title: 'Current Song',
          artist: 'Artist 0',
          durationMs: 180000,
        ),
      );
      await tester.pump();
      expect(find.text('0:45'), findsOneWidget);
      expect(find.text('Ambient One'), findsOneWidget);

      // Close Focus Flow via the collapse button
      await tester.tap(find.byTooltip('Cerrar playlist'));
      await tester.pumpAndSettle();
      expect(find.text('Ambient One'), findsNothing);

      manager.dispose();
    });

    testWidgets(
        'highlights active track in expanded playlist with AppTheme.accent, updates on track change, and ignores positionMs',
        (tester) async {
      PlatformCapabilities.setOperatingSystemOverride('android');

      final host = DiscoveredNode(
        deviceId: 'host-active-hl',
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
          sessionToken: 'tok-active-hl',
        ),
        fetchSnapshot: (_, __) async => RemotePlaybackSnapshot(
          isPlaying: true,
          positionMs: 12000,
          durationMs: 180000,
          contextName: 'Partisan',
          currentTrack: RemoteTrackInfo(
            id: 't-p2',
            title: 'Partisan Song Two',
            artist: 'Band B',
            durationMs: 180000,
          ),
        ),
        fetchPlaylists: (_, __) async => [
          RemotePlaylistSummary(
            playlistId: 'pl-partisan',
            name: 'Partisan',
            tracks: [
              RemoteQueueItem(
                id: 't-p1',
                title: 'Partisan Song One',
                artist: 'Band A',
                durationMs: 140000,
              ),
              RemoteQueueItem(
                id: 't-p2',
                title: 'Partisan Song Two',
                artist: 'Band B',
                durationMs: 180000,
              ),
            ],
          ),
        ],
        sendCommand: (_, __, ___) async {},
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

      await tester.ensureVisible(find.text('Playlists'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Playlists'));
      await tester.pumpAndSettle();

      await tester.ensureVisible(
        find.byKey(const ValueKey('playlist_card_pl-partisan')),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Partisan').last);
      await tester.pumpAndSettle();

      final row1Material = tester.widget<Material>(
        find.byKey(const ValueKey('playlist_track_pl-partisan_0')),
      );
      final row2Material = tester.widget<Material>(
        find.byKey(const ValueKey('playlist_track_pl-partisan_1')),
      );
      expect(row1Material.color, Colors.transparent);
      expect(row2Material.color, AppTheme.accent.withValues(alpha: 0.12));

      final row2Title = tester.widget<Text>(find.text('Partisan Song Two').last);
      expect(row2Title.style?.color, AppTheme.accent);
      expect(find.byIcon(Icons.equalizer_rounded), findsOneWidget);

      // Isolated positionMs update keeps highlight and expanded state intact
      manager.snapshotNotifier.value = RemotePlaybackSnapshot(
        isPlaying: true,
        positionMs: 45000,
        durationMs: 180000,
        contextName: 'Partisan',
        currentTrack: RemoteTrackInfo(
          id: 't-p2',
          title: 'Partisan Song Two',
          artist: 'Band B',
          durationMs: 180000,
        ),
      );
      await tester.pump();
      expect(find.text('0:45'), findsOneWidget);
      expect(
        tester
            .widget<Text>(find.text('Partisan Song Two').last)
            .style
            ?.color,
        AppTheme.accent,
      );

      // Changing currentTrack.id moves the highlight to the new active track
      manager.snapshotNotifier.value = RemotePlaybackSnapshot(
        isPlaying: true,
        positionMs: 5000,
        durationMs: 140000,
        contextName: 'Partisan',
        currentTrack: RemoteTrackInfo(
          id: 't-p1',
          title: 'Partisan Song One',
          artist: 'Band A',
          durationMs: 140000,
        ),
      );
      await tester.pumpAndSettle();
      expect(
        tester
            .widget<Material>(
              find.byKey(const ValueKey('playlist_track_pl-partisan_0')),
            )
            .color,
        AppTheme.accent.withValues(alpha: 0.12),
      );
      expect(
        tester
            .widget<Material>(
              find.byKey(const ValueKey('playlist_track_pl-partisan_1')),
            )
            .color,
        Colors.transparent,
      );
      expect(
        tester
            .widget<Text>(find.text('Partisan Song One').last)
            .style
            ?.color,
        AppTheme.accent,
      );

      manager.dispose();
    });
  });
}
