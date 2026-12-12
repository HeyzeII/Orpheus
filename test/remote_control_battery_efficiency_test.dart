import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:orpheus/core/network/orpheus_beacon_service.dart';
import 'package:orpheus/core/network/remote_control_models.dart';
import 'package:orpheus/core/network/remote_control_session_manager.dart';
import 'package:orpheus/core/utils/platform_capabilities.dart';

void main() {
  final host = DiscoveredNode(
    deviceId: 'host-bat-1',
    deviceName: 'Mac',
    platform: 'macos',
    port: 50505,
    address: InternetAddress.loopbackIPv4,
    version: '1.0.0',
    lastSeen: DateTime.now(),
  );

  setUp(() {
    PlatformCapabilities.setOperatingSystemOverride('android');
  });

  tearDown(() {
    PlatformCapabilities.setOperatingSystemOverride(null);
  });

  group('Phase 1B Adaptive Polling & Beacon Efficiency', () {
    test('adapts polling interval between active playing (1s), paused (4s), and closed UI (4s)', () async {
      var playing = true;

      final manager = RemoteControlSessionManager(
        pollInterval: const Duration(seconds: 1),
        pausedPollInterval: const Duration(seconds: 4),
        backgroundUiPollInterval: const Duration(seconds: 5),
        requestPair: (_) async => const RemotePairResult(
          status: RemotePairStatus.approved,
          sessionToken: 'tok-bat',
        ),
        fetchSnapshot: (_, __) async => RemotePlaybackSnapshot(
          isPlaying: playing,
          positionMs: 5000,
          durationMs: 180000,
        ),
      );

      await manager.connectToHost(host);
      expect(manager.isRemoteUiActive, isFalse);
      expect(manager.currentEffectivePollInterval, const Duration(seconds: 5));

      // Opening RemoteControlView while playing switches to fast 1s cadence.
      manager.setRemoteUiActive(true);
      await Future<void>.delayed(Duration.zero);
      expect(manager.isRemoteUiActive, isTrue);
      expect(manager.currentEffectivePollInterval, const Duration(seconds: 1));

      // Pausing playback while view is open slows down to 4s cadence.
      playing = false;
      await manager.refreshSnapshot();
      expect(manager.currentEffectivePollInterval, const Duration(seconds: 4));

      // Resuming playback speeds back up to 1s cadence.
      playing = true;
      await manager.refreshSnapshot();
      expect(manager.currentEffectivePollInterval, const Duration(seconds: 1));

      // Leaving RemoteControlView slows down to backgroundUiPollInterval (5s).
      manager.setRemoteUiActive(false);
      expect(manager.currentEffectivePollInterval, const Duration(seconds: 5));

      // Background lifecycle remains intact.
      manager.onAppPaused();
      expect(manager.isBackgroundSuspended, isTrue);
      expect(manager.sessionToken, 'tok-bat');

      await manager.onAppResumed();
      expect(manager.isBackgroundSuspended, isFalse);
      expect(manager.state, RemoteSessionState.connected);
      expect(manager.sessionToken, 'tok-bat');

      manager.dispose();
    });

    test('OrpheusBeaconService defines slower mobile idle interval than desktop interval', () {
      expect(
        OrpheusBeaconService.kMobileIdleBeaconInterval >
            OrpheusBeaconService.kDefaultBeaconInterval,
        isTrue,
      );
    });
  });
}
