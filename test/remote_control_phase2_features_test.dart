import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:orpheus/core/models/track.dart';
import 'package:orpheus/core/network/orpheus_beacon_service.dart';
import 'package:orpheus/core/network/remote_control_models.dart';
import 'package:orpheus/core/network/remote_control_session_manager.dart';
import 'package:orpheus/core/network/remote_host_controller.dart';
import 'package:orpheus/core/services/audio_player_service.dart';
import 'package:orpheus/core/utils/platform_capabilities.dart';

class _Phase2PlayerAdapter implements RemotePlayerAdapter {
  @override
  bool isPlaying = true;
  @override
  Duration position = const Duration(seconds: 15);
  @override
  Duration duration = const Duration(seconds: 210);
  @override
  double volume = 0.85;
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

  final Set<String> likedIds = {};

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
  bool isTrackLiked(String trackId) => likedIds.contains(trackId);

  @override
  Future<bool> toggleTrackLike(String trackId) async {
    if (likedIds.contains(trackId)) {
      likedIds.remove(trackId);
      return false;
    }
    likedIds.add(trackId);
    return true;
  }

  @override
  Future<void> toggleShuffle() async {
    shuffleEnabled = !shuffleEnabled;
  }

  @override
  Future<void> toggleRepeat() async {
    switch (repeatMode) {
      case PlayerRepeatMode.off:
        repeatMode = PlayerRepeatMode.playlist;
        break;
      case PlayerRepeatMode.playlist:
        repeatMode = PlayerRepeatMode.single;
        break;
      case PlayerRepeatMode.single:
        repeatMode = PlayerRepeatMode.off;
        break;
    }
  }
}

void main() {
  tearDown(() {
    PlatformCapabilities.setOperatingSystemOverride(null);
  });

  group('Phase 2 Models & Host Execution', () {
    test('RemoteTrackInfo.isLiked and toggleLike/toggleShuffle/toggleRepeat serialize cleanly', () {
      final track = RemoteTrackInfo(
        id: 'trk-99',
        title: 'Midnight',
        artist: 'Neon',
        isLiked: true,
      );
      final parsedTrack = RemoteTrackInfo.fromJson(track.toJson());
      expect(parsedTrack.isLiked, isTrue);
      expect(parsedTrack.copyWith(isLiked: false).isLiked, isFalse);

      final likeCmd = RemoteCommand.toggleLike(trackId: 'trk-99');
      final parsedLike = RemoteCommand.fromJson(likeCmd.toJson());
      expect(parsedLike.type, RemoteCommandType.toggleLike);
      expect(parsedLike.trackId, 'trk-99');

      final shuffleCmd = RemoteCommand.fromJson(
        const RemoteCommand.toggleShuffle().toJson(),
      );
      expect(shuffleCmd.type, RemoteCommandType.toggleShuffle);

      final repeatCmd = RemoteCommand.fromJson(
        const RemoteCommand.toggleRepeat().toJson(),
      );
      expect(repeatCmd.type, RemoteCommandType.toggleRepeat);
    });

    test('RemoteHostController toggles like, shuffle, and repeat modes in snapshot', () async {
      PlatformCapabilities.setOperatingSystemOverride('macos');

      final track = Track()
        ..trackId = 'trk-host-1'
        ..filePath = '/tmp/trk.flac'
        ..title = 'Solaris'
        ..artist = 'Vega'
        ..duration = 200;

      final adapter = _Phase2PlayerAdapter()..currentTrack = track;
      final controller = RemoteHostController(playerAdapter: adapter);

      expect(controller.buildSnapshot().currentTrack?.isLiked, isFalse);
      expect(controller.buildSnapshot().shuffle, isFalse);
      expect(controller.buildSnapshot().repeatMode, 'off');

      // Toggle like -> true
      final s1 = await controller.executeCommand(
        RemoteCommand.toggleLike(trackId: 'trk-host-1'),
      );
      expect(s1.currentTrack?.isLiked, isTrue);

      // Toggle shuffle -> true
      final s2 = await controller.executeCommand(const RemoteCommand.toggleShuffle());
      expect(s2.shuffle, isTrue);

      // Toggle repeat: off -> playlist -> single -> off
      final s3 = await controller.executeCommand(const RemoteCommand.toggleRepeat());
      expect(s3.repeatMode, 'playlist');

      final s4 = await controller.executeCommand(const RemoteCommand.toggleRepeat());
      expect(s4.repeatMode, 'single');

      final s5 = await controller.executeCommand(const RemoteCommand.toggleRepeat());
      expect(s5.repeatMode, 'off');

      controller.dispose();
    });
  });

  group('Phase 2 Command Epoch Protection', () {
    test('stale in-flight refreshSnapshot does not overwrite newer state after sendCommand', () async {
      PlatformCapabilities.setOperatingSystemOverride('android');

      final host = DiscoveredNode(
        deviceId: 'host-epoch',
        deviceName: 'Mac',
        platform: 'macos',
        port: 50505,
        address: InternetAddress.loopbackIPv4,
        version: '1.0.0',
        lastSeen: DateTime.now(),
      );

      final stalePollCompleter = Completer<RemotePlaybackSnapshot>();
      var pollCount = 0;

      late final RemoteControlSessionManager manager;
      manager = RemoteControlSessionManager(
        pollInterval: const Duration(hours: 1),
        requestPair: (_) async => const RemotePairResult(
          status: RemotePairStatus.approved,
          sessionToken: 'tok-epoch',
        ),
        fetchSnapshot: (_, __) {
          pollCount++;
          if (pollCount == 1) {
            return Future.value(
              RemotePlaybackSnapshot(
                isPlaying: true,
                shuffle: false,
                currentTrack: RemoteTrackInfo(
                  id: 't1',
                  title: 'Song',
                  artist: 'Artist',
                  isLiked: false,
                ),
              ),
            );
          }
          return stalePollCompleter.future;
        },
        sendCommand: (_, __, cmd) async {
          if (cmd.type == RemoteCommandType.toggleShuffle) {
            manager.snapshotNotifier.value = RemotePlaybackSnapshot(
              isPlaying: true,
              shuffle: true,
              currentTrack: RemoteTrackInfo(
                id: 't1',
                title: 'Song',
                artist: 'Artist',
                isLiked: true,
              ),
            );
          }
        },
      );

      await manager.connectToHost(host);
      expect(manager.snapshot?.shuffle, isFalse);

      // Start an in-flight poll that will return stale state later
      final inFlightPoll = manager.refreshSnapshot();
      await Future<void>.delayed(Duration.zero);

      // User taps shuffle -> bumps _commandEpoch and updates snapshot to shuffle=true
      await manager.sendCommand(const RemoteCommand.toggleShuffle());
      expect(manager.snapshot?.shuffle, isTrue);
      expect(manager.snapshot?.currentTrack?.isLiked, isTrue);

      // Stale poll completes with old shuffle=false, isLiked=false -> must be ignored
      stalePollCompleter.complete(
        RemotePlaybackSnapshot(
          isPlaying: true,
          shuffle: false,
          currentTrack: RemoteTrackInfo(
            id: 't1',
            title: 'Song',
            artist: 'Artist',
            isLiked: false,
          ),
        ),
      );
      await inFlightPoll;

      expect(manager.snapshot?.shuffle, isTrue);
      expect(manager.snapshot?.currentTrack?.isLiked, isTrue);

      manager.dispose();
    });
  });
}
